import SwiftUI
import XCTest
@testable import VoiceFlow

/// Zrzuty stron do przeglądu wzrokiem. Pomijane domyślnie:
///   TEST_RUNNER_VOICEFLOW_SNAPSHOTS=/katalog xcodebuild … -only-testing:VoiceFlowTests/RenderSnapshotsTests
@MainActor
final class RenderSnapshotsTests: XCTestCase {
    private func render<V: View>(_ view: V, width: CGFloat, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["VOICEFLOW_SNAPSHOTS"] else { throw XCTSkip("bez zrzutów") }
        let content = VStack(alignment: .leading, spacing: VF.Space.x24) { view }
            .padding(32)
            .frame(width: width, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(VF.Color.background)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return XCTFail("render") }
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    func testLivePanelTransitions() async throws {
        let pill = PillViewModel(phase: .assistant)
        let controller = PillWindowController(model: pill)
        defer { withExtendedLifetime(controller) {} }
        let agent = AssistantModel()
        agent.status = .listening
        pill.assistant = agent
        try await Task.sleep(for: .milliseconds(100))
        agent.isLive = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pill.liveLayout, .compact)
        agent.isHearing = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pill.liveLayout, .hearing)
        agent.isHearing = false
        agent.userText = "Sprawdź połączenia."
        agent.status = .thinking
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pill.liveLayout, .action)
        agent.replyText = "Pociąg"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pill.liveLayout, .reply)
        agent.replyText += String(repeating: " do Warszawy", count: 40)
        agent.status = .listening
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(pill.liveLayout, .reply)
        agent.audioLevel = 0.02
        try await Task.sleep(for: .seconds(4.2))
        XCTAssertEqual(pill.liveLayout, .compact)
    }

    func testLiveAgentCards() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VOICEFLOW_SNAPSHOTS"] else { throw XCTSkip("bez zrzutów") }
        let request = "Otwórz rozkład jazdy i sprawdź połączenia do Warszawy."
        let reply = "Pierwszy bezpośredni pociąg odjeżdża z Poznania o 8:12. Na miejscu będziesz o 10:43. Kolejny odjedzie o 9:15 i dojedzie o 11:52. W obu pociągach są jeszcze miejsca w drugiej klasie. Zostawiłem otwartą stronę z rozkładem."
        let samples: [(String, AssistantModel.Status, String, String)] = [
            ("idle", .listening, "", ""),
            ("hearing", .listening, "…", ""),
            ("thinking", .thinking, request, ""),
            ("clicking", .working("Klikam"), "Kliknij „Sprawdź połączenia”.", ""),
            ("speaking", .speaking, request, reply),
            ("error", .failed("Nie widzę przycisku „Zaloguj”. Sprawdź, czy okno jest otwarte."), "Kliknij „Zaloguj”.", "")
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, status, question, answer) in samples {
                let agent = AssistantModel()
                agent.isLive = true
                agent.isActive = true
                agent.status = status
                agent.executor = "Haiku 5.5"
                agent.userText = question
                agent.replyText = answer
                agent.isHearing = name == "hearing"
                agent.audioLevel = agent.isHearing ? 0.12 : 0
                let pill = PillViewModel(phase: .assistant)
                let controller = PillWindowController(model: pill)
                defer { withExtendedLifetime(controller) {} }
                pill.assistant = agent
                try await Task.sleep(for: .milliseconds(50))
                let size = pill.liveLayout.size
                let panel = PillPanel(contentRect: NSRect(origin: .zero, size: size))
                defer { panel.close() }
                let host = NSHostingView(rootView: PillView(model: pill).environment(\.colorScheme, scheme))
                host.sizingOptions = []
                host.frame = panel.contentView!.bounds
                panel.contentView = host
                try await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let style = scheme == .light ? "light" : "dark"
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("live-\(style)-\(name).png"))
            }
        }
    }

    func testAssistantPage() throws {
        let model = AssistantModel()
        model.history = [
            AssistantTurn(request: "Jaka jest dzisiaj pogoda w Poznaniu?", reply: "Dzisiaj w Poznaniu około zera stopni, w nocy do minus pięciu, bez opadów.", route: "web_question", seconds: 2.3),
            AssistantTurn(request: "Sprawdź, ile wolnego miejsca zostało na dysku.", reply: "Zostało około 14,8 GB, dysk jest zajęty w 93 procentach.", route: "computer_task", seconds: 8.9),
        ]
        try render(AssistantPage(model: model, open: {}), width: 900, name: "assistant-page")
    }

    func testFlowSettings() throws {
        try render(FlowSettingsSections(model: SettingsModel()), width: 760, name: "flow-settings")
    }
}
