import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Skrót klawiszowy z tekstu modelu („cmd+l”, „enter”, „shift+tab”).
struct KeyCombo: Equatable {
    let keyCode: CGKeyCode
    let flags: CGEventFlags

    static func == (lhs: KeyCombo, rhs: KeyCombo) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.flags.rawValue == rhs.flags.rawValue
    }

    /// Kody wirtualnych klawiszy (układ ANSI; polski programisty ma te same pozycje liter).
    static let keyCodes: [String: CGKeyCode] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
        "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
        "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E,
        "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
        "enter": 0x24, "return": 0x24, "tab": 0x30, "space": 0x31, "backspace": 0x33, "delete": 0x33,
        "forwarddelete": 0x75, "escape": 0x35, "esc": 0x35,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
    ]

    static func parse(_ text: String) -> KeyCombo? {
        let parts = text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+", omittingEmptySubsequences: false)
            .map(String.init)
        guard let keyName = parts.last, !keyName.isEmpty else { return nil }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "cmd", "command", "⌘", "meta", "super": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return nil
            }
        }
        let aliases = ["⏎": "enter", "↩": "enter", "esc": "escape", "pgup": "pageup", "pgdn": "pagedown",
                       "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right", "del": "delete"]
        guard let code = keyCodes[aliases[keyName] ?? keyName] else { return nil }
        return KeyCombo(keyCode: code, flags: flags)
    }
}

/// Wykonanie akcji agenta na ekranie: kliknięcia, pisanie, skróty, przewijanie.
enum ScreenActions {
    enum ClickKind { case single, double, right }

    /// Klik w element: pola tekstowe myszą (fokus i kursor tam, gdzie trzeba),
    /// reszta przez `AXPress` (nie rusza kursora), a gdy aplikacja go nie
    /// obsługuje — myszą w środek ramki.
    static func click(element: AXUIElement, frame: CGRect, role: String, kind: ClickKind = .single) -> String {
        if kind == .single, !ScreenReader.typingRoles.contains(role),
           AXUIElementPerformAction(element, kAXPressAction as CFString) == .success {
            return "naciśnięto"
        }
        mouseClick(at: CGPoint(x: frame.midX, y: frame.midY), kind: kind)
        return "kliknięto myszą"
    }

    static func mouseClick(at point: CGPoint, kind: ClickKind = .single) {
        let source = CGEventSource(stateID: .hidSystemState)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = kind == .right
            ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(15_000)
        let clicks = kind == .double ? 2 : 1
        for index in 1...clicks {
            let downEvent = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: point, mouseButton: button)
            let upEvent = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: point, mouseButton: button)
            downEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(index))
            upEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(index))
            downEvent?.post(tap: .cghidEventTap)
            usleep(8_000)
            upEvent?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

    /// Pisanie znak po znaku zdarzeniami Unicode — działa z polskimi znakami i
    /// nie dotyka schowka. Długie teksty idą kawałkami z krótką przerwą, bo
    /// przeglądarki gubią znaki przy zbyt szybkim strumieniu.
    static func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        let utf16 = Array(text.utf16)
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + 20, utf16.count)
            var chunk = Array(utf16[offset..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            offset = end
            usleep(6_000)
        }
    }

    static func press(_ combo: KeyCombo) {
        try? CGEventKeyCombo.post(keyCode: combo.keyCode, flags: combo.flags, holdMillis: 10)
    }

    /// Przewijanie w punkcie (okno pod kursorem dostaje zdarzenie).
    static func scroll(at point: CGPoint, down: Bool, lines: Int) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        let steps = max(1, min(lines, 30))
        for _ in 0..<steps {
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(down ? -3 : 3), wheel2: 0, wheel3: 0)
            event?.location = point
            event?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
    }

    /// Środek okna na pierwszym planie — tam idzie przewijanie bez wskazanego elementu.
    static func frontWindowCenter() -> CGPoint {
        if let app = NSWorkspace.shared.frontmostApplication {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            if let window: AXUIElement = ScreenReader.attribute(element, kAXFocusedWindowAttribute),
               let frame = ScreenReader.frame(window) {
                return CGPoint(x: frame.midX, y: frame.midY)
            }
        }
        let size = NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
        return CGPoint(x: size.width / 2, y: size.height / 2)
    }

    @MainActor
    static func activate(appNamed name: String) -> Bool {
        let wanted = name.lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName?.lowercased() ?? "") == wanted || ($0.localizedName?.lowercased().contains(wanted) ?? false)
        }), running.activationPolicy == .regular {
            running.activate()
            return true
        }
        guard let url = LocalActions.applicationURL(named: name) else { return false }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
        return true
    }

    // MARK: - Zrzut okna

    struct Screenshot {
        let jpegBase64: String
        /// Ramka okna w punktach ekranu i skala obrazu (px obrazu na punkt).
        let windowFrame: CGRect
        let scale: CGFloat
    }

    enum ScreenshotError: LocalizedError {
        case noWindow, encodingFailed
        var errorDescription: String? {
            switch self {
            case .noWindow: "Nie znalazłem okna na pierwszym planie."
            case .encodingFailed: "Nie udało się zakodować zrzutu."
            }
        }
    }

    /// Zrzut okna aplikacji na pierwszym planie (ScreenCaptureKit; wymaga
    /// uprawnienia „Nagrywanie ekranu”). Szerokość do 1280 px, JPEG.
    static func screenshotFrontWindow() async throws -> Screenshot {
        guard let pid = await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier }) else { throw ScreenshotError.noWindow }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 50 }
        guard let window = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
            throw ScreenshotError.noWindow
        }
        let configuration = SCStreamConfiguration()
        let scale = min(1, 1280 / window.frame.width)
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                               configuration: configuration)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else { throw ScreenshotError.encodingFailed }
        return Screenshot(jpegBase64: data.base64EncodedString(), windowFrame: window.frame, scale: scale)
    }
}

/// Ramka podświetlenia: pokazuje, w co agent za chwilę kliknie. Panel nie
/// przyjmuje myszy ani fokusu, więc nie przeszkadza w samej akcji.
@MainActor
final class HighlightOverlay {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func flash(_ quartzFrame: CGRect, duration: TimeInterval = 0.9) {
        guard let primary = NSScreen.screens.first else { return }
        // Dostępność liczy od lewego górnego rogu głównego ekranu, AppKit od lewego dolnego.
        let padded = quartzFrame.insetBy(dx: -4, dy: -4)
        let cocoa = CGRect(x: padded.minX, y: primary.frame.height - padded.maxY, width: padded.width, height: padded.height)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.setFrame(cocoa, display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self?.panel?.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in self?.panel?.orderOut(nil) }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = NSView()
        view.wantsLayer = true
        view.layer?.borderColor = NSColor.systemOrange.cgColor
        view.layer?.borderWidth = 3
        view.layer?.cornerRadius = 6
        view.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        panel.contentView = view
        return panel
    }
}
