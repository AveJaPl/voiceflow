import XCTest
import AVFoundation
@testable import VoiceFlow

/// Zbiera update'y z `SpeechEngine.updates` (AsyncStream) w tle — bezpieczne
/// odpytywanie z testu bez blokowania się na strumieniu, który nigdy się nie
/// kończy (`continuation.finish()` nie jest wołane, tak samo jak w
/// `AppleSpeechEngine` — silnik żyje przez cały czas procesu).
private actor UpdateCollector {
    private(set) var firstPartial: String?
    private(set) var latestText = ""

    func record(_ update: TranscriptUpdate) {
        switch update {
        case .volatile(let text):
            if firstPartial == nil, !text.isEmpty { firstPartial = text }
            latestText = text
        case .committed(let text):
            latestText = text
        case .finalized(let text):
            latestText = text
        }
    }
}

private final class RecordingInjector: TextInjecting, ClipboardInjecting {
    private(set) var applyPlans: [InjectionPlan] = []
    private(set) var clipboardTexts: [String] = []
    func apply(_ plan: InjectionPlan) throws { applyPlans.append(plan) }
    func insertViaClipboard(_ text: String) throws { clipboardTexts.append(text) }
}

/// Ducking/mute BEZ dotykania realnego audio systemowego ani CGEvent — testy
/// mają zero efektów ubocznych na maszynie, niezależnie od tego, co akurat
/// jest ustawione w prawdziwych `AudioDucker`/`DiscordMuteToggle`.
private final class NoOpDucking: AudioDucking {
    func start() {}
    func stop() {}
}
private final class NoOpDiscordMute: DiscordMuteToggling {
    func start() {}
    func stop() {}
}

/// Kryteria weryfikacji #3, #4, #5 planu (docs/plans/whisper-local-engine-pl.md):
/// prawdziwy plik WAV wpychany w tempie rzeczywistym przez `feed()`, bez
/// mikrofonu, bez sieci (model pobrany/załadowany PRZED pomiarem w `prewarm()`
/// — sieć podczas transkrypcji zweryfikowana ręcznie `lsof`, patrz raport
/// agenta), pierwszy partial i finalny tekst zalogowane przez `DebugLog`.
final class WhisperSpeechEngineTests: XCTestCase {
    /// Treść fixture (`say -v Zosia -o ... `, potem `ffmpeg` do 16kHz mono WAV)
    /// — TO SAMO zdanie "pl1" co w sondzie referencyjnej
    /// (`tools/probes/etap0e-whispercpp`, `etap0e-wyniki.md` §2), gdzie model
    /// `base` z pełnym kontekstem dał WER 0%.
    private static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/dyktowanie-pl.wav")
    }

    private static func loadFixtureChunks(frameSize: AVAudioFrameCount = 1600) throws -> (chunks: [AVAudioPCMBuffer], sampleRate: Double) {
        let file = try AVAudioFile(forReading: fixtureURL)
        guard let full = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw XCTSkip("nie udało się zaalokować bufora fixture")
        }
        try file.read(into: full)
        return (chunk(full, frameSize: frameSize), file.processingFormat.sampleRate)
    }

    /// Tnie jeden duży bufor na mniejsze kawałki o formacie natywnym pliku —
    /// symuluje kolejne dostawy z prawdziwego tapu mikrofonu (tam ~1024 klatek
    /// na raz, patrz `AudioCapture.start`).
    private static func chunk(_ buffer: AVAudioPCMBuffer, frameSize: AVAudioFrameCount) -> [AVAudioPCMBuffer] {
        guard let source = buffer.floatChannelData else { return [] }
        var result: [AVAudioPCMBuffer] = []
        var offset: AVAudioFrameCount = 0
        let channels = Int(buffer.format.channelCount)
        while offset < buffer.frameLength {
            let length = min(frameSize, buffer.frameLength - offset)
            guard let piece = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: length) else { break }
            piece.frameLength = length
            if let dest = piece.floatChannelData {
                for ch in 0..<channels {
                    memcpy(dest[ch], source[ch] + Int(offset), Int(length) * MemoryLayout<Float>.size)
                }
            }
            result.append(piece)
            offset += length
        }
        return result
    }

    /// Kryterium #3: `WhisperSpeechEngine` sam w sobie, bez `SessionController`.
    /// Ustawienia WYŁĄCZNIE dla testów.
    ///
    /// Bez tego silnik czytałby `UserDefaults.standard`, czyli realne ustawienia
    /// użytkownika na tej maszynie — i test jechałby na modelu, który akurat ktoś
    /// wybrał w Ustawieniach. Widziane na żywo: po przełączeniu aplikacji na
    /// `large-v3-turbo` ten test zaczął ładować 574 MB i przestał mieścić się w
    /// limicie czasu. Test ma sprawdzać kod, nie cudzą konfigurację.
    static func testDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "voiceflow.tests.whisper")!
        defaults.removePersistentDomain(forName: "voiceflow.tests.whisper")
        defaults.set(WhisperModelChoice.base.rawValue, forKey: SettingsKeys.whisperModel)
        return defaults
    }

    /// Porównanie odporne na drobiazgi, które nie są przedmiotem testu
    /// (wielkość liter na starcie, wielokrotne spacje, białe znaki na brzegach).
    private static func normalized(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    func testQuietestCutLandsInsideSilentGap() {
        // 3 s szumu, 1 s ciszy, 3 s szumu — cięcie musi wypaść w ciszy, nie w mowie.
        var samples = [Float](repeating: 0.3, count: 3 * 16_000)
        samples.append(contentsOf: [Float](repeating: 0.001, count: 16_000))
        samples.append(contentsOf: [Float](repeating: 0.3, count: 3 * 16_000))
        let cut = WhisperSpeechEngine.quietestCut(in: samples, from: 0, to: samples.count)
        XCTAssertTrue((3 * 16_000...4 * 16_000).contains(cut), "cięcie \(cut) poza cichą sekundą")
    }

    func testQuietestCutOnTooShortRangeReturnsEnd() {
        let samples = [Float](repeating: 0.1, count: 1_000)
        XCTAssertEqual(WhisperSpeechEngine.quietestCut(in: samples, from: 0, to: samples.count), samples.count)
    }

    func testVocabularyPromptIsCappedWithoutTruncatingTerms() {
        let vocabulary = (0..<200).map { "TerminSpecjalistyczny\($0)" }
        let prompt = WhisperSpeechEngine.buildInitialPrompt(vocabulary: vocabulary, stitchContext: "")
        XCTAssertLessThanOrEqual(
            prompt.count, WhisperSpeechEngine.maxVocabularyPromptChars + 20,
            "prompt ponad limit — słownik wypchnie audio z kontekstu dekodera"
        )
        // Żaden termin nie może być ucięty w pół słowa: każdy obecny w prompcie
        // musi występować w całości, z separatorem albo kropką za sobą.
        XCTAssertFalse(prompt.contains("TerminSpecjalistyczny199"), "limit nie zadziałał")
        XCTAssertTrue(prompt.hasSuffix("."), "prompt słownika musi kończyć się kropką")
    }

    func testTranscribesWavFixtureInRealTime() async throws {
        let engine = WhisperSpeechEngine(language: "pl", defaults: Self.testDefaults())
        try await engine.prewarm()

        let collector = UpdateCollector()
        Task {
            for await update in engine.updates {
                await collector.record(update)
            }
        }

        let (chunks, sampleRate) = try Self.loadFixtureChunks()
        XCTAssertFalse(chunks.isEmpty, "fixture WAV nie powinien być pusty")

        engine.beginUtterance()
        for piece in chunks {
            engine.feed(piece)
            let seconds = Double(piece.frameLength) / sampleRate
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        // Tekst końcowy bierzemy z TEGO, co zwraca `endUtterance` — czyli z pełnego
        // przebiegu po całym nagraniu. Wcześniej test czytał ostatni partial ze
        // strumienia i musiał sobie dosypać `sleep` 700 ms, żeby ten partial zdążył
        // dolecieć; to maskowało realny wyścig w `SessionController`.
        let engineFinal = await engine.endUtterance()

        let firstPartial = await collector.firstPartial
        let streamedText = await collector.latestText
        let finalText = engineFinal ?? streamedText
        DebugLog.write("Test", "WhisperSpeechEngine pierwszy partial: \"\(firstPartial ?? "")\"")
        DebugLog.write("Test", "WhisperSpeechEngine finalny tekst: \"\(finalText)\"")

        XCTAssertNotNil(firstPartial, "powinien pojawić się co najmniej jeden partial")
        XCTAssertNotNil(engineFinal, "przebieg końcowy MUSI zwrócić tekst — to on trafia do użytkownika")
        // Wzorzec zweryfikowany niezależnie: `whisper-cli -m ggml-base.bin -l pl -bs 5`
        // na tym samym pliku zwraca dokładnie to zdanie. Słabsza asercja
        // (`contains("dzień dobry")`) przepuszczała wynik "Dzień dobry. W chciałbym…",
        // czyli dokładnie ten defekt, dla którego powstał przebieg końcowy.
        XCTAssertEqual(
            Self.normalized(finalText),
            "dzień dobry, chciałbym dzisiaj porozmawiać o planach na przyszły tydzień.",
            "pełny przebieg rozjechał się z referencją whisper-cli: \(finalText)"
        )
        XCTAssertFalse(finalText.isEmpty, "finalny tekst nie powinien być pusty")
        // Sanity na słowach kluczowych, nie ścisła równość znak-w-znak — ASR
        // nie jest deterministycznie idealny nawet dla tego samego audio.
        let lower = finalText.lowercased()
        XCTAssertTrue(lower.contains("dzień dobry") || lower.contains("dzien dobry"), "brak \"dzień dobry\" w: \(finalText)")
        XCTAssertTrue(lower.contains("tydzień") || lower.contains("tydzien"), "brak \"tydzień\" w: \(finalText)")
    }

    /// Model zwolniony po bezczynności musi wrócić SAM przy następnym skrócie
    /// i nie zgubić ani słowa: audio buforuje się w trakcie ładowania, a
    /// `endUtterance` czeka na kontekst zamiast oddać `nil`.
    func testReloadsModelAfterIdleUnloadWithoutLosingWords() async throws {
        let engine = WhisperSpeechEngine(language: "pl", defaults: Self.testDefaults())
        try await engine.prewarm()
        XCTAssertTrue(engine.isModelLoaded)

        engine.unloadModelNow()
        XCTAssertFalse(engine.isModelLoaded, "po zwolnieniu kontekst ma zniknąć z pamięci")

        let (chunks, _) = try Self.loadFixtureChunks()
        engine.beginUtterance()
        for piece in chunks { engine.feed(piece) }
        let finalText = await engine.endUtterance()

        XCTAssertTrue(engine.isModelLoaded, "skrót ma załadować model z powrotem")
        XCTAssertEqual(
            Self.normalized(finalText ?? ""),
            "dzień dobry, chciałbym dzisiaj porozmawiać o planach na przyszły tydzień.",
            "po przeładowaniu modelu wynik ma być ten sam co bez zwalniania: \(finalText ?? "nil")"
        )
    }

    /// Kryterium #4: pełny cykl przez `SessionController` (jak realne
    /// dyktowanie), z `AudioCapture` karmionym plikiem zamiast mikrofonu
    /// (`AudioCapture.startOverride`/`stopOverride`, patrz jego doc-comment).
    @MainActor
    func testSessionControllerAppliesFinalTextFromWav() async throws {
        try await checkPastedFixture(engine: WhisperSpeechEngine(language: "pl", defaults: Self.testDefaults()))
    }

    @MainActor
    func testLocalFlowShowsPreviewThenPastesTheWholeFixtureOnce() async throws {
        try await checkPastedFixture(engine: CloudSpeechEngine(defaults: Self.testDefaults(), localOnly: true))
    }

    @MainActor
    private func checkPastedFixture(engine: SpeechEngine) async throws {
        let audioCapture = AudioCapture()
        audioCapture.startOverride = {}
        audioCapture.stopOverride = {}

        let injector = RecordingInjector()
        let tmpNotesURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceflow-test-notes-\(UUID().uuidString).json")

        let controller = SessionController(
            audioCapture: audioCapture,
            engine: engine,
            injector: injector,
            notesStore: NotesStore(fileURL: tmpNotesURL),
            audioDucker: NoOpDucking(),
            discordMuteToggle: NoOpDiscordMute()
        )
        var previewCount = 0
        controller.onUtteranceTextChange = { if !$0.isEmpty { previewCount += 1 } }
        await controller.prewarm() // pobiera/ładuje model + odpala konsumpcję updates

        let (chunks, sampleRate) = try Self.loadFixtureChunks()
        let time = AVAudioTime(sampleTime: 0, atRate: sampleRate)

        controller.beginUtterance()
        for piece in chunks {
            audioCapture.onBuffer?(piece, time)
            audioCapture.onLevel?(0.05, 0)
            let seconds = Double(piece.frameLength) / sampleRate
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        // Patrz komentarz w `WhisperSpeechEngine.endUtterance` — batchowe
        // dekodowanie co `stepMs` znaczy, że `differ.displayedText` (który
        // `endUtterance()` czyta SYNCHRONICZNIE, bez await) może być odrobinę
        // w tyle za ostatnimi słowami. Krótka łaska = to samo, co dzieje się
        // naturalnie, gdy użytkownik puszcza skrót chwilę po skończeniu mówić.
        controller.endUtterance()

        // Finalizacja jest ASYNCHRONICZNA i taka ma być: `SessionController` czeka
        // teraz, aż silnik przepuści całe nagranie pełnym przebiegiem. Zamiast
        // zgadywać sztywnym `sleep` (poprzednia wersja czekała 200 ms, czyli mniej
        // niż trwa samo dekodowanie) odpytujemy do skutku z limitem czasu.
        let deadline = Date().addingTimeInterval(20)
        while injector.clipboardTexts.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        if engine is CloudSpeechEngine {
            XCTAssertGreaterThan(previewCount, 0)
            XCTAssertTrue(injector.applyPlans.isEmpty)
            XCTAssertEqual(injector.clipboardTexts.count, 1)
        }
        XCTAssertFalse(injector.clipboardTexts.isEmpty, "applyFinal powinien wstawić tekst przez schowek (oba tryby wstawiania go wołają)")
        let finalText = injector.clipboardTexts.last ?? ""
        DebugLog.write("Test", "SessionController applyFinal: \"\(finalText)\"")

        XCTAssertFalse(finalText.isEmpty)
        // Mocna asercja: to, co realnie ląduje w schowku użytkownika, musi być
        // pełnym zdaniem z przebiegu końcowego — nie sklejką commitów strumienia.
        // Słabsze `contains("dzień dobry")` przepuszczało "Dzień dobry. W chciałbym…".
        XCTAssertEqual(
            Self.normalized(finalText),
            "dzień dobry, chciałbym dzisiaj porozmawiać o planach na przyszły tydzień.",
            "tekst wstrzyknięty rozjechał się z referencją whisper-cli: \(finalText)"
        )

        try? FileManager.default.removeItem(at: tmpNotesURL)
    }
}
