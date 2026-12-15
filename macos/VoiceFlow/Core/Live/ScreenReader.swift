import AppKit
import ApplicationServices

/// Jeden element interfejsu widoczny dla agenta.
struct ScreenElement: Equatable {
    let id: Int
    let role: String
    let label: String
    let value: String?
    /// Ramka w punktach ekranu, początek w lewym górnym rogu głównego ekranu
    /// (tak jak w Dostępności i w zdarzeniach myszy CGEvent).
    let frame: CGRect
    let enabled: Bool
    let focused: Bool
}

/// Stan ekranu przekazywany modelowi jako tekst.
struct ScreenSnapshot {
    var appName: String
    var bundleID: String?
    var windowTitle: String
    var url: String?
    var elements: [ScreenElement]
    var truncated: Bool

    /// Zwięzły opis dla modelu: jeden element w linii, numer do `act`.
    func describe() -> String {
        var lines = ["Aplikacja: \(appName)" + (windowTitle.isEmpty ? "" : " — okno „\(windowTitle)”")]
        if let url { lines.append("Adres: \(url)") }
        if elements.isEmpty {
            lines.append("(brak elementów w Dostępności — użyj screenshot albo skrótów klawiszowych)")
        }
        for element in elements {
            var line = "[\(element.id)] \(Self.roleName(element.role))"
            if !element.label.isEmpty { line += " „\(element.label)”" }
            if let value = element.value, !value.isEmpty { line += " = „\(value)”" }
            if element.focused { line += " (fokus)" }
            if !element.enabled { line += " (nieaktywny)" }
            line += " @\(Int(element.frame.midX)),\(Int(element.frame.midY))"
            lines.append(line)
        }
        if truncated { lines.append("(lista ucięta — przewiń albo zawęź, jeśli szukasz czegoś niżej)") }
        return lines.joined(separator: "\n")
    }

    static func roleName(_ role: String) -> String {
        switch role {
        case "AXButton": "przycisk"
        case "AXLink": "link"
        case "AXTextField": "pole"
        case "AXSecureTextField": "pole hasła"
        case "AXTextArea": "pole tekstu"
        case "AXSearchField": "wyszukiwanie"
        case "AXComboBox": "lista z polem"
        case "AXCheckBox": "pole wyboru"
        case "AXRadioButton": "opcja"
        case "AXPopUpButton": "lista"
        case "AXMenuButton": "menu"
        case "AXMenuItem": "pozycja menu"
        case "AXTab", "AXTabButton": "karta"
        case "AXSlider": "suwak"
        case "AXStaticText": "tekst"
        case "AXHeading": "nagłówek"
        case "AXImage": "obraz"
        case "AXCell": "komórka"
        case "AXRow": "wiersz"
        case "AXDisclosureTriangle": "rozwiń"
        default: role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role
        }
    }
}

/// Czyta drzewo Dostępności okna na pierwszym planie. Wywołania AX idą do
/// innego procesu i potrafią blokować, więc całość działa poza głównym
/// wątkiem, z limitem czasu i liczby odwiedzonych węzłów.
final class ScreenReader: @unchecked Sendable {
    private let lock = NSLock()
    private var refs: [Int: AXUIElement] = [:]
    private var frames: [Int: CGRect] = [:]
    private var roles: [Int: String] = [:]
    /// Aplikacje, którym już kazaliśmy zbudować drzewo dla treści WWW.
    private var enabledPIDs: Set<pid_t> = []

    static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab", "AXSlider",
        "AXDisclosureTriangle", "AXCell", "AXIncrementor",
    ]
    static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
    static let typingRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"]

    func element(_ id: Int) -> (ref: AXUIElement, frame: CGRect, role: String)? {
        lock.lock(); defer { lock.unlock() }
        guard let ref = refs[id], let frame = frames[id] else { return nil }
        return (ref, frame, roles[id] ?? "")
    }

    /// Zdjęcie okna aplikacji na pierwszym planie (albo wskazanej po PID).
    func snapshot(maxElements: Int = 160, maxTextElements: Int = 70, budget: TimeInterval = 0.9) -> ScreenSnapshot {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return ScreenSnapshot(appName: "?", bundleID: nil, windowTitle: "", url: nil, elements: [], truncated: false)
        }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.4)
        enableWebAccessibility(appElement, pid: pid)

        var window: AXUIElement?
        if let focused: AXUIElement = Self.attribute(appElement, kAXFocusedWindowAttribute) { window = focused }
        else if let main: AXUIElement = Self.attribute(appElement, kAXMainWindowAttribute) { window = main }
        let windowTitle = window.flatMap { Self.attribute($0, kAXTitleAttribute) as String? } ?? ""
        let windowFrame = window.flatMap(Self.frame) ?? NSScreen.screens.first.map { CGRect(origin: .zero, size: $0.frame.size) } ?? .zero

        var collected: [(AXUIElement, ScreenElement)] = []
        var textCount = 0
        var truncated = false
        var url: String?
        var focusedElement: AXUIElement?
        if let focused: AXUIElement = Self.attribute(appElement, kAXFocusedUIElementAttribute) { focusedElement = focused }

        let deadline = Date().addingTimeInterval(budget)
        var queue: [AXUIElement] = window.map { [$0] } ?? []
        var visited = 0
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            visited += 1
            if visited > 4_000 || Date() > deadline { truncated = true; break }
            let values = Self.attributes(node, [
                kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                "AXPlaceholderValue", kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
            ])
            let role = values[0] as? String ?? ""
            let subrole = values[1] as? String ?? ""
            let frame = Self.frame(position: values[6], size: values[7])
            if role == "AXWebArea", url == nil, let link: URL = Self.attribute(node, "AXURL") { url = link.absoluteString }
            // Poddrzewa całkowicie poza oknem (przewinięta treść strony) pomijamy.
            if let frame, frame.width > 1, frame.height > 1, !frame.intersects(windowFrame.insetBy(dx: -4, dy: -4)) { continue }
            if let children = values[9] as? [AXUIElement] { queue.append(contentsOf: children) }

            let effectiveRole = subrole == "AXSecureTextField" ? "AXSecureTextField" : (subrole == "AXTabButton" ? "AXTab" : role)
            let isInteractive = Self.interactiveRoles.contains(effectiveRole) || effectiveRole == "AXSecureTextField"
            let isText = Self.textRoles.contains(role)
            guard isInteractive || isText, let frame, frame.width > 1, frame.height > 1 else { continue }
            let label = Self.label(title: values[2] as? String, description: values[3] as? String,
                                   value: isText ? values[4] : nil, placeholder: values[5] as? String)
            if isText {
                guard !label.isEmpty, textCount < maxTextElements else { continue }
                textCount += 1
            }
            if !isText, label.isEmpty, !Self.typingRoles.contains(effectiveRole) { continue }
            var value: String?
            if Self.typingRoles.contains(effectiveRole) {
                // Hasła nie trafiają do modelu — tylko informacja, czy pole jest puste.
                if effectiveRole == "AXSecureTextField" {
                    value = ((values[4] as? String)?.isEmpty ?? true) ? "" : "•••"
                } else {
                    value = Self.clip(values[4] as? String, 80)
                }
            }
            let isFocused = focusedElement.map { CFEqual($0, node) } ?? false
            let element = ScreenElement(id: collected.count + 1, role: effectiveRole, label: label, value: value,
                                        frame: frame, enabled: values[8] as? Bool ?? true, focused: isFocused)
            collected.append((node, element))
            if collected.count >= maxElements { truncated = true; break }
        }

        lock.lock()
        refs = Dictionary(uniqueKeysWithValues: collected.map { ($0.1.id, $0.0) })
        frames = Dictionary(uniqueKeysWithValues: collected.map { ($0.1.id, $0.1.frame) })
        roles = Dictionary(uniqueKeysWithValues: collected.map { ($0.1.id, $0.1.role) })
        lock.unlock()
        return ScreenSnapshot(appName: app.localizedName ?? "?", bundleID: app.bundleIdentifier, windowTitle: windowTitle,
                              url: url, elements: collected.map(\.1), truncated: truncated)
    }

    /// Chrome i aplikacje na Electronie budują drzewo dla treści strony dopiero
    /// wtedy, gdy ktoś o to poprosi (`AXManualAccessibility`). Pierwsze zdjęcie
    /// po włączeniu bywa niepełne, dlatego czekamy chwilę tylko za pierwszym razem.
    private func enableWebAccessibility(_ app: AXUIElement, pid: pid_t) {
        lock.lock()
        let first = enabledPIDs.insert(pid).inserted
        lock.unlock()
        guard first else { return }
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if result == .success { usleep(250_000) }
    }

    static func label(title: String?, description: String?, value: Any?, placeholder: String?) -> String {
        let candidates = [title, description, value as? String, placeholder]
        for candidate in candidates {
            if let text = clip(candidate, 90), !text.isEmpty { return text }
        }
        return ""
    }

    static func clip(_ text: String?, _ limit: Int) -> String? {
        guard let text else { return nil }
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    // MARK: - AX

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        return value as? T
    }

    static func attributes(_ element: AXUIElement, _ names: [String]) -> [Any?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
              let array = values as? [Any] else { return Array(repeating: nil, count: names.count) }
        return array.map { item in
            // Brak atributu przychodzi jako AXValue typu kAXValueAXErrorType.
            if CFGetTypeID(item as CFTypeRef) == AXValueGetTypeID(), AXValueGetType(item as! AXValue) == .axError { return nil }
            return item
        }
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        frame(position: attribute(element, kAXPositionAttribute) as AXValue?, size: attribute(element, kAXSizeAttribute) as AXValue?)
    }

    static func frame(position: Any?, size: Any?) -> CGRect? {
        guard let position, let size,
              CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}
