import AppKit
import SwiftUI
import XCTest
@testable import VoiceFlow

@MainActor
final class PillDragTests: XCTestCase {
    func testTypingShowsFirstCharacterImmediatelyAndCatchesUp() {
        let plan = PillTyping(displayed: "Dziś ", target: "Dziś działamy")
        XCTAssertEqual(plan.visibleCount(after: 0), 6)
        XCTAssertEqual(plan.visibleCount(after: 0.055), 9)
        XCTAssertEqual(plan.visibleCount(after: 0.18), "Dziś działamy".count)
        let long = String(repeating: "Ważne słowo. ", count: 100)
        let burst = PillTyping(displayed: "", target: long)
        XCTAssertGreaterThanOrEqual(burst.visibleCount(after: 0), long.count - 18)
        XCTAssertEqual(burst.visibleCount(after: 0.18), long.count)
    }

    func testTypingRevisesAndShortensWithoutReplayingExistingWords() {
        let target = "Spotkanie w poniedziałek o godzinie ósmej"
        let correction = PillTyping(displayed: "Spotkanie w środę o godzinie ósmej", target: target)
        XCTAssertEqual(correction.visibleCount(after: 0), target.count)
        XCTAssertEqual(PillTyping(displayed: target, target: "Spotkanie").visibleCount(after: 0), 9)
        let interrupted = PillTyping(displayed: "Dzień do", target: "Dzień dobry wszystkim")
        XCTAssertEqual(interrupted.visibleCount(after: 0), 9)
        XCTAssertEqual(PillTyping(displayed: "Żółć", target: "").visibleCount(after: 0), 0)
    }

    func testTranscriptGrowsKeepsItsFrameDuringPasteAndResets() async throws {
        let suite = "VoiceFlow.PillTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PillViewModel(phase: .listening)
        let controller = PillWindowController(model: model, defaults: defaults)
        controller.show()
        defer { controller.hide() }
        let panel = try XCTUnwrap(NSApp.window(withWindowNumber: controller.windowNumber))
        let compact = panel.frame

        model.liveText = "Pierwsze słowa."
        model.phase = .transcribing
        try await Task.sleep(for: .milliseconds(350))
        let first = panel.frame
        XCTAssertGreaterThan(first.width, compact.width)
        XCTAssertFalse(model.transcriptOverflows)

        let paragraph = "We wtorek przejdziemy przez wszystkie uwagi od zespołu. "
        model.liveText += String(repeating: paragraph, count: 6) + "Koniec."
        try await Task.sleep(for: .milliseconds(350))
        let expanded = panel.frame
        XCTAssertGreaterThan(expanded.height, first.height + 40)
        XCTAssertEqual(expanded.minY, compact.minY, accuracy: 1)
        XCTAssertFalse(panel.isKeyWindow)
        let view = try XCTUnwrap(panel.contentView)
        for x in [CGFloat(35), view.bounds.midX] {
            let hit = view.hitTest(NSPoint(x: x, y: view.bounds.midY))
            XCTAssertTrue(hit is PillDragArea.DragView, "Expanded pill should be draggable at x=\(x), got \(String(describing: hit))")
        }
        model.phase = .finalizing
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(panel.frame, expanded)

        model.phase = .transcribing
        model.liveText = String(repeating: paragraph, count: 100) + "Ostatnie zdanie powinno być widoczne na dole."
        try await Task.sleep(for: .milliseconds(350))
        let visible = try XCTUnwrap(panel.screen?.visibleFrame)
        XCTAssertLessThanOrEqual(panel.frame.height, visible.height * 0.55 + 1)
        XCTAssertTrue(visible.contains(panel.frame))
        XCTAssertTrue(model.transcriptOverflows)
        XCTAssertGreaterThan(panel.frame.height, expanded.height)
        model.phase = .inserted
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThan(panel.frame.height, expanded.height)
        model.liveText = ""
        model.phase = .arming
        controller.show()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(panel.frame, compact)
        XCTAssertEqual(panel.alphaValue, 1)
        XCTAssertNil(defaults.object(forKey: SettingsKeys.pillPositionX))
    }

    func testCapsuleReceivesFirstClickWithoutTakingFocus() async throws {
        let frame = NSRect(x: 0, y: 0, width: 196, height: 44)
        let panel = PillPanel(contentRect: frame)
        let hosting = NSHostingView(rootView: PillView(model: PillViewModel(phase: .listening)))
        panel.contentView = hosting
        hosting.frame = frame
        hosting.layoutSubtreeIfNeeded()

        let target = try XCTUnwrap(hosting.hitTest(NSPoint(x: frame.midX, y: frame.midY)))
        XCTAssertTrue(target is PillDragArea.DragView, "The visible capsule should send the first click to the drag view")
        XCTAssertTrue(target.acceptsFirstMouse(for: nil))
        XCTAssertFalse(panel.canBecomeKey)
        let origin = panel.frame.origin
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        target.mouseDown(with: try mouse(.leftMouseDown, 50, 20))
        target.mouseDragged(with: try mouse(.leftMouseDragged, 170, 90))
        target.mouseUp(with: try mouse(.leftMouseUp, 50, 20))
        XCTAssertEqual(panel.frame.origin.x, origin.x + 120)
        XCTAssertEqual(panel.frame.origin.y, origin.y + 70)
    }
}
