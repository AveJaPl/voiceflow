import AppKit
import ApplicationServices

/// Przekazanie sterowania do OpenAI Skydive. Skydive nie ma API (stan
/// 15.12.2026): działa tylko w aplikacji ChatGPT na Macu, uruchamiany ikoną
/// obok profilu. Otwieramy ChatGPT i naciskamy tę ikonę przez Dostępność.
/// Skydive słucha mikrofonu sam, więc VoiceFlow na ten czas milknie.
enum SkydiveHandoff {
    enum Outcome: Equatable {
        case started
        case appMissing
        case buttonMissing(appVersion: String)
    }

    @MainActor
    static func start() async -> Outcome {
        guard let url = LocalActions.applicationURL(named: "ChatGPT") else { return .appMissing }
        let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        // Okno ChatGPT potrzebuje chwili po starcie; szukamy przycisku do 4 s.
        for _ in 0..<8 {
            let found = await Task.detached(priority: .userInitiated) { pressSkydiveButton(appURL: url) }.value
            if found { return .started }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return .buttonMissing(appVersion: version)
    }

    /// Szuka w oknach ChatGPT elementu, którego nazwa zawiera „Skydive”, i go naciska.
    private static func pressSkydiveButton(appURL: URL) -> Bool {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL == appURL }) else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let windows: [AXUIElement] = ScreenReader.attribute(root, kAXWindowsAttribute) else { return false }
        var queue = windows
        var head = 0
        while head < queue.count, head < 3_000 {
            let node = queue[head]
            head += 1
            let values = ScreenReader.attributes(node, [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXChildrenAttribute])
            let text = [values[0], values[1], values[2]].compactMap { $0 as? String }.joined(separator: " ")
            if isSkydiveLabel(text), AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                DebugLog.write("Live", "Skydive: naciśnięto „\(text)”")
                return true
            }
            if let children = values[3] as? [AXUIElement] { queue.append(contentsOf: children) }
        }
        return false
    }

    static func isSkydiveLabel(_ text: String) -> Bool {
        text.lowercased().contains("skydive")
    }
}
