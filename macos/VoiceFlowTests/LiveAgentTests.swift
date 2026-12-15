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

/// Rdzeń mózgu na subskrypcji: parser strumienia Claude Code, HTTP serwera
/// narzędzi i czyszczenie tekstu z Whispera.
@MainActor
final class LiveBrainParsingTests: XCTestCase {
    func testStreamParsing() {
        let text: [String: Any] = ["type": "stream_event", "event": ["type": "content_block_delta", "index": 0,
                                                                      "delta": ["type": "text_delta", "text": "Już otwieram."]]]
        XCTAssertEqual(ClaudeCodeSession.parse(text), .text("Już otwieram."))
        let tool: [String: Any] = ["type": "stream_event", "event": ["type": "content_block_start", "index": 1,
                                                                      "content_block": ["type": "tool_use", "name": "mcp__voiceflow__act", "id": "x"]]]
        XCTAssertEqual(ClaudeCodeSession.parse(tool), .toolStarted("act"))
        XCTAssertEqual(ClaudeCodeSession.parse(["type": "result", "subtype": "success", "is_error": false, "result": "ok"]),
                       .turnFinished(interrupted: false, error: nil))
        XCTAssertEqual(ClaudeCodeSession.parse(["type": "result", "subtype": "error_during_execution", "is_error": true]),
                       .turnFinished(interrupted: true, error: "error_during_execution"))
        XCTAssertNil(ClaudeCodeSession.parse(["type": "system", "subtype": "init"]))
    }

    func testArgumentsUseSubscriptionAndOnlyOurTools() {
        let arguments = ClaudeCodeSession.arguments(for: .init(model: "claude-haiku-5-5", systemPrompt: "x", mcpURL: "http://127.0.0.1:1/mcp",
                                                              mcpToken: "t", workingDirectory: URL(fileURLWithPath: "/tmp")))
        XCTAssertTrue(arguments.contains("--strict-mcp-config"))
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--tools")! + 1], "WebSearch")
        XCTAssertTrue(arguments.contains("mcp__voiceflow__*"))
        XCTAssertFalse(arguments.contains("--dangerously-skip-permissions"))
        let config = arguments[arguments.firstIndex(of: "--mcp-config")! + 1]
        XCTAssertTrue(config.contains("Bearer t"))
    }

    func testHTTPRequestParsingKeepsPipelinedRest() {
        var buffer = Data("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\nAuthorization: Bearer abc\r\n\r\n{}GET /x HTTP/1.1\r\n".utf8)
        let request = HTTPRequest.parse(&buffer)
        XCTAssertEqual(request?.method, "POST")
        XCTAssertEqual(request?.header("Authorization"), "Bearer abc")
        XCTAssertEqual(request?.body, Data("{}".utf8))
        XCTAssertEqual(String(decoding: buffer, as: UTF8.self), "GET /x HTTP/1.1\r\n")
        var partial = Data("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}".utf8)
        XCTAssertNil(HTTPRequest.parse(&partial))
    }

    func testWhisperCleanup() {
        XCTAssertEqual(LiveLocalTranscriber.clean(" [muzyka] Otwórz Chrome (śmiech) "), "Otwórz Chrome")
        XCTAssertEqual(LiveLocalTranscriber.clean("[BLANK_AUDIO]"), "")
    }

    func testMCPToolsHaveSchemas() {
        let tools = LiveAgentController.mcpTools
        XCTAssertGreaterThanOrEqual(tools.count, 12)
        XCTAssertTrue(tools.allSatisfy { $0.inputSchema["type"] as? String == "object" })
    }
}

/// Prawdziwy Claude Code na subskrypcji + serwer narzędzi. Pomijany domyślnie:
///   TEST_RUNNER_VOICEFLOW_LIVE=1 xcodebuild … test -only-testing:VoiceFlowTests/LiveClaudeCodeTests
@MainActor
final class LiveClaudeCodeTests: XCTestCase {
    func testToolCallRoundTripAndInterrupt() async throws {
        guard ProcessInfo.processInfo.environment["VOICEFLOW_LIVE"] == "1" else { throw XCTSkip("pomiar na żywo wyłączony") }
        var calls: [String] = []
        let server = LocalMCPServer(
            tools: { [LocalMCPServer.Tool(name: "secret_word", description: "Zwraca tajne słowo dnia.",
                                          inputSchema: ["type": "object", "properties": [String: Any]()])] },
            handler: { name, _ in calls.append(name); return .text("PELIKAN") }
        )
        try server.start()
        defer { server.stop() }
        let session = ClaudeCodeSession()
        var events: [ClaudeCodeSession.Event] = []
        var text = ""
        var finished = 0
        var firstText: TimeInterval?
        let started = Date()
        session.onEvent = { event in
            events.append(event)
            if case .text(let piece) = event { text += piece; if firstText == nil { firstText = Date().timeIntervalSince(started) } }
            if case .turnFinished(false, _) = event { finished += 1 }
        }
        try session.start(.init(model: "claude-haiku-5-5", systemPrompt: "Odpowiadaj po polsku, krótko.", mcpURL: server.url,
                                mcpToken: server.token, workingDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("vf-live-test")))
        defer { session.stop() }
        session.send("Użyj narzędzia secret_word i podaj samo słowo.")
        let deadline = Date().addingTimeInterval(40)
        while finished < 1, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        print("LIVE: pierwszy tekst po \(firstText ?? -1) s, całość \(Date().timeIntervalSince(started)) s, tekst: \(text)")
        XCTAssertEqual(calls, ["secret_word"])
        XCTAssertTrue(text.uppercased().contains("PELIKAN"), text)
        XCTAssertTrue(events.contains(.toolStarted("secret_word")))

        // Przerwanie w trakcie długiej odpowiedzi, potem kolejna wiadomość.
        text = ""
        session.send("Wypisz liczby od 1 do 300 słownie, po przecinku.")
        try await Task.sleep(nanoseconds: 2_500_000_000)
        session.send("Stop. Napisz tylko słowo: PRZERWANE.")
        let second = Date().addingTimeInterval(40)
        while finished < 2, Date() < second { try await Task.sleep(nanoseconds: 100_000_000) }
        print("LIVE: po przerwaniu: \(text.suffix(80))")
        XCTAssertTrue(text.uppercased().contains("PRZERWANE"), String(text.suffix(200)))
    }
}
