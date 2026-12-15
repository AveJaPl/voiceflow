import Carbon.HIToolbox
import XCTest
@testable import VoiceFlow

/// Zatrzask dyktowania — cała maszyna stanów na sterowanym czasie, bez
/// prawdziwej klawiatury i bez czekania.
final class DictationLatchTests: XCTestCase {

    func testSystemF5PreservesKeyTimingAndIgnoresUnrelatedShortcuts() throws {
        // Decode in-memory events only. Never post keys or claim the user's shortcut.
        func edge(_ kind: Int, at time: TimeInterval, id: UInt32 = 1) throws -> (down: Bool, time: TimeInterval)? {
            var event: EventRef?
            XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), time, 0, &event), noErr)
            let local = try XCTUnwrap(event)
            defer { ReleaseEvent(local) }
            var hotkey = EventHotKeyID(signature: 0x56464635, id: id)
            XCTAssertEqual(SetEventParameter(local, EventParamName(kEventParamDirectObject),
                                             EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &hotkey), noErr)
            return SystemF5.decode(local)
        }
        let latch = DictationLatch()
        func process(_ kind: Int, _ time: TimeInterval) throws -> DictationLatch.Action {
            let key = try XCTUnwrap(edge(kind, at: time))
            return key.down ? latch.pressed(at: key.time) : latch.released(at: key.time, latchOnSingleTap: true)
        }
        XCTAssertNil(try edge(kEventHotKeyPressed, at: 1, id: 2))
        XCTAssertEqual(try process(kEventHotKeyPressed, 2), .begin)
        XCTAssertEqual(try process(kEventHotKeyReleased, 2.08), .none)
        XCTAssertEqual(try process(kEventHotKeyPressed, 3), .none)
        XCTAssertEqual(try process(kEventHotKeyReleased, 3.08), .end)
        XCTAssertEqual(try process(kEventHotKeyPressed, 4), .begin)
        XCTAssertEqual(try process(kEventHotKeyReleased, 6), .end)
    }

    func testF5TapStartsAndSecondTapFinishes() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 0.1, latchOnSingleTap: true), .none)
        XCTAssertTrue(latch.isLatched)
        XCTAssertEqual(latch.pressed(at: 4), .none)
        XCTAssertEqual(latch.released(at: 4.1, latchOnSingleTap: true), .end)
        XCTAssertFalse(latch.isLatched)
        XCTAssertEqual(latch.pressed(at: 5), .begin)
    }

    func testF5DoubleTapKeepsTheOriginalRecordingUntilThirdTap() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 0.08, latchOnSingleTap: true), .none)
        XCTAssertEqual(latch.pressed(at: 0.21), .none)
        XCTAssertEqual(latch.released(at: 0.28, latchOnSingleTap: true), .none)
        XCTAssertTrue(latch.isLatched)
        XCTAssertEqual(latch.pressed(at: 605), .none)
        XCTAssertEqual(latch.released(at: 605.1, latchOnSingleTap: true), .end)
    }

    func testF5HoldStillFinishesOnRelease() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 1.2, latchOnSingleTap: true), .end)
        XCTAssertFalse(latch.isLatched)
    }

    func testZwykleTrzymanieDzialaJakZawsze() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 1.2), .end)
        XCTAssertFalse(latch.isLatched)
    }

    func testPodwojneStuknieciePozostawiaSesjeOtwartaAKolejneKonczy() {
        let latch = DictationLatch()
        // Tap 1: krótka sesja begin+end — dokładnie jak dotąd przy szybkim tapie.
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 0.1), .end)
        // Tap 2 w oknie podwójnego stuknięcia: begin, a puszczenie NIE kończy.
        XCTAssertEqual(latch.pressed(at: 0.3), .begin)
        XCTAssertEqual(latch.released(at: 0.4), .none)
        XCTAssertTrue(latch.isLatched)
        // Tap 3 (dowolnie później): wciśnięcie kończy, puszczenie milczy.
        XCTAssertEqual(latch.pressed(at: 9.0), .none)
        XCTAssertEqual(latch.released(at: 9.1), .end)
        XCTAssertFalse(latch.isLatched)
        // Po zamknięciu zatrzasku wszystko wraca do normy.
        XCTAssertEqual(latch.pressed(at: 12.0), .begin)
        XCTAssertEqual(latch.released(at: 13.5), .end)
    }

    func testPojedynczeStukniecaDalekoOdSiebieNieZatrzaskuja() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 0.1), .end)
        // Drugie stuknięcie po 2 s — za późno na podwójne.
        XCTAssertEqual(latch.pressed(at: 2.0), .begin)
        XCTAssertEqual(latch.released(at: 2.1), .end)
        XCTAssertFalse(latch.isLatched)
    }

    func testDlugieTrzymanieMiedzyStuknieciamiZerujePamiec() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.released(at: 0.1), .end)
        // Hold dłuższy niż próg stuknięcia — nie jest częścią podwójnego tapu.
        XCTAssertEqual(latch.pressed(at: 0.3), .begin)
        XCTAssertEqual(latch.released(at: 1.5), .end)
        // Szybkie stuknięcie zaraz po — wciąż pojedyncze, bo hold zerował pamięć.
        XCTAssertEqual(latch.pressed(at: 1.6), .begin)
        XCTAssertEqual(latch.released(at: 1.7), .end)
        XCTAssertFalse(latch.isLatched)
    }

    func testResetPoEscapeZwalniaZatrzask() {
        let latch = DictationLatch()
        _ = latch.pressed(at: 0)
        _ = latch.released(at: 0.1)
        _ = latch.pressed(at: 0.3)
        _ = latch.released(at: 0.4)
        XCTAssertTrue(latch.isLatched)
        latch.reset()
        XCTAssertFalse(latch.isLatched)
        // Po resecie stuknięcie normalnie ZACZYNA dyktowanie, nie „kończy".
        XCTAssertEqual(latch.pressed(at: 5.0), .begin)
    }
    func testFnThenZPromotesHoldWithoutFinalizing() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.pressed(at: 0), .begin)
        XCTAssertEqual(latch.toggleChord(), .none)
        XCTAssertEqual(latch.released(at: 0.2), .none)
        XCTAssertTrue(latch.isLatched)
        XCTAssertEqual(latch.pressed(at: 2), .none)
        XCTAssertEqual(latch.toggleChord(), .end)
        XCTAssertEqual(latch.released(at: 2.2), .none)
        XCTAssertFalse(latch.isLatched)
    }

    func testChordWithDifferentHoldKeyCanStopOnFirstTap() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.toggleChord(), .begin)
        XCTAssertEqual(latch.pressed(at: 1), .none)
        XCTAssertEqual(latch.released(at: 1.2), .end)
    }

    func testChordWithoutFnEventAndStrayRelease() {
        let latch = DictationLatch()
        XCTAssertEqual(latch.released(at: 0), .none)
        XCTAssertEqual(latch.toggleChord(), .begin)
        XCTAssertEqual(latch.released(at: 0.1), .none)
        XCTAssertEqual(latch.toggleChord(), .end)
        XCTAssertEqual(latch.released(at: 2), .none)
    }

}

extension DictationLatch.Action: Equatable {}
