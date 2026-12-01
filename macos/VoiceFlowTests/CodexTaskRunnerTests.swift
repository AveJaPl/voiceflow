import XCTest
@testable import VoiceFlow

final class CodexTaskRunnerTests: XCTestCase {
    func testThreadAndTurnEvents() {
        XCTAssertEqual(parse(#"{"type":"thread.started","thread_id":"019abc"}"#), .started(threadID: "019abc"))
        XCTAssertEqual(parse(#"{"type":"turn.started"}"#), .progress("Zaczynam zadanie"))
        XCTAssertEqual(parse(#"{"type":"turn.completed","usage":{"input_tokens":20,"output_tokens":5}}"#), .finished(finalAnswer: ""))
    }
    func testAgentMessagesOnlyAfterCompletion() {
        XCTAssertEqual(parse(#"{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"Gotowe"}}"#), .message("Gotowe"))
        XCTAssertNil(parse(#"{"type":"item.started","item":{"type":"agent_message","text":"część"}}"#))
    }
    func testCommandProgressAndLimit() {
        XCTAssertEqual(parse(#"{"type":"item.started","item":{"id":"item_2","type":"command_execution","command":"ls -la","aggregated_output":"","exit_code":null,"status":"in_progress"}}"#), .progress("Polecenie: ls -la"))
        let long = String(repeating: "a", count: 100)
        let line = "{\"type\":\"item.completed\",\"item\":{\"type\":\"command_execution\",\"command\":\"\(long)\"}}"
        guard case .progress(let text) = parse(line) else { return XCTFail("Missing progress") }
        XCTAssertEqual(text.count, 60)
    }
    func testToolProgress() {
        XCTAssertEqual(parse(#"{"type":"item.started","item":{"type":"mcp_tool_call","server":"chrome-headless","tool":"navigate"}}"#), .progress("Chrome: navigate"))
        XCTAssertEqual(parse(#"{"type":"item.started","item":{"type":"mcp_tool_call","server":"computer-use","tool":"click"}}"#), .progress("Komputer: click"))
        XCTAssertEqual(parse(#"{"type":"item.completed","item":{"type":"web_search","query":"pogoda"}}"#), .progress("Szukam w sieci"))
        XCTAssertEqual(parse(#"{"type":"item.completed","item":{"type":"file_change","changes":[]}}"#), .progress("Edytuję pliki"))
        XCTAssertEqual(parse(#"{"type":"item.completed","item":{"type":"reasoning","text":"Plan"}}"#), .progress("Analizuję zadanie"))
    }
    func testErrorsAndStartupWarning() {
        XCTAssertNil(parse(#"{"type":"item.completed","item":{"type":"error","message":"Under-development features enabled: chronicle."}}"#))
        XCTAssertNil(parse(#"{"type":"error","message":"Under-development features enabled: chronicle."}"#))
        XCTAssertEqual(parse(#"{"type":"item.completed","item":{"type":"error","message":"Brak dostępu"}}"#), .failed("Brak dostępu"))
        XCTAssertEqual(parse(#"{"type":"error","message":"Błąd połączenia"}"#), .failed("Błąd połączenia"))
        XCTAssertEqual(parse(#"{"type":"turn.failed","error":{"message":"Limit"}}"#), .failed("Limit"))
    }
    func testMalformedAndUnknownEvents() {
        for line in ["", "not json", "[]", "{}", #"{"type":"future.event"}"#, #"{"type":"item.completed","item":{}}"#] { XCTAssertNil(parse(line)) }
    }
    func testNewArguments() {
        let args = CodexTaskRunner.arguments(instruction: "Otwórz Finder", resumeThreadID: nil, model: "gpt-6.1-sol", effort: "low", workspace: "/tmp/work space")
        XCTAssertEqual(args, ["exec", "--json", "-m", "gpt-6.1-sol", "-c", "model_reasoning_effort=\"low\"", "--skip-git-repo-check", "--cd", "/tmp/work space", "--dangerously-bypass-approvals-and-sandbox", "--", "Otwórz Finder"])
    }
    func testResumeArgumentsOmitUnsupportedCD() {
        let args = CodexTaskRunner.arguments(instruction: "--help", resumeThreadID: "thread-123", model: "gpt-6.1-sol", effort: "low", workspace: "/tmp")
        XCTAssertEqual(Array(args.prefix(2)), ["exec", "resume"])
        XCTAssertFalse(args.contains("--cd"))
        XCTAssertEqual(Array(args.suffix(3)), ["--", "thread-123", "--help"])
        XCTAssertTrue(args.contains("--json"))
    }
    func testBinaryResolution() {
        XCTAssertEqual(CodexTaskRunner.resolveBinary(explicitPath: "/fake/codex", exists: { $0 == "/fake/codex" }), "/fake/codex")
        XCTAssertNil(CodexTaskRunner.resolveBinary(explicitPath: "/missing", exists: { _ in false }))
        XCTAssertEqual(CodexTaskRunner.resolveBinary(explicitPath: nil, exists: { $0 == "/usr/local/bin/codex" }), "/usr/local/bin/codex")
        XCTAssertEqual(CodexTaskRunner.resolveBinary(explicitPath: nil, exists: { _ in true }), "/opt/homebrew/bin/codex")
        XCTAssertNil(CodexTaskRunner.resolveBinary(explicitPath: nil, exists: { _ in false }))
    }
    private func parse(_ line: String) -> CodexTaskUpdate.Kind? { CodexTaskRunner.parseLine(line)?.kind }
}
