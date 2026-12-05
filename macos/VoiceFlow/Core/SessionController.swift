import AVFoundation
import AppKit
import QuartzCore
import os.log

/// Maszyna stanów dyktowania: idle → arming → listening → finalizing → done.
/// Spina `AudioCapture`, `SpeechEngine`, `Segmenter`, `TextDiffer`, `Formatter`
/// i `TextInjecting` — to jest jedyne miejsce, które zna wszystkie naraz.
@MainActor
final class SessionController {
    enum State: Equatable {
        case idle
        case arming
        case listening
        case finalizing
        case done
        case error(String)
    }

    private let log = Logger(subsystem: "io.github.avejapl.voiceflow", category: "SessionController")

    private let audioCapture: AudioCapture
    private let engine: SpeechEngine
    private let segmenter: Segmenter
    private let differ: TextDiffer
    private let formatter: Formatter
    private let injector: TextInjecting & ClipboardInjecting
    private let focusProbe: FocusProbe
    private let notesStore: NotesStore
    private let ducking: DictationDucking
    /// Zdalne ściszanie używa TEGO SAMEGO duckera co własny skrót — tylko
    /// wyzwolonego cudzym zdarzeniem. Świadomie nie dotyka izolacji mikrofonu:
    /// podmiana systemowego wejścia ma sens, gdy to JA mówię, nie gdy mówi ktoś
    /// obok.
    private let remoteDucker: AudioDucking
    private(set) var room: RoomClient!
    private var roomTileTimer: Timer?
    private let claudeUsage = ClaudeUsageCounter()
    private var roomLink: RoomLink?
    private var currentRoomConfiguration = RoomConfiguration()
    private var roomDefaultsObserver: NSObjectProtocol?

    private(set) var state: State = .idle {
        didSet { onStateChange?(state) }
    }
    private(set) var currentText: String = "" {
        didSet { onTextChange?(currentText) }
    }

    var onStateChange: ((State) -> Void)?
    /// Pełny narastający tekst tej sesji dyktowania (to, co faktycznie trafia
    /// do dokumentu — może obejmować kilka wypowiedzi przy kontynuacji myśli).
    var onTextChange: ((String) -> Void)?
    /// TYLKO to, co powiedziano w BIEŻĄCYM wciśnięciu skrótu — do pilla. Przy
    /// kontynuacji tej samej myśli `onTextChange` rośnie od początku sesji, ale
    /// pill ma pokazywać jedynie świeżą wypowiedź, nie stary tekst sprzed kliknięcia.
    var onUtteranceTextChange: ((String) -> Void)?
    /// Poziom audio (RMS 0…1) dla waveformu w pillu. Wołane na głównym wątku.
    var onAudioLevel: ((Float) -> Void)?
    /// Log latencji: onset mowy → pierwszy widoczny tekst w polu (kryterium 4 z kontraktu).
    var onFirstTextLatency: ((TimeInterval) -> Void)?
    /// Notatka zapisana w lokalnej historii — do wysyłki kopii na konto
    /// (`HistoryUploader`). Osobny hak od `onUtteranceFinished`, bo tamten
    /// jest zajęty przez `RemoteMicClient` (ramka `injected` dla telefonu).
    var onNoteSaved: ((Note) -> Void)?

    /// Wypowiedź domknięta: tekst końcowy + czy trafił do aplikacji docelowej.
    /// Pusta wypowiedź woła z pustym tekstem. Używane przez `RemoteMicClient`
    /// do ramki `injected` dla telefonu — telefon czeka na to potwierdzenie
    /// z timeoutem, więc hak MUSI być wołany na każdej ścieżce zakończenia.
    var onUtteranceFinished: ((String, Bool) -> Void)?
    /// Wypowiedź zaczęła się od frazy asystenta („voice command …”). Tekst NIE
    /// trafia do aplikacji; dostaje go asystent (reszta po frazie, może być pusta).
    var onAssistantCommand: ((String) -> Void)?
    /// Rozmowa z asystentem trwa — każda wypowiedź idzie do niego bez frazy.
    var isAssistantConversationActive: (() -> Bool)?
    /// Ustawiane przed `beginUtterance()` przez osobny skrót asystenta: ta
    /// jedna wypowiedź idzie do asystenta niezależnie od treści.
    var nextUtteranceForAssistant = false
    private var utteranceForAssistant = false
    /// Ile znaków FAKTYCZNIE wpisaliśmy na żywo w tej wypowiedzi. `differ`
    /// śledzi hipotezę, nie to, co dotarło do pola — po przełączeniu na
    /// wstawianie na końcu te dwie wartości się rozjeżdżają.
    private var liveTypedCount = 0
    /// Faza domykania widoczna w pillu: „Przepisuję” → „Wygładzam”.
    var onFinalizingDetail: ((String) -> Void)?
    private let polisher = TextPolisher()

    private var updatesTask: Task<Void, Never>?
    private var speechOnsetAt: CFTimeInterval?
    private var utteranceStartedAt: Date?
    private var reportedFirstTextLatency = false
    private(set) var currentInjectionMode: InjectionMode = .liveTyping
    private var rawTextAccumulator: String = ""
    /// Ustawienie użytkownika (§UI/SettingsView, `SettingsKeys.insertionMode`)
    /// — gdy „Pokaż w pillu, wstaw na końcu", wymuszamy schowek zawsze, nie
    /// tylko dla aplikacji z listy wyjątków `FocusProbe`.
    private static var userForcedClipboardMode: Bool {
        UserDefaults.standard.string(forKey: SettingsKeys.insertionMode) == InsertionMode.showThenInsert.rawValue
    }
    /// Czy ostatnie `applyFinal` dowiozło tekst do aplikacji docelowej.
    private(set) var lastInjectionSucceeded = true
    /// `id` bieżącej notatki dla ciągu kontynuowanych wypowiedzi — ta sama myśl
    /// nadpisuje jedną notatkę zamiast tworzyć nową przy każdym puszczeniu skrótu.
    private var currentNoteID: UUID?
    /// Czy pokój dostał już raport za bieżącą wypowiedź — chroni przed drugim
    /// raportem (serwer widziałby widmową wypowiedź) i przed jego brakiem.
    private var roomReportedThisUtterance = false

    init(
        audioCapture: AudioCapture = AudioCapture(),
        engine: SpeechEngine,
        segmenter: Segmenter = Segmenter(),
        differ: TextDiffer = TextDiffer(),
        formatter: Formatter = Formatter(),
        injector: TextInjecting & ClipboardInjecting = TextInjector(),
        focusProbe: FocusProbe = FocusProbe(),
        notesStore: NotesStore = NotesStore(),
        audioDucker: AudioDucking = AudioDucker(),
        discordMuteToggle: DiscordMuteToggling = DiscordMuteToggle(),
        discordPresence: DiscordPresenceReporting = DiscordPresence(),
        room: RoomClient? = nil
    ) {
        self.audioCapture = audioCapture
        self.engine = engine
        self.segmenter = segmenter
        self.differ = differ
        self.formatter = formatter
        self.injector = injector
        self.focusProbe = focusProbe
        self.notesStore = notesStore
        self.ducking = DictationDucking(ducker: audioDucker, discordMute: discordMuteToggle, presence: discordPresence)
        self.remoteDucker = audioDucker
        if let room {
            self.room = room
        } else {
            rebuildRoom(with: RoomConfiguration.fromDefaults())
            observeRoomConfigurationChanges()
        }
    }

    /// Odtwarza klienta pokoju dla PODANEJ konfiguracji.
    ///
    /// Musi dać się zrobić po starcie aplikacji, bo do pokoju dołącza się w
    /// trakcie działania, a nie przed uruchomieniem. Wcześniej konfiguracja była
    /// czytana dokładnie raz, w konstruktorze: po dołączeniu do pokoju klient
    /// wciąż trzymał starą, pustą konfigurację, więc `RoomClient.send` odrzucało
    /// każde „zaczynam mówić" na `guard config.enabled`, a `RoomLink` łączyło się
    /// z pustym kodem i tokenem. Objaw: jesteś w pokoju, mówisz na Macu, a tablica
    /// w przeglądarce nigdy Cię nie pokazuje.
    private func rebuildRoom(with configuration: RoomConfiguration) {
        roomLink?.stop()
        roomLink = nil

        let link = RoomLink(config: configuration) { [weak self] in
            Task { @MainActor in self?.room?.onDisconnected() }
        }
        link.onConnected = { [weak self] in
            Task { @MainActor in self?.room?.onReconnected() }
        }
        room = RoomClient(
            config: configuration,
            onRemoteSpeaking: { [weak self] _ in self?.remoteDucker.start() },
            onRemoteSilence: { [weak self] in self?.remoteDucker.stop() },
            transport: link
        )
        roomLink = link
        currentRoomConfiguration = configuration
        // Bez sensownej konfiguracji nie ma po co otwierać gniazda: adres byłby
        // `…/ws?room=&token=`, serwer by go odrzucił, a klient wpadłby w pętlę
        // ponawiania w nieskończoność.
        guard configuration.isUsable else {
            DebugLog.write("Room", "brak konfiguracji pokoju — nie łączę")
            return
        }
        DebugLog.write("Room", "łączę z pokojem \(configuration.code) na \(configuration.server)")
        link.start()
        startRoomTiles()
    }

    /// Kafelki tablicy pokoju (co gra, zużycie Claude Code) co `roomTileInterval`
    /// — ten sam rytm co w wersji linuksowej (`daemon.py`, `NOW_PLAYING_SECONDS`).
    /// Osobny zegar, a nie doklejenie do pulsu: puls musi być krótki i pewny, a
    /// to jest czytanie plików i pytanie odtwarzacza.
    static let roomTileInterval: TimeInterval = 5

    private func startRoomTiles() {
        roomTileTimer?.invalidate()
        roomTileTimer = Timer.scheduledTimer(withTimeInterval: Self.roomTileInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pushRoomTiles() }
        }
        pushRoomTiles()
    }

    private func pushRoomTiles() {
        guard room != nil, currentRoomConfiguration.isUsable else { return }
        // Oba odczyty schodzą z głównego wątku: jeden pyta AppleScriptem
        // odtwarzacz, drugi przechodzi po transkryptach Claude Code. Na głównym
        // wątku byłoby to zacięcie interfejsu co pięć sekund.
        Task.detached(priority: .utility) { [weak self] in
            let track = NowPlaying.currentTrack()
            let usage = await self?.claudeUsage.currentPayload()
            await MainActor.run { [weak self] in
                guard let self, let room else { return }
                room.reportNowPlaying(track)
                room.reportClaudeUsage(usage)
            }
        }
    }

    /// Dołączenie i wyjście z pokoju dzieje się w UI (zakładka Pokój albo
    /// Ustawienia) i zapisuje się do `UserDefaults`. Obserwujemy je tutaj, żeby
    /// nie trzeba było przekazywać `SessionController` przez pół drzewa widoków —
    /// i żeby zadziałało niezależnie od tego, KTÓRE miejsce zmieniło ustawienie.
    private func observeRoomConfigurationChanges() {
        roomDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let fresh = RoomConfiguration.fromDefaults()
                guard fresh != self.currentRoomConfiguration else { return }
                DebugLog.write("Room", "konfiguracja pokoju zmieniona — przełączam klienta")
                self.rebuildRoom(with: fresh)
            }
        }
    }

    /// Wołane RAZ przy starcie aplikacji — patrz `SpeechEngine.prewarm`.
    @discardableResult
    func prewarm() async -> Bool {
        // WYŁĄCZONE 2026-08-09. `pinToCurrentDefaultInput()` (przypięcie
        // silnika do konkretnego urządzenia przez AudioUnitSetProperty) miało
        // umożliwić izolację mikrofonu przez BlackHole, ale rozjeżdża wewnętrzny
        // stan AVAudioEngine: `installTapOnBus` rzucał potem NSException →
        // SIGABRT → CAŁA APLIKACJA padała przy KAŻDYM dyktowaniu (dwa raporty
        // awarii, 17:33 i 17:36). Podstawowa funkcja jest ważniejsza niż
        // wyciszanie Discorda — wracamy do systemowego domyślnego wejścia.
        // audioCapture.pinToCurrentDefaultInput()
        do {
            try await engine.prewarm()
            startConsumingUpdates()
            log.info("SessionController prewarmed")
            return true
        } catch {
            fail("Prewarm nie powiódł się: \(error.localizedDescription)")
            log.error("Prewarm failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Zgłasza błąd i NATYCHMIAST wraca do `.idle`.
    ///
    /// `.error` jest komunikatem, nie stanem, w którym wolno utknąć. Wcześniej
    /// stan zostawał w `.error` na zawsze: pill pokazywał komunikat przez 3 s i
    /// znikał, ale `beginUtterance()` przepuszcza wyłącznie `.idle`/`.done`, więc
    /// KAŻDE następne wciśnięcie skrótu było po cichu ignorowane — bez pilla, bez
    /// nagrywania, bez śladu. Nieudany `prewarm()` przy starcie aplikacji
    /// unieruchamiał w ten sposób dyktowanie aż do restartu. Zgłoszenie
    /// 2026-08-11: „jak dyktuję, to nic się nie pojawia; czasem się pojawia,
    /// czasem nie".
    ///
    /// Dwa przejścia pod rząd są celowe i UI na nie liczy: `updatePill` pokazuje
    /// kartę błędu na `.error`, a następujące `.idle` jej nie gasi, bo gasi tylko
    /// fazy `.arming`/`.listening`/`.transcribing`.
    private func fail(_ message: String) {
        DebugLog.write("Session", "BŁĄD: \(message)")
        state = .error(message)
        state = .idle
    }

    /// Skrót wciśnięty — tylko odkręca kurek audio, sesja ASR już istnieje.
    /// Wciśnięcie w trakcie domykania poprzedniej wypowiedzi — start rusza sam,
    /// gdy tylko domykanie się skończy. Bez tego drugi klik szybkiego dwukliku
    /// (dyktowanie bez trzymania) trafiał w `.finalizing` pierwszego kliku
    /// i po cichu przepadał.
    private var beginPendingAfterFinish = false

    func beginUtterance() {
        if state == .finalizing {
            DebugLog.write("Session", "beginUtterance w trakcie domykania — zakolejkowany, ruszy po finiszu")
            beginPendingAfterFinish = true
            return
        }
        guard state == .idle || state == .done else {
            // Kiedyś ta ścieżka była niema, a stan potrafił utknąć w `.error` na
            // zawsze — skrót przestawał cokolwiek robić i nie było jak zobaczyć
            // dlaczego. `.error` już nie utyka (patrz `fail`), ale jeśli kiedyś
            // wciśnięcie znów przepadnie, log ma o tym powiedzieć wprost.
            DebugLog.write("Session", "beginUtterance POMINIĘTY — stan to \(state), nie .idle/.done")
            return
        }
        let (allowed, blockedBy) = room.mayStart()
        if !allowed {
            // Ktoś inny w pokoju mówi. Mikrofon się nie rusza, a pill mówi KTO —
            // „nie działa" bez powodu jest gorsze niż brak funkcji.
            DebugLog.write("Room", "beginUtterance zablokowany: mówi \(blockedBy ?? "ktoś inny")")
            fail("\(blockedBy ?? "Ktoś inny") teraz dyktuje")
            return
        }
        state = .arming

        // Flow displays interim words in its own panel and always pastes once.
        // Querying another app's Accessibility tree here can delay microphone start.
        let focus: FocusInfo
        if engine is CloudSpeechEngine || Self.userForcedClipboardMode {
            focus = FocusInfo(frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                              mode: .clipboardFallback)
        } else {
            focus = focusProbe.currentFocus()
        }
        currentInjectionMode = focus.mode

        // KAŻDE wciśnięcie skrótu to ZAWSZE nowa, niezależna wypowiedź — nie
        // doklejamy do poprzedniej, nawet przy bardzo krótkiej przerwie
        // (zgłoszenie 2026-08-10: dyktowanie do Promptera krótkimi frazami
        // sklejało się w jedno zdanie, bo wcześniej działał próg "kontynuacji
        // tej samej myśli" przy przerwie < 1,5 s — usunięty na życzenie).
        //
        // Cały stan wypowiedzi startuje od zera — łącznie z `rawTextAccumulator`,
        // bo silniki ASR czyszczą teraz swój transkrypt w `beginUtterance()`.
        // Wcześniej stan silnika narastał przez cały czas życia procesu i to
        // miejsce próbowało go odciąć, porównując prefiks tekstu sprzed skrótu.
        // Whisper rutynowo POPRAWIA już skomitowane słowa, więc prefiks
        // przestawał pasować i kod świadomie brał całość: druga wypowiedź
        // niosła w sobie pierwszą, wklejała ją ponownie i zapisywała obie w
        // jednej notatce. Przyczyna leżała w silniku i tam została naprawiona.
        differ.reset()
        currentText = ""
        currentNoteID = nil
        rawTextAccumulator = ""
        liveTypedCount = 0
        utteranceForAssistant = nextUtteranceForAssistant || (isAssistantConversationActive?() ?? false)
        nextUtteranceForAssistant = false
        // Wypowiedź do asystenta nie może wpisywać się na żywo do aplikacji.
        if utteranceForAssistant { currentInjectionMode = .clipboardFallback }
        onUtteranceTextChange?("")
        DebugLog.write("Session", "beginUtterance: frontmost=\(focus.frontmostBundleID ?? "nil"), mode=\(focus.mode)")
        speechOnsetAt = nil
        reportedFirstTextLatency = false
        utteranceStartedAt = Date()

        do {
            audioCapture.onBuffer = { [weak self] buffer, _ in
                self?.engine.feed(buffer)
            }
            audioCapture.onLevel = { [weak self] level, _ in
                self?.handleLevel(level)
            }
            engine.beginUtterance()
            (engine as? CloudSpeechEngine)?.setSkipPolishForCurrentUtterance(utteranceForAssistant)
            try audioCapture.start()
            state = .listening
            room.reportStarted()

            // DOPIERO TERAZ ducking/izolacja mikrofonu. Kolejność jest
            // krytyczna: `ducking.begin()` podmienia SYSTEMOWE domyślne
            // wejście audio na BlackHole. Uruchomione PRZED `audioCapture
            // .start()` wyrywało urządzenie spod nóg własnemu silnikowi —
            // `AVAudioEngine.installTap` rzucał NSException i CAŁA APLIKACJA
            // padała z SIGABRT przy każdym dyktowaniu (raport awarii
            // 2026-08-09 17:33). Najpierw łapiemy prawdziwy mikrofon, potem
            // odcinamy go reszcie systemu.
            ducking.begin()
        } catch {
            engine.cancelUtterance()
            log.error("AudioCapture start failed: \(error.localizedDescription, privacy: .public)")
            // KRYTYCZNE: bez tego nieudany start zostawiał wyciszony mikrofon
            // systemowy i przyciszone audio NA ZAWSZE — `endUtterance` odbija
            // się od guardu `state == .listening` i nigdy nie cofa duckingu.
            ducking.end()
            audioCapture.stop()
            fail("Start mikrofonu nie powiódł się: \(error.localizedDescription)")
        }
    }

    /// Skrót puszczony — domykamy segment, formatujemy, wstrzykujemy finał, zapisujemy notatkę.
    func endUtterance() {
        if state == .finalizing {
            // The next hold was released before the previous recognition ended.
            beginPendingAfterFinish = false
            return
        }
        guard state == .listening else {
            DebugLog.write("Session", "endUtterance POMINIĘTY — stan to \(state), nie .listening; cofam ducking awaryjnie")
            // Sesja nie doszła do .listening (błąd startu albo wyścig) — mimo to
            // MUSIMY cofnąć ducking/izolację mikrofonu, inaczej użytkownik
            // zostaje niesłyszalny bez żadnego sygnału dlaczego.
            ducking.end()
            return
        }
        state = .finalizing
        audioCapture.stop()

        // Pokój i dźwięk zwalniamy TERAZ, w momencie puszczenia skrótu — nie po
        // przebiegu końcowym. Mówienie skończyło się fizycznie w tej chwili;
        // liczenie transkrypcji to prywatna sprawa tego Maca. Wcześniej oba
        // działy się dopiero po `await engine.endUtterance()` (kilka sekund na
        // dużym modelu) i przez cały ten czas pokój trzymał nas jako mówiącego:
        // Filip zablokowany, muzyka u wszystkich ściszona, a my tylko liczyliśmy.
        //
        // Liczba słów do rankingu bierze się z tekstu strumieniowego — przebieg
        // końcowy bywa o słowo dokładniejszy, ale ranking nie jest wart
        // przetrzymywania całego pokoju do końca analizy.
        let streamedText = differ.displayedText
        let streamedWords = streamedText.split(whereSeparator: { $0.isWhitespace }).count
        let duration = utteranceStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        roomReportedThisUtterance = false
        if streamedWords > 0 {
            room.reportFinished(words: streamedWords, seconds: duration)
            roomReportedThisUtterance = true
        }
        // Brak tekstu strumieniowego to już NIE jest dowód ciszy: przy
        // wyłączonym podglądzie na żywo strumień celowo nie istnieje, a liczba
        // słów będzie znana dopiero po przebiegu końcowym. Raport idzie wtedy
        // z `finishUtterance` — na GPU to ułamek sekundy, nie sekundy.
        ducking.end()

        Task { [weak self] in await self?.finishUtterance() }
    }

    /// Druga połowa `endUtterance()`, wykonywana PO tym, jak silnik naprawdę
    /// skończył liczyć.
    ///
    /// Wcześniej wszystko poniżej działo się synchronicznie tuż po
    /// `engine.endUtterance()`, które jedynie zlecało pracę i wracało natychmiast —
    /// więc `differ.displayedText` czytany w następnej linijce nie zawierał jeszcze
    /// końcówki wypowiedzi. Test end-to-end maskował to `sleep`em 700 ms.
    private func finishUtterance() async {
        // `engineFinal` to pełny przebieg po całym nagraniu (whisper). `nil` znaczy
        // „nie mam nic lepszego" — wtedy zostaje tekst narosły w strumieniu, tak jak
        // dla silnika Apple.
        onFinalizingDetail?("Przepisuję")
        let engineFinal = await engine.endUtterance()
        let finalRaw = engineFinal ?? differ.displayedText
        var rawForHistory = rawTextAccumulator.isEmpty ? finalRaw : rawTextAccumulator
        var alreadyPolished = false
        if let cloud = engine as? CloudSpeechEngine, engineFinal != nil {
            rawForHistory = cloud.lastRawText
            alreadyPolished = cloud.lastWasPolished
        }

        // „voice command …” na początku albo trwająca rozmowa / skrót asystenta:
        // to polecenie dla asystenta, nie tekst do wklejenia.
        let prefixed = DictationCommands.assistantCommand(in: rawForHistory) ?? DictationCommands.assistantCommand(in: finalRaw)
        let forAssistant = utteranceForAssistant && !finalRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if FlowSettings.assistantEnabled, let command = prefixed ?? (forAssistant ? TranscriptCleanup.basic(finalRaw) : nil) {
            DebugLog.write("Session", "fraza asystenta — przekazuję polecenie (\(command.count) znaków), nic nie wklejam")
            if !roomReportedThisUtterance {
                roomReportedThisUtterance = true
                room.reportCancelled()
            }
            if liveTypedCount > 0 {
                // Hipotezy zdążyły trafić do pola — kasujemy dokładnie tyle,
                // ile wpisaliśmy, niezależnie od trybu na końcu.
                try? injector.apply(InjectionPlan(deleteCount: liveTypedCount, insert: ""))
                liveTypedCount = 0
                differ.reset()
            }
            segmenter.reset()
            onUtteranceFinished?("", false)
            currentText = ""
            state = .done
            state = .idle
            onAssistantCommand?(command)
            if beginPendingAfterFinish {
                beginPendingAfterFinish = false
                beginUtterance()
            }
            return
        }

        var cleaned = alreadyPolished ? finalRaw : TranscriptCleanup.basic(finalRaw)
        if !(engine is CloudSpeechEngine), !alreadyPolished, FlowSettings.polishEnabled, !cleaned.isEmpty {
            onFinalizingDetail?("Wygładzam")
            let vocabulary = (UserDefaults.standard.stringArray(forKey: SettingsKeys.customVocabulary) ?? []) + CloudSpeechEngine.builtInKeywords
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
            if let polished = await polisher.polish(cleaned, context: .init(appName: app, vocabulary: vocabulary)) {
                cleaned = polished
            }
        }
        let (withoutEnter, pressEnter) = FlowSettings.pressEnterCommand
            ? DictationCommands.stripPressEnter(cleaned) : (cleaned, false)
        let formatted = formatter.format(withoutEnter, isSentenceStart: true, endsUtterance: true)

        // Puszczenie skrótu ZANIM ASR zdążył cokolwiek zwrócić (bardzo szybkie
        // stuknięcie, albo cisza) dawało puste `formatted` — a `applyFinal`
        // i tak nadpisywało schowek pustką i wysyłało ⌘V: przy zaznaczonym
        // tekście w polu docelowym to KASOWAŁO zaznaczenie bez żadnej korzyści.
        // Zaobserwowane realnie: 9 pustych applyFinal z rzędu w jednej sesji.
        if !formatted.isEmpty {
            applyFinal(formatted)
            if pressEnter, lastInjectionSucceeded {
                // Wklejenie ⌘V musi dojść do aplikacji, zanim naciśniemy Return.
                try? await Task.sleep(nanoseconds: 120_000_000)
                try? CGEventKeyCombo.post(keyCode: 36, flags: [])
                DebugLog.write("Inject", "komenda „enter” — naciśnięty Return")
            }

            let duration = utteranceStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            let noteID = currentNoteID ?? UUID()
            currentNoteID = noteID
            let note = Note(
                id: noteID,
                finalText: formatted,
                rawText: rawForHistory,
                targetBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                duration: duration,
                injected: lastInjectionSucceeded
            )
            notesStore.upsert(note)
            onNoteSaved?(note)
            // Ścieżka z podglądem raportuje do pokoju już w `endUtterance()`
            // (w chwili fizycznego końca mówienia). Bez podglądu liczba słów
            // jest znana dopiero tutaj — raportujemy raz, nigdy dwa razy.
            if !roomReportedThisUtterance {
                roomReportedThisUtterance = true
                room.reportFinished(
                    words: formatted.split(whereSeparator: { $0.isWhitespace }).count,
                    seconds: duration
                )
            }
        } else {
            DebugLog.write("Inject", "applyFinal pominięty — pusty tekst (nic nie rozpoznano)")
            // Cisza też musi zwolnić pokój, inaczej reszta czeka na puls.
            if !roomReportedThisUtterance {
                roomReportedThisUtterance = true
                room.reportCancelled()
            }
        }
        segmenter.reset()
        onUtteranceFinished?(formatted, !formatted.isEmpty && lastInjectionSucceeded)
        state = .done
        state = .idle
        if beginPendingAfterFinish {
            beginPendingAfterFinish = false
            beginUtterance()
        }
    }

    /// Escape podczas `.listening` (§Zadanie 2 audytu — Linux ma `voiceflow
    /// cancel`, Mac nie miał ŻADNEGO sposobu przerwać dyktowanie bez
    /// wstrzyknięcia). Mirror `endUtterance()` co do zatrzymania audio/silnika
    /// i cofnięcia duckingu/izolacji mikrofonu, ale BEZ czytania
    /// `differ.displayedText`, BEZ `formatter.format`, BEZ `applyFinal` i BEZ
    /// zapisu notatki — użytkownik dostaje ciszę, zero wstrzykniętego tekstu.
    func cancelUtterance() {
        guard state == .listening else {
            DebugLog.write("Session", "cancelUtterance POMINIĘTY — stan to \(state), nie .listening")
            return
        }
        DebugLog.write("Session", "cancelUtterance: Escape — przerywam dyktowanie bez wstrzykiwania")
        beginPendingAfterFinish = false
        // `cancelUtterance`, NIE `endUtterance`: to drugie wymuszało jeszcze jedno
        // dekodowanie, którego wynik wpadał do strumienia już po anulowaniu i
        // doklejał się do następnej wypowiedzi. Escape ma znaczyć „zapomnij".
        engine.cancelUtterance()
        audioCapture.stop()
        segmenter.reset()
        room.reportCancelled()
        state = .idle
        ducking.end()
    }

    // MARK: - Test bez mikrofonu

    /// Przepuszcza SZTUCZNĄ hipotezę przez DOKŁADNIE tę samą ścieżkę co
    /// prawdziwe dyktowanie (`FocusProbe` → `TextDiffer` → `TextInjector`),
    /// z pominięciem tylko audio/ASR. Do diagnozy "log mówi OK, tekst się nie
    /// wkleja" bez konieczności mówienia do mikrofonu — izoluje wstrzykiwanie
    /// od jakości rozpoznawania mowy. Wywoływane z menu "Test wstrzykiwania".
    func runInjectionSelfTest() async {
        guard state == .idle || state == .done else {
            DebugLog.write("SelfTest", "pominięty — stan zajęty: \(state)")
            return
        }
        state = .arming
        let focus = focusProbe.currentFocus()
        currentInjectionMode = Self.userForcedClipboardMode ? .clipboardFallback : focus.mode
        DebugLog.write("SelfTest", "START frontmost=\(focus.frontmostBundleID ?? "nil") mode=\(focus.mode)")
        differ.reset()
        currentText = ""
        rawTextAccumulator = ""
        state = .listening

        let steps = [
            "To", "To jest", "To jest test", "To jest test wstrzykiwania",
            "To jest test wstrzykiwania bez mikrofonu"
        ]
        for step in steps {
            handle(.volatile(step))
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        handle(.committed(steps.last!))

        state = .finalizing
        let finalRaw = differ.displayedText
        let formatted = formatter.format(finalRaw, isSentenceStart: true, endsUtterance: true)
        DebugLog.write("SelfTest", "przed applyFinal, differ.displayedText=\"\(finalRaw)\"")
        applyFinal(formatted)
        state = .done
        state = .idle
        DebugLog.write("SelfTest", "KONIEC")
    }

    // MARK: - Konsumpcja strumienia ASR

    private func startConsumingUpdates() {
        updatesTask?.cancel()
        updatesTask = Task { [weak self] in
            guard let self else { return }
            for await update in engine.updates {
                await self.handle(update)
            }
        }
    }

    private func handle(_ update: TranscriptUpdate) {
        if engine is CloudSpeechEngine, case .volatile(let preview) = update {
            if state == .listening { onUtteranceTextChange?(preview) }
            return
        }
        switch update {
        case .volatile(let text):
            rawTextAccumulator = text
            // `differ` MUSI dostać tylko BIEŻĄCĄ wypowiedź, nie całą historię
            // trwałego silnika — inaczej drugie dyktowanie wkleja też pierwsze.
            applyLive(differ.diff(toHypothesis: utteranceLocalText(text)))
            reportUtteranceOnlyText()
            reportFirstTextLatencyIfNeeded()
        case .committed(let text):
            rawTextAccumulator = text
            let formatted = formatter.format(utteranceLocalText(text), isSentenceStart: true, endsUtterance: false)
            applyLive(differ.freeze(committedText: formatted))
            reportUtteranceOnlyText()
            reportFirstTextLatencyIfNeeded()
        case .finalized(let text):
            applyFinal(formatter.format(utteranceLocalText(text), isSentenceStart: true, endsUtterance: true))
        }
    }

    /// Hipoteza silnika dotyczy już wyłącznie bieżącej wypowiedzi — silniki
    /// czyszczą transkrypt w `beginUtterance()`. Zostaje samo przycięcie
    /// białych znaków; nic tu nie odejmujemy od tekstu.
    private func utteranceLocalText(_ fullHypothesis: String) -> String {
        fullHypothesis.trimmingCharacters(in: .whitespaces)
    }

    /// Pill dostaje hipotezę bieżącej wypowiedzi, lekko sformatowaną do
    /// wyświetlenia — nie wpływa to na `differ`/wstrzykiwanie, tylko na widok.
    private func reportUtteranceOnlyText() {
        let display = formatter.format(utteranceLocalText(rawTextAccumulator), isSentenceStart: true, endsUtterance: false)
        onUtteranceTextChange?(display)
    }

    private func handleLevel(_ rms: Float) {
        let now = CACurrentMediaTime()
        if let event = segmenter.process(rms: rms, at: now), event == .speechStarted {
            speechOnsetAt = now
        }
        onAudioLevel?(rms)
    }

    private func reportFirstTextLatencyIfNeeded() {
        guard !reportedFirstTextLatency, let onset = speechOnsetAt else { return }
        reportedFirstTextLatency = true
        let latency = CACurrentMediaTime() - onset
        onFirstTextLatency?(latency)
        log.info("Pierwszy widoczny tekst po \(latency * 1000, format: .fixed(precision: 0), privacy: .public) ms od onsetu mowy")
    }

    // MARK: - Wstrzykiwanie

    private func applyLive(_ plan: InjectionPlan) {
        guard !plan.isNoop else {
            currentText = differ.displayedText
            return
        }
        currentText = differ.displayedText
        guard currentInjectionMode == .liveTyping else { return }
        // Początek wypowiedzi wygląda na „voice command…”: przechodzimy na
        // wstawianie na końcu, ZANIM cokolwiek trafi do pola. Inaczej fraza
        // asystenta zostałaby wpisana (albo nadpisała zaznaczenie).
        if FlowSettings.assistantEnabled, liveTypedCount == 0, DictationCommands.mayBeAssistantPrefix(differ.displayedText) {
            DebugLog.write("Inject", "początek jak fraza asystenta — wstrzymuję pisanie na żywo")
            currentInjectionMode = .clipboardFallback
            return
        }
        do {
            try injector.apply(plan)
            liveTypedCount = differ.displayedText.count
            DebugLog.write("Inject", "live OK: delete=\(plan.deleteCount) insert=\"\(plan.insert)\"")
        } catch {
            log.error("Injection failed, przełączam na tryb schowka: \(error.localizedDescription, privacy: .public)")
            DebugLog.write("Inject", "live FAILED: \(error) — przełączam na schowek")
            currentInjectionMode = .clipboardFallback
        }
    }

    private func applyFinal(_ text: String) {
        currentText = text
        // Zakładamy sukces i zdejmujemy flagę dopiero na złapanym błędzie —
        // historia ma odnotować, że tekst NIE trafił do aplikacji, bo wtedy
        // jest jedynym miejscem, z którego da się go odzyskać.
        lastInjectionSucceeded = true
        DebugLog.write("Inject", "applyFinal mode=\(currentInjectionMode) text=\"\(text)\"")
        switch currentInjectionMode {
        case .liveTyping:
            // NIE ufamy, że wszystkie pojedyncze znaki wysłane w trakcie mówienia
            // naprawdę wylądowały — CGEvent bez błędu nie znaczy bez utraty (log
            // z 2026-08-09: same "OK", a tekst w polu się nie zgadzał, zwłaszcza
            // w aplikacjach na Electronie). Na FINALE kasujemy tyle znaków, ile
            // NASZ model mówi że powinno tam być, i wklejamy poprawny tekst przez
            // schowek — to najbardziej niezawodna ścieżka jaką mamy, ta sama co
            // uniwersalny fallback, więc ostateczny wynik jest deterministyczny
            // nawet jeśli po drodze coś z żywego wpisywania nie trafiło.
            let charsToClear = differ.displayedText.count
            let frontmostBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            do {
                if charsToClear > 0 {
                    try injector.apply(InjectionPlan(deleteCount: charsToClear, insert: ""))
                }
                try injector.insertViaClipboard(text)
                differ.forceSet(text)
                let frontmostAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
                DebugLog.write("Inject", "final: cleared \(charsToClear) chars, pasted via clipboard OK, frontmost \(frontmostBefore) -> \(frontmostAfter)")
            } catch {
                lastInjectionSucceeded = false
                log.error("Final injection failed: \(error.localizedDescription, privacy: .public)")
                DebugLog.write("Inject", "final backspace+paste FAILED: \(error)")
            }
        case .clipboardFallback:
            do {
                try injector.insertViaClipboard(text)
                DebugLog.write("Inject", "final clipboard OK")
            } catch {
                lastInjectionSucceeded = false
                DebugLog.write("Inject", "final clipboard FAILED: \(error)")
            }
        }
    }
}

protocol ClipboardInjecting {
    @MainActor func insertViaClipboard(_ text: String) throws
}
extension TextInjector: ClipboardInjecting {}
