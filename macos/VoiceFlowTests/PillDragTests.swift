import AppKit
import SwiftUI
import XCTest
@testable import VoiceFlow

@MainActor
final class PillDragTests: XCTestCase {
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
    }
}
