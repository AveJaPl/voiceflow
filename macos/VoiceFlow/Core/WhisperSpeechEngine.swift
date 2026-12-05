import AVFoundation
import os.log

/// `SpeechEngine` na whisper.cpp — lokalnie, offline, zero sieci po pobraniu
/// modelu. Patrz `docs/plans/whisper-local-engine-pl.md`: dodany po awarii
/// 2026-08-10, w której `AppleSpeechEngine` (wyłącznie serwerowa ścieżka dla
/// pl-PL) przestał zwracać cokolwiek, bez żadnego błędu do złapania w kodzie.
/// Domyślny silnik dla polskiego od tego zadania — Apple zostaje dostępny
/// jako opcja w Ustawieniach (`SettingsView.swift`).
///
/// Architektura sesji TA SAMA co `AppleSpeechEngine`: TRWAŁA przez cały czas
/// życia silnika (bufor audio i stan lokalnej zgody rosną nieprzerwanie),
/// `beginUtterance`/`endUtterance` TYLKO odkręcają/zakręcają kurek — kontrakt
/// `SpeechEngine` wymaga tego wprost, żeby `SessionController` (w tym
/// kontynuacja tej samej myśli po krótkiej przerwie, `UtteranceBaselineTests`)
/// działał identycznie dla obu silników, bez zmian.
///
/// Streaming: okno dekodowania rośnie od ostatniego commitu (nie od zera przy
/// każdym kroku — patrz `decodeStepIfNeeded`), krok co `stepMs`≈300 ms, cel
/// wielkości okna `windowMs`≈2000 ms — wartości zmierzone w sondzie
/// `tools/probes/etap0e-whispercpp` (`etap0e-wyniki.md` §3: p50 pierwszego
/// partiala 430 ms dla `base` przy tej konfiguracji). Lokalna zgoda
/// (`LocalAgreement`) — DWA kolejne okna muszą się zgodzić na wspólnym
/// prefiksie słów, zanim tekst przestaje być `.volatile`. Sonda referencyjna
/// świadomie NIE implementowała tego kroku (`etap0e-wyniki.md` §6), więc to
/// jest pierwsza realna implementacja, nie przeniesienie gotowego kodu.
final class WhisperSpeechEngine: SpeechEngine {
    private let log = Logger(subsystem: "pl.programo.voiceflow", category: "WhisperSpeechEngine")
    private let queue = DispatchQueue(label: "pl.programo.voiceflow.whisper", qos: .userInteractive)

    private var language: String
    private var loadedModelChoice: WhisperModelChoice?
    private let fixedModel: WhisperModelChoice?
    private var selectedModel: WhisperModelChoice { fixedModel ?? WhisperModelChoice.current(defaults) }
    private let defaults: UserDefaults
    private var context: WhisperContext?
    /// Ustalane w `prewarm` razem z modelem — patrz `WhisperModelChoice.beamSize`.
    private var finalBeamSize: Int32 = 5

    /// TA SAMA wartość co `SettingsKeys.customVocabulary` (UI/SettingsView.swift)
    /// — zduplikowana tutaj, nie zaimportowana, bo Core nie zależy od UI (patrz
    /// ten sam wzorzec w `AudioDucker`/`DiscordMuteToggle`).
    private static let customVocabularyKey = "voiceflow.customVocabulary"
    /// TA SAMA wartość co `SettingsKeys.livePreview` — duplikat z tego samego
    /// powodu co klucz słownika wyżej (Core nie zależy od UI).
    private static let livePreviewKey = "voiceflow.livePreviewEnabled"

    private var continuation: AsyncStream<TranscriptUpdate>.Continuation?
    let updates: AsyncStream<TranscriptUpdate>

    // MARK: - Zwalnianie modelu po bezczynności
    //
    // Zmierzone 2026-09-14 (`footprint`): proces z modelem `small-q5_1` ma
    // 527 MB, z czego 379 MB to sam model — trzymany od startu do zamknięcia
    // apki, także przez godziny bez jednego dyktowania. Z `large-v3-turbo`
    // będzie ~1 GB. Po `modelIdleUnloadMinutes` minut od ostatniej wypowiedzi
    // kontekst jest zwalniany (RSS wraca do ~60 MB), a następne wciśnięcie
    // skrótu ładuje go z powrotem W TLE, podczas gdy audio już się buforuje —
    // `endUtterance` czeka na załadowanie, więc użytkownik płaci co najwyżej
    // czasem ładowania (small 0,4 s; turbo kilka sekund przy obciążonej
    // maszynie), nigdy utratą słów.
    //
    // TA SAMA wartość co `SettingsKeys.modelIdleUnloadMinutes` (Core nie zależy
    // od UI). 0 = nigdy nie zwalniaj.
    private static let idleUnloadMinutesKey = "voiceflow.modelIdleUnloadMinutes"
    static let defaultIdleUnloadMinutes = 10
    private var idleUnloadTimer: DispatchSourceTimer?
    /// Jedno wspólne ładowanie: `beginUtterance` je zaczyna, `endUtterance`
    /// na nie czeka, drugi `beginUtterance` w międzyczasie nie zaczyna drugiego.
    /// Czytane/zmieniane WYŁĄCZNIE na `queue`.
    private var loadingTask: Task<WhisperContext, Error>?

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
    )!

    // MARK: - Stan bufora (czytany/zmieniany WYŁĄCZNIE na `queue`)

    private var isFeeding = false
    /// Migawka ustawienia podglądu na żywo, robiona przy KAŻDYM `beginUtterance`
    /// — w połowie wypowiedzi tryb się nie zmienia, między wypowiedziami tak,
    /// bez restartu aplikacji.
    private var livePreviewEnabled = true
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    /// Próbki 16 kHz mono, od `discardedSampleCount` (indeks absolutny) w górę —
    /// starsze, już skomitowane audio jest fizycznie usuwane z pamięci
    /// (`trim()`), bo sesja jest TRWAŁA przez cały czas życia silnika i bez
    /// przycinania bufor rósłby bez ograniczeń.
    private var samples: [Float] = []

    /// CAŁE audio bieżącej wypowiedzi, nigdy nieprzycinane — materiał dla
    /// przebiegu końcowego (`endUtterance`).
    ///
    /// Musi być osobnym buforem, bo `samples` wyżej jest agresywnie przycinane
    /// przez `trim()` po każdym commicie: w momencie puszczenia skrótu nie ma już
    /// czego przepuścić drugim przebiegiem. To była przyczyna źródłowa tego, że
    /// tekst końcowy był sklejką niepewnych commitów zamiast jednej, spójnej
    /// transkrypcji.
    ///
    /// Koszt pamięci jest nieistotny: 16 kHz × Float32 = 64 KB na sekundę, więc
    /// limit `maxUtteranceSeconds` (jak `audio.max_seconds` na Linuksie) to ~19 MB
    /// w najgorszym razie.
    private var utteranceSamples: [Float] = []
    private static let maxUtteranceSeconds = 300
    private var maxUtteranceSampleCount: Int { Self.maxUtteranceSeconds * 16_000 }

    /// Ścieżka do modelu Silero VAD — ustalana raz w `prewarm`. `nil` = przebieg
    /// końcowy bez filtra ciszy (wolniej na długich nagraniach, ale działa).
    private var vadModelPath: String?

    // MARK: - Domykanie kawałkami (stan WYŁĄCZNIE na `queue`)
    //
    // Przy WYŁĄCZONYM podglądzie whisper stoi bezczynnie przez całe mówienie —
    // a przy dyktowaniu dłuższym niż jedno okno (30 s) cały koszt liczenia
    // spadałby na moment puszczenia skrótu. Zamiast tego, gdy nazbiera się
    // `chunkSeconds` audio, dekodujemy je Z PEŁNĄ JAKOŚCIĄ już w trakcie
    // mówienia (cięcie w najcichszym miejscu, żeby nie przepołowić słowa),
    // a `endUtterance` domyka tylko ogon — czas oczekiwania po puszczeniu
    // skrótu przestaje rosnąć z długością wypowiedzi.
    //
    // To NIE jest powrót do sklejania commitów strumienia: każdy kawałek
    // przechodzi ten sam pełny przebieg (beam/VAD/prompt) co dotąd całość,
    // z poprzednim kawałkiem jako kontekstem zszywającym.
    private var finalizedChunks: [String] = []
    /// Ile próbek z początku `utteranceSamples` jest już zdekodowanych na stałe.
    private var finalizedSampleCount = 0
    private static let chunkSeconds = 25
    /// Cięcia szukamy między 15 a 25 sekundą kawałka — zawsze zostaje ogon,
    /// żeby kolejny kawałek nie zaczynał się w pół słowa.
    private static let chunkCutSearchStartSeconds = 15

    /// Rośnie przy każdym `beginUtterance`/`cancelUtterance`. Dekodowanie zlecone
    /// przed zmianą nie ma prawa dopisać niczego do nowej wypowiedzi ani odezwać
    /// się po anulowaniu.
    private var generation = 0

    private var discardedSampleCount = 0
    private var committedSampleCount = 0
    private var lastDecodedSampleCount = 0
    private var committedText = ""
    private let agreement = LocalAgreement()

    private let stepMs = 300
    private let windowMs = 2000
    /// Mały margines bezpieczeństwa odejmowany od PROPORCJONALNEGO szacunku
    /// granicy audio w `decodeStepIfNeeded` — chroni przed cięciem dokładnie w
    /// połowie ostatniej sylaby. CELOWO mały (ułamek typowego słowa, nie cała
    /// fraza) — patrz komentarz przy `decodeStepIfNeeded` o buggu, który
    /// spowodował zbyt duży margines (700 ms, tyle co całe krótkie zdanie).
    private let safetyTailMs = 120

    private var stepSamples: Int { stepMs * 16_000 / 1000 }
    private var safetyTailSamples: Int { safetyTailMs * 16_000 / 1000 }

    init(language: String = "pl", defaults: UserDefaults = .standard, fixedModel: WhisperModelChoice? = nil) {
        self.fixedModel = fixedModel
        self.language = language
        self.defaults = defaults
        var cont: AsyncStream<TranscriptUpdate>.Continuation!
        self.updates = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    // MARK: - SpeechEngine

    func prewarm() async throws {
        _ = try await ensureLoaded()
    }

    /// Zwraca załadowany kontekst — z pamięci, z trwającego ładowania albo
    /// zaczynając nowe. Bezpieczne do wołania z wielu miejsc naraz.
    @discardableResult
    private func ensureLoaded() async throws -> WhisperContext {
        while true {
            let desired = selectedModel
            let (cached, job): (WhisperContext?, Task<WhisperContext, Error>?) = queue.sync {
                if loadedModelChoice == desired, let context { return (context, nil) }
                if let loadingTask { return (nil, loadingTask) }
                let task = Task.detached(priority: .userInitiated) { [self] in
                    defer { queue.sync { loadingTask = nil } }
                    return try await loadModel(desired)
                }
                loadingTask = task
                return (nil, task)
            }
            if let cached { return cached }
            // The model selection can change while a load is in flight.
            // Recheck the published context after all callers have shared that load.
            _ = try await job?.value
        }
    }

    /// Pełne ładowanie: model z dysku (pobranie, jeśli trzeba), VAD, warmup.
    /// Ustawia `context` na `queue` i zwraca go.
    private func loadModel(_ choice: WhisperModelChoice) async throws -> WhisperContext {
        let modelURL = try await WhisperModelProvisioner.ensureModelAvailable(choice)
        DebugLog.write("WhisperEngine", "model: \(choice.rawValue), beam \(choice.beamSize)")
        queue.sync { self.finalBeamSize = choice.beamSize }

        let rssBefore = ProcessMemory.residentBytes()
        DebugLog.write("WhisperEngine", "RSS przed załadowaniem modelu: \(rssBefore / 1_000_000) MB")

        let loadStarted = Date()
        let loaded = try await Task.detached(priority: .userInitiated) {
            try WhisperContext.load(modelPath: modelURL.path)
        }.value

        let rssAfter = ProcessMemory.residentBytes()
        let deltaMB = (Int64(rssAfter) - Int64(rssBefore)) / 1_000_000
        DebugLog.write(
            "WhisperEngine",
            String(format: "RSS po załadowaniu modelu: %d MB (Δ%d MB, %.2f s)",
                   rssAfter / 1_000_000, deltaMB, Date().timeIntervalSince(loadStarted))
        )
        log.info("WhisperSpeechEngine prewarmed, model=\(modelURL.lastPathComponent, privacy: .public)")

        // Filtr ciszy dla przebiegu końcowego — porażka pobierania to wolniejsze
        // dyktowanie, nie brak dyktowania, więc nie rzucamy.
        let vadPath = await WhisperModelProvisioner.ensureVADModelAvailable()?.path

        // Warmup jak `Transcriber._warmup` na Linuksie: pierwszy przebieg po
        // załadowaniu modelu kompiluje kernele Metalu i alokuje bufory — bez
        // rozgrzewki ten koszt (setki ms do sekund) spadałby na PIERWSZE
        // dyktowanie użytkownika. Celowo BEZ VAD: filtr odrzuciłby ciszę zanim
        // enkoder w ogóle by ruszył i warmup niczego by nie rozgrzał (ta sama
        // pułapka, którą Linux opisuje w `_consume_warmup`).
        let warmupStarted = Date()
        _ = loaded.transcribeFull(
            samples: [Float](repeating: 0, count: 8_000), language: language, beamSize: 1
        )
        DebugLog.write(
            "WhisperEngine",
            String(format: "warmup: %.2f s (kernele Metal skompilowane przed pierwszym dyktowaniem)",
                   Date().timeIntervalSince(warmupStarted))
        )

        queue.sync {
            self.context = loaded
            self.loadedModelChoice = choice
            self.vadModelPath = vadPath
        }
        scheduleIdleUnload()
        return loaded
    }

    /// Transkrypcja CUDZEGO nagrania (udostępnianie silnika w LAN) — pełny
    /// przebieg, te same parametry co przebieg końcowy. Ustawia się w kolejce
    /// za lokalnym dyktowaniem (`queue` jest szeregowa), więc żądanie z sieci
    /// nigdy nie przerywa wypowiedzi użytkownika w połowie.
    func transcribeExternal(samples: [Float], prompt: String, language requestedLanguage: String? = nil, filterSilence: Bool = true) async -> String {
        guard let context = try? await ensureLoaded() else { return "" }
        scheduleIdleUnload()
        let language = requestedLanguage ?? self.language
        let beam = queue.sync { finalBeamSize }
        let vad = filterSilence ? queue.sync { vadModelPath } : nil
        return await withCheckedContinuation { continuation in
            queue.async {
                let text = context.transcribeFull(
                    samples: samples, language: language,
                    initialPrompt: Self.buildInitialPrompt(vocabulary: prompt.components(separatedBy: ", "), stitchContext: ""),
                    beamSize: beam, vadModelPath: vad
                )
                continuation.resume(returning: text)
            }
        }
    }

    /// Czy model jest w tej chwili w pamięci — do testów i diagnostyki.
    var isModelLoaded: Bool { queue.sync { context != nil } }

    /// Zwalnia model natychmiast, tak jak zrobiłby to timer bezczynności.
    /// Do testów (timer liczy minuty) i do przycisku w Zaawansowanych.
    func unloadModelNow() {
        queue.sync {
            idleUnloadTimer?.cancel()
            idleUnloadTimer = nil
            unloadModelIfIdle()
        }
    }

    /// Po każdej wypowiedzi: (re)startuje odliczanie do zwolnienia modelu.
    private func scheduleIdleUnload() {
        queue.async { [weak self] in
            guard let self else { return }
            idleUnloadTimer?.cancel()
            idleUnloadTimer = nil
            let minutes = defaults.object(forKey: Self.idleUnloadMinutesKey) == nil
                ? Self.defaultIdleUnloadMinutes
                : defaults.integer(forKey: Self.idleUnloadMinutesKey)
            guard minutes > 0 else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(minutes * 60))
            timer.setEventHandler { [weak self] in self?.unloadModelIfIdle() }
            timer.resume()
            idleUnloadTimer = timer
        }
    }

    /// WYŁĄCZNIE na `queue`. Nie zwalnia w trakcie mówienia — timer jest wtedy
    /// i tak skasowany przez `beginUtterance`, ale guard jest tani.
    private func unloadModelIfIdle() {
        guard !isFeeding, context != nil else { return }
        let before = ProcessMemory.residentBytes()
        context = nil
        // `WhisperContext.deinit` woła `whisper_free`; Metal oddaje bufory
        // asynchronicznie, więc RSS spada w pełni dopiero po chwili.
        DebugLog.write(
            "WhisperEngine",
            "model zwolniony po bezczynności (RSS \(before / 1_000_000) MB → \(ProcessMemory.residentBytes() / 1_000_000) MB)"
        )
    }

    func beginUtterance() {
        queue.async { [weak self] in
            guard let self else { return }
            let selectedLanguage = self.defaults.string(forKey: SettingsKeys.language) ?? "automatic"
            // „Automatycznie” = polski. Whisper z `auto` zgaduje język z pierwszych
            // sekund i na zaszumionym nagraniu z AirPods wybierał rosyjski
            // (1.12.2026: „[wypowiedź w języku rosyjskim]” zamiast 55 s dyktowania).
            self.language = selectedLanguage == "english" ? "en" : "pl"
            if self.loadedModelChoice != self.selectedModel { self.context = nil }
            idleUnloadTimer?.cancel()
            idleUnloadTimer = nil
            if context == nil, loadingTask == nil {
                // Model zwolniony po bezczynności — ładujemy W TLE, audio
                // buforuje się od razu, `endUtterance` poczeka na kontekst.
                DebugLog.write("WhisperEngine", "skrót wciśnięty bez modelu w pamięci — ładuję w tle")
                Task { [weak self] in try? await self?.ensureLoaded() }
            }
            // Każde wciśnięcie skrótu zaczyna transkrypt OD ZERA. Trwały jest
            // model (to on kosztuje 886 ms i po to jest `prewarm`), a nie
            // narastający tekst — wcześniej `committedText` rósł przez cały czas
            // życia procesu i wypowiedź nr 2 zawierała także wypowiedź nr 1.
            //
            // `SessionController` próbował to naprawiać wyżej, odejmując od
            // hipotezy prefiks sprzed skrótu. To działa tylko dopóki whisper nie
            // ZMIENI już skomitowanych słów — a on je zmienia rutynowo (patrz
            // `stripRepeatedPrefix` i local-agreement niżej). Gdy prefiks
            // przestawał pasować, tamten kod świadomie zwracał całość: stąd
            // zgłoszenie, że dyktowanie "dokleja się do poprzedniego i zapisuje
            // wszystko w jednej notatce". Czyszczenie stanu tutaj usuwa przyczynę
            // zamiast łatać skutek.
            self.resetTranscript()
            // Wyłączony podgląd = zero dekodowania w trakcie mówienia. Whisper
            // liczy wtedy RAZ, w `endUtterance` — a że tekst końcowy ZAWSZE
            // powstaje z pełnego przebiegu, użytkownik nie traci nic poza
            // literkami skaczącymi w pillu, których i tak nie chciał.
            self.livePreviewEnabled = self.defaults.object(forKey: Self.livePreviewKey) == nil
                ? true
                : self.defaults.bool(forKey: Self.livePreviewKey)
            self.isFeeding = true
        }
    }

    /// Zeruje stan JEDNEJ wypowiedzi. Model (`context`) zostaje załadowany.
    /// Wołane wyłącznie na `queue`.
    private func resetTranscript() {
        samples.removeAll(keepingCapacity: true)
        utteranceSamples.removeAll(keepingCapacity: true)
        finalizedChunks.removeAll(keepingCapacity: true)
        finalizedSampleCount = 0
        generation &+= 1
        discardedSampleCount = 0
        committedSampleCount = 0
        lastDecodedSampleCount = 0
        committedText = ""
        agreement.reset()
    }

    /// Kończy wypowiedź PEŁNYM przebiegiem po całym nagraniu i zwraca jego wynik.
    ///
    /// To jest odpowiednik drugiego przejścia z Linuksa: strumień służy wyłącznie
    /// do podglądu na żywo, a to, co użytkownik dostaje do wklejenia, powstaje raz,
    /// z pełnym kontekstem całego zdania. Wcześniej tekst końcowy był sklejką
    /// commitów `LocalAgreement`, więc pojedyncze przesłyszenie w trakcie mówienia
    /// zostawało w wyniku na stałe (zmierzone: „Dzień dobry. W chciałbym…" zamiast
    /// „Dzień dobry, chciałbym…" — ten sam model, to samo audio).
    ///
    /// `await` po stronie wołającego jest CAŁYM sensem tej zmiany: `SessionController`
    /// czytał wcześniej tekst zanim silnik zdążył cokolwiek policzyć.
    func endUtterance() async -> String? {
        // Model może być w trakcie ładowania (patrz `beginUtterance`) — audio
        // jest już w `utteranceSamples`, brakuje tylko kontekstu do policzenia.
        // Nieudane ładowanie = przebieg końcowy bez wyniku (`nil`), tekst ze
        // strumienia i tak jest pusty, więc użytkownik zobaczy błąd sesji,
        // nie ciszę bez wyjaśnienia.
        if queue.sync(execute: { context == nil }) {
            do { try await ensureLoaded() } catch {
                DebugLog.write("WhisperEngine", "ładowanie modelu w trakcie wypowiedzi nie powiodło się: \(error.localizedDescription)")
            }
        }
        defer { scheduleIdleUnload() }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { return continuation.resume(returning: nil) }
                isFeeding = false

                guard let context, !utteranceSamples.isEmpty else {
                    // Bardzo krótkie stuknięcie albo cisza — nie ma czego dekodować.
                    return continuation.resume(returning: nil)
                }

                // Kawałki domknięte w tle (patrz `finalizeChunkIfNeeded`) już są
                // gotowe — tutaj liczymy tylko ogon od ostatniego cięcia.
                let startedAt = Date()
                var pieces = finalizedChunks
                let tail = Array(utteranceSamples[min(finalizedSampleCount, utteranceSamples.count)...])
                if !tail.isEmpty {
                    let tailText = decodeFinalPiece(tail, context: context)
                    if !tailText.isEmpty { pieces.append(tailText) }
                }
                let text = pieces.joined(separator: " ")
                let seconds = Date().timeIntervalSince(startedAt)
                let audioSeconds = Double(utteranceSamples.count) / 16_000
                let tailSeconds = Double(tail.count) / 16_000
                DebugLog.write(
                    "WhisperEngine",
                    String(
                        format: "przebieg końcowy: %.2f s audio (ogon %.2f s, %d kawałków z tła) → %.2f s liczenia",
                        audioSeconds, tailSeconds, finalizedChunks.count, seconds
                    )
                )

                guard !text.isEmpty else {
                    // Pełny przebieg nic nie zwrócił — lepiej oddać to, co narosło
                    // w strumieniu, niż wyciszyć całą wypowiedź.
                    DebugLog.write("WhisperEngine", "przebieg końcowy pusty — zostaje tekst ze strumienia")
                    return continuation.resume(returning: nil)
                }
                DebugLog.write("WhisperEngine", "tekst końcowy: \"\(text)\"")
                continuation.resume(returning: text)
            }
        }
    }

    /// Escape: zapominamy audio i podbijamy `generation`, żeby dekodowanie zlecone
    /// przed anulowaniem nie odezwało się już ani słowem.
    func cancelUtterance() {
        queue.async { [weak self] in
            guard let self else { return }
            isFeeding = false
            resetTranscript()
        }
        scheduleIdleUnload()
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, self.isFeeding else { return }
            guard let mono = self.resample(buffer) else { return }
            // Nieprzycinany bufor całej wypowiedzi — materiał dla przebiegu
            // końcowego. Jedyna rzecz, która MUSI się dziać zawsze.
            if self.utteranceSamples.count < self.maxUtteranceSampleCount {
                self.utteranceSamples.append(contentsOf: mono)
            }
            guard self.livePreviewEnabled else {
                // Podgląd wyłączony = whisper wolny w trakcie mówienia; długie
                // dyktowanie domykamy kawałkami, żeby po puszczeniu skrótu
                // został do policzenia tylko ogon.
                self.finalizeChunkIfNeeded()
                return
            }
            self.samples.append(contentsOf: mono)
            self.decodeStepIfNeeded(force: false)
        }
    }

    // MARK: - Przebieg końcowy i domykanie kawałkami (WOŁANE WYŁĄCZNIE na `queue`)

    /// Jeden kawałek audio przez pełny przebieg — te same parametry dla kawałka
    /// z tła i dla ogona w `endUtterance`, żeby jakość nie zależała od tego,
    /// KIEDY fragment został policzony. Kontekst zszywający = ostatnie słowa
    /// poprzednich kawałków, jak `stitchContext` w strumieniu.
    private func decodeFinalPiece(_ piece: [Float], context: WhisperContext) -> String {
        let vocabulary = defaults.stringArray(forKey: Self.customVocabularyKey) ?? []
        let stitch = finalizedChunks.joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .suffix(8)
            .joined(separator: " ")
        let prompt = Self.buildInitialPrompt(vocabulary: vocabulary, stitchContext: stitch)
        return context.transcribeFull(
            samples: piece, language: language,
            initialPrompt: prompt, beamSize: finalBeamSize,
            vadModelPath: vadModelPath
        )
    }

    /// Gdy od ostatniego cięcia nazbierało się `chunkSeconds` audio, domyka ten
    /// fragment w tle. Dekodowanie trwa tu ułamek sekundy (Metal, greedy dla
    /// dużego modelu) i BLOKUJE `queue` — bufory audio z tego czasu ustawiają
    /// się w kolejkę i dochodzą zaraz po nim, nic nie ginie (ten sam mechanizm,
    /// na którym od zawsze jedzie krok strumienia).
    private func finalizeChunkIfNeeded() {
        guard let context else { return }
        let pending = utteranceSamples.count - finalizedSampleCount
        guard pending >= Self.chunkSeconds * 16_000 else { return }

        let searchStart = finalizedSampleCount + Self.chunkCutSearchStartSeconds * 16_000
        let cut = Self.quietestCut(in: utteranceSamples, from: searchStart, to: utteranceSamples.count)
        let piece = Array(utteranceSamples[finalizedSampleCount..<cut])

        let startedAt = Date()
        let text = decodeFinalPiece(piece, context: context)
        if !text.isEmpty { finalizedChunks.append(text) }
        finalizedSampleCount = cut
        DebugLog.write(
            "WhisperEngine",
            String(
                format: "kawałek domknięty w tle: %.1f s audio → %.2f s liczenia",
                Double(piece.count) / 16_000, Date().timeIntervalSince(startedAt)
            )
        )
    }

    /// Środek najcichszego 200-milisekundowego okna w zakresie — tam tniemy
    /// kawałek, żeby granica nie wypadła w środku słowa. `internal` (nie
    /// `private`), bo testowana bezpośrednio jako czysta funkcja.
    static func quietestCut(in samples: [Float], from start: Int, to end: Int) -> Int {
        let window = 3_200 // 200 ms przy 16 kHz
        let hop = 800      // 50 ms
        guard start >= 0, end - start > window else { return end }
        var bestIndex = start
        var bestEnergy = Float.greatestFiniteMagnitude
        var index = start
        while index + window <= end {
            var sum: Float = 0
            for i in index..<(index + window) { sum += abs(samples[i]) }
            if sum < bestEnergy {
                bestEnergy = sum
                bestIndex = index
            }
            index += hop
        }
        return bestIndex + window / 2
    }

    // MARK: - Dekodowanie strumienia (WOŁANE WYŁĄCZNIE na `queue`)

    private func decodeStepIfNeeded(force: Bool) {
        guard let context else { return }
        let currentAbsolute = discardedSampleCount + samples.count
        guard currentAbsolute > committedSampleCount else { return }
        guard force || currentAbsolute - lastDecodedSampleCount >= stepSamples else { return }
        lastDecodedSampleCount = currentAbsolute

        let localStart = committedSampleCount - discardedSampleCount
        guard localStart >= 0, localStart < samples.count else { return }
        let windowSlice = Array(samples[localStart...])

        // Ostatnie kilka skomitowanych słów jako kontekst zszywania — patrz
        // doc-comment `WhisperContext.transcribe`, redukuje halucynacje
        // powtórzeń na krótkich, oderwanych oknach. Słownik użytkownika
        // (§Zadanie 1 audytu) dochodzi jako PIERWSZA część tego samego
        // promptu — NIE zastępuje zszywania kontekstu, tylko je poprzedza.
        let promptWords = committedText.split(whereSeparator: { $0.isWhitespace }).suffix(8)
        let stitchContext = promptWords.joined(separator: " ")
        let vocabulary = defaults.stringArray(forKey: Self.customVocabularyKey) ?? []
        let prompt = Self.buildInitialPrompt(vocabulary: vocabulary, stitchContext: stitchContext)
        let rawHypothesis = context.transcribe(samples: windowSlice, language: language, initialPrompt: prompt)
        // Siatka bezpieczeństwa NIEZALEŻNA od precyzji przycinania audio wyżej
        // (`trim()`): przycinanie próbką jest tylko SZACUNKIEM (proporcja słów
        // w oknie), więc czasem wciąż zostawi w buforze ogon audio, który
        // pokrywa się z końcówką już skomitowanego tekstu — whisper go wtedy
        // dekoduje PONOWNIE (czasem z inną wielkością liter na starcie nowego
        // okna). Zamiast gonić idealną precyzję cięcia próbek (wymagałoby
        // znaczników czasu per-token z whisper.cpp), czyścimy na poziomie
        // TEKSTU: jeśli hipoteza zaczyna się od powtórki końcówki tego, co już
        // skomitowane, ucinamy tę powtórkę PRZED local-agreement. Znalezione
        // realnie w `testTranscribesWavFixtureInRealTime` ("Dzień dobry. Dzień
        // dobry." / "dzisiaj Dzisiaj" / "o o").
        let hypothesis = Self.stripRepeatedPrefix(of: rawHypothesis, alreadyCommitted: committedText)
        let step = agreement.observe(hypothesis: hypothesis)

        if !step.newlyCommitted.isEmpty {
            committedText = Self.join(committedText, step.newlyCommitted)
            // Przycinamy audio PROPORCJONALNIE do udziału skomitowanych słów w
            // oknie — NIE stałym marginesem od "teraz" (pierwsza wersja tego
            // wzoru robiła dokładnie to, marginesem 700 ms, i miała realny bug:
            // krótkie zdanie typu "Dzień dobry" trwa akustycznie krócej niż
            // 700 ms, więc margines cofał się PRZED jego początek, cała fraza
            // zostawała w buforze, kolejne okno dekodowało ją PONOWNIE i
            // local-agreement komitował ją DRUGI RAZ — zaobserwowane w
            // `testTranscribesWavFixtureInRealTime`: "Dzień dobry. Dzień
            // dobry." zamiast raz). Szacunek "tyle ułamka okna, ile ułamek
            // słów jest skomitowany" skaluje się z treścią zamiast z sztywnym
            // czasem, więc nie potrafi już cofnąć się PRZED początek świeżo
            // skomitowanej frazy. Dodatkowo mały margines (`safetyTailMs`,
            // teraz krótszy niż jedno typowe słowo) chroni przed cięciem
            // dokładnie w połowie ostatniej sylaby.
            let windowLength = currentAbsolute - committedSampleCount
            let committedWordCount = step.newlyCommitted.split(whereSeparator: { $0.isWhitespace }).count
            let volatileWordCount = step.volatile.split(whereSeparator: { $0.isWhitespace }).count
            let totalWordCount = committedWordCount + volatileWordCount
            if windowLength > 0, totalWordCount > 0 {
                let estimatedCommittedLength = windowLength * committedWordCount / totalWordCount
                let safeCut = committedSampleCount + max(0, estimatedCommittedLength - safetyTailSamples)
                committedSampleCount = min(max(committedSampleCount, safeCut), currentAbsolute)
                trim()
            }
            continuation?.yield(.committed(committedText))
            DebugLog.write("WhisperEngine", "commit: \"\(committedText)\"")
        }
        let volatileText = Self.join(committedText, step.volatile)
        continuation?.yield(.volatile(volatileText))
    }

    /// Usuwa z pamięci audio starsze niż `committedSampleCount` — bez tego
    /// bufor rósłby bez ograniczeń przez cały czas życia procesu (sesja jest
    /// TRWAŁA). Bezpieczne: okno dekodowania zawsze zaczyna się od
    /// `committedSampleCount` w górę, nigdy wcześniej.
    private func trim() {
        let localCut = committedSampleCount - discardedSampleCount
        guard localCut > 0, localCut <= samples.count else { return }
        samples.removeFirst(localCut)
        discardedSampleCount = committedSampleCount
    }

    /// Buduje `initial_prompt` z DWÓCH źródeł naraz (§Zadanie 1 audytu — Linux
    /// wpycha `model.vocabulary` WPROST do dekodera, silniejszy mechanizm niż
    /// korekta wielkości liter po fakcie w `Formatter`): słowa własne
    /// użytkownika jako pierwsza część, PLUS istniejący `stitchContext`
    /// (ostatnie skomitowane słowa tej sesji, patrz `decodeStepIfNeeded`).
    /// `internal`, nie `private` — testowana bezpośrednio jako czysta funkcja,
    /// bez ładowania modelu whisper.cpp.
    /// Dekoder whispera rezerwuje na prompt połowę kontekstu 448 tokenów — zbyt
    /// długi słownik wypycha audio i zaczyna przeciekać do transkryptu. Ten sam
    /// limit co `MAX_PROMPT_CHARS` na Linuksie (`transcriber.py`): ~600 znaków,
    /// terminy ponad limit są POMIJANE w całości, nie ucinane w pół słowa
    /// (fragment słowa nachylałby dekoder ku czemuś, co nie istnieje).
    static let maxVocabularyPromptChars = 600

    static func buildInitialPrompt(vocabulary: [String], stitchContext: String) -> String {
        var kept: [String] = []
        var length = 0
        for term in vocabulary.map({ $0.trimmingCharacters(in: .whitespaces) }) where !term.isEmpty {
            let addition = term.count + 2 // separator ", "
            guard length + addition <= Self.maxVocabularyPromptChars else { continue }
            kept.append(term)
            length += addition
        }
        var parts: [String] = []
        if !kept.isEmpty {
            parts.append("Słownictwo: " + kept.joined(separator: ", ") + ".")
        }
        if !stitchContext.isEmpty {
            parts.append(stitchContext)
        }
        return parts.joined(separator: " ")
    }

    private static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return "\(a) \(b)"
    }

    /// Ucina z początku `hypothesis` słowa, które powtarzają KOŃCÓWKĘ
    /// `committed` (porównanie bez wielkości liter/interpunkcji — whisper
    /// czasem kapitalizuje pierwsze słowo nowego okna, co inaczej złamałoby
    /// proste porównanie znak-w-znak). Patrz komentarz w `decodeStepIfNeeded`.
    private static func stripRepeatedPrefix(of hypothesis: String, alreadyCommitted committed: String) -> String {
        let committedWords = committed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !committedWords.isEmpty else { return hypothesis }
        let newWords = hypothesis.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !newWords.isEmpty else { return hypothesis }

        let maxOverlap = min(newWords.count, committedWords.count)
        for n in stride(from: maxOverlap, through: 1, by: -1) {
            let committedSuffix = committedWords.suffix(n)
            let newPrefix = newWords.prefix(n)
            if zip(committedSuffix, newPrefix).allSatisfy({ normalize($0) == normalize($1) }) {
                return newWords.dropFirst(n).joined(separator: " ")
            }
        }
        return hypothesis
    }

    private static func normalize(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    // MARK: - Resampling do 16 kHz mono (whisper.cpp wymaga dokładnie tego formatu;
    // `AudioCapture` dostarcza bufor w formacie natywnym sprzętu, patrz jego doc-comment)

    private func resample(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        if converter == nil || converterSourceFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converterSourceFormat = buffer.format
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return nil }

        var provided = false
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, conversionError == nil, let channelData = outBuffer.floatChannelData else {
            log.error("Konwersja audio do 16kHz nie powiodła się: \(conversionError?.localizedDescription ?? "?", privacy: .public)")
            return nil
        }
        return Array(UnsafeBufferPointer(start: channelData[0], count: Int(outBuffer.frameLength)))
    }
}
