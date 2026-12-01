import AppKit
import XCTest
@testable import VoiceFlow

@MainActor
final class ClipboardPasteTests: XCTestCase {
    func testRapidPastesRestoreEveryItemAndFormat() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = NSPasteboardItem()
        first.setString("original", forType: .string)
        let richText = Data("{\\rtf1 original}".utf8)
        first.setData(richText, forType: .rtf)
        let second = NSPasteboardItem()
        second.setString("file:///tmp/voiceflow-example", forType: .fileURL)
        XCTAssertTrue(board.writeObjects([first, second]))
        let paste = ClipboardPaste(pasteboard: board)

        try paste.insert("first dictation") { XCTAssertEqual(board.string(forType: .string), "first dictation") }
        try paste.insert("second dictation") { XCTAssertEqual(board.string(forType: .string), "second dictation") }
        try await Task.sleep(for: .milliseconds(500))

        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.string(forType: .string), "original")
        XCTAssertEqual(items.first?.data(forType: .rtf), richText)
        XCTAssertEqual(items.last?.string(forType: .fileURL), "file:///tmp/voiceflow-example")
    }

    func testNewCopyWinsOverScheduledRestore() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("before dictation", forType: .string))
        let paste = ClipboardPaste(pasteboard: board)

        try paste.insert("dictated") {}
        board.clearContents()
        XCTAssertTrue(board.setString("copied afterwards", forType: .string))
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(board.string(forType: .string), "copied afterwards")
    }

    func testPasteEventFailureRestoresClipboardImmediately() throws {
        enum Failure: Error { case event }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString("original", forType: .string))
        let paste = ClipboardPaste(pasteboard: board)

        XCTAssertThrowsError(try paste.insert("dictated") { throw Failure.event })

        XCTAssertEqual(board.string(forType: .string), "original")
    }
}
