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
    @MainActor private static let clipboard = ClipboardPaste(pasteboard: .general)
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
    @MainActor func insertViaClipboard(_ text: String) throws {
        try Self.clipboard.insert(text) { try sendCommandV() }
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

@MainActor
final class ClipboardPaste {
    enum ClipboardError: Error {
        case cannotPreserveContents
        case changedDuringSnapshot
        case cannotWriteText
    }

    private let pasteboard: NSPasteboard
    private var pendingRestore: (change: Int, items: [NSPasteboardItem])?

    init(pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    func insert(_ text: String, postPaste: () throws -> Void) throws {
        let currentChange = pasteboard.changeCount
        let original: [NSPasteboardItem]
        if let pendingRestore, pendingRestore.change == currentChange {
            // A second paste still borrows the clipboard from the same copy.
            original = pendingRestore.items
        } else {
            original = try snapshot()
        }
        guard pasteboard.changeCount == currentChange else { throw ClipboardError.changedDuringSnapshot }

        pasteboard.clearContents()
        let wroteText = pasteboard.setString(text, forType: .string)
        let pasteChange = pasteboard.changeCount
        pendingRestore = (pasteChange, original)
        do {
            guard wroteText else { throw ClipboardError.cannotWriteText }
            try postPaste()
        } catch {
            restore(after: pasteChange)
            throw error
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.restore(after: pasteChange)
        }
    }

    private func snapshot() throws -> [NSPasteboardItem] {
        try (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else {
                    throw ClipboardError.cannotPreserveContents
                }
            }
            return copy
        }
    }

    private func restore(after pasteChange: Int) {
        guard let pendingRestore, pendingRestore.change == pasteChange else { return }
        self.pendingRestore = nil
        guard pasteboard.changeCount == pasteChange else { return }
        pasteboard.clearContents()
        if !pendingRestore.items.isEmpty {
            pasteboard.writeObjects(pendingRestore.items)
        }
    }
}
