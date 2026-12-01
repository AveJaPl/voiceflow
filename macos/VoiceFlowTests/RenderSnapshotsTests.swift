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
