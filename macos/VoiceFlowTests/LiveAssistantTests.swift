import XCTest
@testable import VoiceFlow

/// Asystent na żywo (sieć, klucze, Codex). Pomijany domyślnie.
///   TEST_RUNNER_VOICEFLOW_LIVE=1 TEST_RUNNER_VOICEFLOW_ASSISTANT_SILENT=1 TEST_RUNNER_*_API_KEY=… \
///   xcodebuild … test -only-testing:VoiceFlowTests/LiveAssistantTests
@MainActor
final class LiveAssistantTests: XCTestCase {
    private func ask(_ command: String, timeout: TimeInterval) async throws -> (AssistantModel, TimeInterval) {
        guard ProcessInfo.processInfo.environment["VOICEFLOW_LIVE"] == "1", FlowSettings.isSilentTestRun else {
            throw XCTSkip("pomiar na żywo wyłączony")
        }
        let assistant = AssistantController()
        let started = Date()
        assistant.handle(command)
        var firstText: TimeInterval?
        while Date().timeIntervalSince(started) < timeout {
            try await Task.sleep(nanoseconds: 100_000_000)
            if firstText == nil, !assistant.model.replyText.isEmpty { firstText = Date().timeIntervalSince(started) }
            if case .failed = assistant.model.status { break }
            if assistant.model.status == .done, !assistant.model.replyText.isEmpty { break }
        }
        let total = Date().timeIntervalSince(started)
        print("ASSISTANT [\(command)] status=\(assistant.model.status) pierwszy tekst=\(String(format: "%.2f", firstText ?? -1)) s, całość=\(String(format: "%.2f", total)) s, wykonawca=\(assistant.model.executor ?? "-")")
        print("ASSISTANT REPLY: \(assistant.model.replyText)")
        return (assistant.model, total)
    }

    func testKnowledgeQuestion() async throws {
        let (model, _) = try await ask("Ile to jest 15 procent z 2400 złotych?", timeout: 30)
        XCTAssertTrue(model.replyText.contains("360"))
    }

    func testWebQuestion() async throws {
        let (model, _) = try await ask("Jaka jest dzisiaj pogoda w Poznaniu?", timeout: 60)
        XCTAssertFalse(model.replyText.isEmpty)
    }

    func testComputerTaskThroughCodex() async throws {
        let (model, _) = try await ask("Sprawdź, ile wolnego miejsca zostało na głównym dysku tego Maca.", timeout: 240)
        XCTAssertNotNil(model.executor)
        XCTAssertFalse(model.replyText.isEmpty)
    }
}
