import AppKit
import CoreGraphics

/// Drabina wstrzykiwania z §7 planu: AX → CGEvent unicode → schowek+⌘V.
/// Tu implementujemy poziom 2 (domyślny dla live typingu, `apply(_:)`) i
/// poziom 3 (`insertViaClipboard`, fallback dla pól poza AX i dla dużych bloków).
/// Poziom 1 (AXValue/AXSelectedText) świadomie pominięty w MVP — CGEvent unicode
/// działa wszędzie, w tym w Electronie, i to jest jedyna ścieżka, którą trzeba
/// utrzymać na starcie.
final class TextInjector: TextInjecting {
    enum InjectorError: Error {
        case cgEventCreationFailed
    }

    private static let backspaceKeyCode: CGKeyCode = 0x33
    private static let vKeyCode: CGKeyCode = 0x09
    /// `CGEvent.keyboardSetUnicodeString` ma niedokumentowany, ale sprawdzony
    /// w praktyce limit długości bufora na jedno wywołanie — tniemy na kawałki.
    private static let unicodeChunkSize = 20

    /// Kasuje `deleteCount` znaków wstecz (backspace), potem wpisuje `insert`
    /// znak po znaku przez CGEvent unicode. Używane przy live typingu.
    func apply(_ plan: InjectionPlan) throws {
        // Najpierw WSZYSTKIE zdarzenia, dopiero potem wysyłka. Błąd tworzenia
        // zdarzenia w połowie planu (po skasowaniu, przed wpisaniem) zostawiał
        // pole w stanie, którego nie zna ani `differ`, ani licznik wpisanych
        // znaków (recenzja 1.12.2026).
        let events = try Self.backspaceEvents(count: plan.deleteCount) + Self.unicodeEvents(plan.insert)
        for event in events { event.post(tap: .cghidEventTap) }
    }

    /// Fallback dla pól poza zasięgiem AX/CGEvent (§7 pkt 3): kopiuje `text` do
    /// schowka, wkleja ⌘V, po chwili przywraca poprzednią zawartość schowka.
    func insertViaClipboard(_ text: String) throws {
        let pasteboard = NSPasteboard.general
        let previous = pasteboard.pasteboardItems?.first?.string(forType: .string)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        try sendCommandV()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            pasteboard.clearContents()
            if let previous {
                pasteboard.setString(previous, forType: .string)
            }
        }
    }

    // MARK: - CGEvent

    private static func backspaceEvents(count: Int) throws -> [CGEvent] {
        guard count > 0 else { return [] }
        let source = CGEventSource(stateID: .hidSystemState)
        var events: [CGEvent] = []
        events.reserveCapacity(count * 2)
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: backspaceKeyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: backspaceKeyCode, keyDown: false)
            else { throw InjectorError.cgEventCreationFailed }
            events += [down, up]
        }
        return events
    }

    private static func unicodeEvents(_ text: String) throws -> [CGEvent] {
        guard !text.isEmpty else { return [] }
        let source = CGEventSource(stateID: .hidSystemState)
        let utf16 = Array(text.utf16)
        var events: [CGEvent] = []
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + unicodeChunkSize, utf16.count)
            let chunk = Array(utf16[offset..<end])
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { throw InjectorError.cgEventCreationFailed }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            events += [down, up]
            offset = end
        }
        return events
    }

    private func sendCommandV() throws {
        do {
            try CGEventKeyCombo.post(keyCode: Self.vKeyCode, flags: .maskCommand)
        } catch {
            throw InjectorError.cgEventCreationFailed
        }
    }
}
