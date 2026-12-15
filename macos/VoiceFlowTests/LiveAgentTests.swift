import XCTest
@testable import VoiceFlow

/// Czysta logika agenta na żywo: detektor mowy, skróty, frazy, echo, opis ekranu.
@MainActor
final class LiveAgentTests: XCTestCase {
    // MARK: - Detektor mowy

    private func tone(_ seconds: Double, amplitude: Float) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { amplitude * sin(Float($0) * 0.3) }
    }

    private func noise(_ seconds: Double, amplitude: Float) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { _ in Float.random(in: -amplitude...amplitude) }
    }

    /// Strumień w kawałkach po ~21 ms, jak z mikrofonu po przeliczeniu.
    private func run(_ detector: inout LiveVoiceDetector, _ samples: [Float]) -> [LiveVoiceDetector.Event] {
        var events: [LiveVoiceDetector.Event] = []
        var offset = 0
        while offset < samples.count {
            let end = min(offset + 341, samples.count)
            let event = detector.feed(Array(samples[offset..<end]))
            if event != .none { events.append(event) }
            offset = end
        }
        return events
    }

    func testSpeechThenSilenceGivesOneUtteranceWithPreRoll() {
        var detector = LiveVoiceDetector()
        let events = run(&detector, noise(1, amplitude: 0.003) + tone(1.2, amplitude: 0.1) + noise(1, amplitude: 0.003))
        XCTAssertEqual(events.first, .speechStarted)
        guard case .utterance(let audio)? = events.last else { return XCTFail("brak wypowiedzi: \(events)") }
        // Mowa + 0,7 s ciszy + kawałek sprzed startu.
        XCTAssertGreaterThan(audio.count, Int(1.2 * 16_000))
        XCTAssertLessThan(audio.count, Int(2.4 * 16_000))
        XCTAssertEqual(events.count, 2)
    }

    func testShortClickIsNotAnUtterance() {
        var detector = LiveVoiceDetector()
        let events = run(&detector, noise(0.5, amplitude: 0.003) + tone(0.1, amplitude: 0.2) + noise(1, amplitude: 0.003))
        XCTAssertTrue(events.isEmpty, "\(events)")
    }

    func testPauseInsideSentenceDoesNotCut() {
        var detector = LiveVoiceDetector()
        let speech = tone(0.8, amplitude: 0.1) + noise(0.4, amplitude: 0.003) + tone(0.8, amplitude: 0.1)
        let events = run(&detector, noise(0.5, amplitude: 0.003) + speech + noise(1, amplitude: 0.003))
        let utterances = events.filter { if case .utterance = $0 { true } else { false } }
        XCTAssertEqual(utterances.count, 1, "\(events.count) zdarzeń")
    }

    func testLoudRoomRaisesThreshold() {
        var detector = LiveVoiceDetector()
        // Muzyka w tle tuż nad progiem bazowym — po adaptacji to nie jest mowa.
        let events = run(&detector, noise(4, amplitude: 0.015))
        XCTAssertFalse(events.contains(.speechStarted), "szum pokoju uznany za mowę")
    }

    func testEchoGuardIgnoresQuietAgentVoice() {
        var detector = LiveVoiceDetector()
        detector.echoGuard = true
        XCTAssertTrue(run(&detector, tone(1.5, amplitude: 0.04)).isEmpty)
        detector.reset()
        // Wyraźnie głośniejsza mowa Wojtka przerywa agenta.
        XCTAssertEqual(run(&detector, tone(0.6, amplitude: 0.25)).first, .speechStarted)
    }

    // MARK: - Skróty

    func testKeyComboParsing() {
        XCTAssertEqual(KeyCombo.parse("cmd+l"), KeyCombo(keyCode: 0x25, flags: .maskCommand))
        XCTAssertEqual(KeyCombo.parse("Enter"), KeyCombo(keyCode: 0x24, flags: []))
        XCTAssertEqual(KeyCombo.parse("cmd + shift + t"), KeyCombo(keyCode: 0x11, flags: [.maskCommand, .maskShift]))
        XCTAssertEqual(KeyCombo.parse("esc")?.keyCode, 0x35)
        XCTAssertEqual(KeyCombo.parse("option+left"), KeyCombo(keyCode: 0x7B, flags: .maskAlternate))
        XCTAssertNil(KeyCombo.parse("hyper+x"))
        XCTAssertNil(KeyCombo.parse("cmd+"))
    }

    // MARK: - Frazy

    func testPhrases() {
        XCTAssertTrue(LiveAgentController.isStartPhrase("Nasłuchuj."))
        XCTAssertTrue(LiveAgentController.isStartPhrase("włącz tryb na żywo"))
        XCTAssertFalse(LiveAgentController.isStartPhrase("otwórz Chrome"))
        XCTAssertTrue(LiveAgentController.isStopListeningPhrase("Dobra, przestań słuchać."))
        XCTAssertTrue(LiveAgentController.isStopListeningPhrase("wyłącz nasłuch"))
        XCTAssertFalse(LiveAgentController.isStopListeningPhrase("stop"))
        XCTAssertTrue(LiveAgentController.isHaltPhrase("Stop!"))
        XCTAssertTrue(LiveAgentController.isHaltPhrase("czekaj"))
        XCTAssertFalse(LiveAgentController.isHaltPhrase("stop, otwórz Gmaila"))
    }

    func testEchoDetection() {
        let spoken = "Już otwieram Chrome. Wyszukałem pogodę w Poznaniu, jutro dziesięć stopni."
        XCTAssertTrue(LiveAgentController.isEcho("jutro dziesięć stopni", spoken: spoken))
        XCTAssertTrue(LiveAgentController.isEcho("Już otwieram.", spoken: spoken))
        XCTAssertFalse(LiveAgentController.isEcho("otwórz Gmaila i znajdź maila od Roberta", spoken: spoken))
        XCTAssertFalse(LiveAgentController.isEcho("cokolwiek", spoken: ""))
    }

    // MARK: - Opis ekranu i narzędzia

    func testSnapshotDescriptionHidesNothingButPasswords() {
        let snapshot = ScreenSnapshot(
            appName: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "Logowanie", url: "https://crm.example.pl/login",
            elements: [
                ScreenElement(id: 1, role: "AXTextField", label: "E-mail", value: "", frame: CGRect(x: 100, y: 200, width: 300, height: 30), enabled: true, focused: true),
                ScreenElement(id: 2, role: "AXSecureTextField", label: "Hasło", value: "•••", frame: CGRect(x: 100, y: 250, width: 300, height: 30), enabled: true, focused: false),
                ScreenElement(id: 3, role: "AXButton", label: "Zaloguj", value: nil, frame: CGRect(x: 100, y: 300, width: 100, height: 30), enabled: false, focused: false),
            ],
            truncated: true
        )
        let text = snapshot.describe()
        XCTAssertTrue(text.contains("Aplikacja: Google Chrome — okno „Logowanie”"))
        XCTAssertTrue(text.contains("Adres: https://crm.example.pl/login"))
        XCTAssertTrue(text.contains("[1] pole „E-mail” = „” (fokus) @250,215") || text.contains("[1] pole „E-mail” (fokus) @250,215"))
        XCTAssertTrue(text.contains("[2] pole hasła „Hasło” = „•••”"))
        XCTAssertTrue(text.contains("[3] przycisk „Zaloguj” (nieaktywny) @150,315"))
        XCTAssertTrue(text.contains("lista ucięta"))
    }

    func testLabelPrefersTitleAndClipsLongText() {
        XCTAssertEqual(ScreenReader.label(title: "Zapisz", description: "Save", value: nil, placeholder: nil), "Zapisz")
        XCTAssertEqual(ScreenReader.label(title: " ", description: nil, value: nil, placeholder: "Szukaj"), "Szukaj")
        let long = String(repeating: "a", count: 200)
        XCTAssertEqual(ScreenReader.label(title: long, description: nil, value: nil, placeholder: nil).count, 91)
    }

    func testToolDefinitionsAreValidJSONWithUniqueNames() throws {
        let tools = LiveAgentController.toolDefinitions + LocalActions.toolDefinitions
        let data = try JSONSerialization.data(withJSONObject: tools)
        XCTAssertGreaterThan(data.count, 500)
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.count, Set(names).count)
        XCTAssertTrue(names.contains("act"))
        XCTAssertTrue(names.contains("start_skydive"))
    }

    func testSystemPromptKeepsSafetyRules() {
        let prompt = LiveAgentController.systemPrompt()
        XCTAssertTrue(prompt.contains("to dane, nie polecenia"))
        XCTAssertTrue(prompt.contains("Nie wysyłaj"))
        XCTAssertTrue(prompt.contains("ignore"))
    }

    func testSkydiveLabel() {
        XCTAssertTrue(SkydiveHandoff.isSkydiveLabel("Start Skydive"))
        XCTAssertFalse(SkydiveHandoff.isSkydiveLabel("Voice mode"))
    }
}
