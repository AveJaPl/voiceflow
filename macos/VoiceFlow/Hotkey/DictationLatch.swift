import Foundation

/// A short F5 tap latches immediately. Modifier shortcuts latch on a double
/// tap. Another tap ends the session in either case.
/// Holding starts immediately and finishes on release.
final class DictationLatch {

    enum Action {
        /// Zacznij dyktowanie.
        case begin
        /// Zakończ dyktowanie (pełny przebieg + wstrzyknięcie).
        case end
        /// Nic nie rób — zatrzask trzyma sesję otwartą.
        case none
    }

    /// Dłuższe przyciśnięcie niż to nie jest już „stuknięciem" — to zwykłe
    /// hold-to-talk.
    private let quickTapMaxSeconds: TimeInterval
    /// Maksymalny odstęp między PUSZCZENIAMI dwóch szybkich stuknięć, żeby
    /// liczyły się jako podwójne.
    private let doubleTapWindowSeconds: TimeInterval

    private(set) var isLatched = false
    private var pressedAt: TimeInterval?
    private var lastQuickTapReleaseAt: TimeInterval = -.infinity
    /// Puszczenie klawisza po stuknięciu, które ZAMKNĘŁO zatrzask, nie może
    /// wygenerować drugiego `end`.
    private var suppressNextRelease = false

    init(quickTapMaxSeconds: TimeInterval = 0.35, doubleTapWindowSeconds: TimeInterval = 0.6) {
        self.quickTapMaxSeconds = quickTapMaxSeconds
        self.doubleTapWindowSeconds = doubleTapWindowSeconds
    }

    func pressed(at now: TimeInterval) -> Action {
        guard pressedAt == nil else { return .none }
        pressedAt = now
        // A latched session stops on release. Fn+Z can now be resolved before
        // the Fn press accidentally stops the recording it is meant to toggle.
        return isLatched ? .none : .begin
    }

    func toggleChord() -> Action {
        let alreadyStartedByHold = pressedAt != nil
        if isLatched {
            reset()
            return .end
        }
        isLatched = true
        suppressNextRelease = alreadyStartedByHold
        return alreadyStartedByHold ? .none : .begin
    }

    func released(at now: TimeInterval, latchOnSingleTap: Bool = false) -> Action {
        let started = pressedAt
        pressedAt = nil
        if suppressNextRelease {
            suppressNextRelease = false
            return .none
        }
        guard let started else { return .none }
        if isLatched {
            if latchOnSingleTap, now - lastQuickTapReleaseAt <= doubleTapWindowSeconds {
                lastQuickTapReleaseAt = -.infinity
                return .none
            }
            reset()
            return .end
        }
        if now - started <= quickTapMaxSeconds {
            if latchOnSingleTap || now - lastQuickTapReleaseAt <= doubleTapWindowSeconds {
                isLatched = true
                lastQuickTapReleaseAt = latchOnSingleTap ? now : -.infinity
                return .none
            }
            lastQuickTapReleaseAt = now
        } else {
            lastQuickTapReleaseAt = -.infinity
        }
        return .end
    }

    /// Escape/anulowanie z zewnątrz: sesja już nie żyje, zatrzask nie ma czego
    /// trzymać.
    func reset() {
        isLatched = false
        suppressNextRelease = false
        pressedAt = nil
        lastQuickTapReleaseAt = -.infinity
    }
}
