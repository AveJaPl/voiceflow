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
