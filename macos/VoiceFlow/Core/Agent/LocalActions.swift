import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio

/// Proste akcje systemowe, które asystent wykonuje sam, bez Codexa: ułamek
/// sekundy zamiast kilku sekund startu agenta.
enum LocalActions {
    /// Definicje narzędzi dla Claude (Messages API). Bez `strict`: zmierzone
    /// 1.12.2026 — kompilacja gramatyki dokładała 1–2 s do pierwszego słowa
    /// odpowiedzi. Wejścia są proste i walidowane w `run`.
    static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "open_application",
                "description": "Open or bring to front a macOS application by its name, e.g. Safari, Chrome, Mail, Slack, Spotify, T3 Code, Finder.",
                "input_schema": [
                    "type": "object",
                    "properties": ["name": ["type": "string", "description": "Application name as shown in /Applications."]],
                    "required": ["name"], "additionalProperties": false,
                ] as [String: Any],
            ],
            [
                "name": "open_url",
                "description": "Open a web address in the default browser. Use for 'otwórz stronę …' or when the user asks to show a website.",
                "input_schema": [
                    "type": "object",
                    "properties": ["url": ["type": "string", "description": "Full https URL."]],
                    "required": ["url"], "additionalProperties": false,
                ] as [String: Any],
            ],
            [
                "name": "media_control",
                "description": "Control music/media playback: play_pause, next, previous.",
                "input_schema": [
                    "type": "object",
                    "properties": ["action": ["type": "string", "enum": ["play_pause", "next", "previous"]]],
                    "required": ["action"], "additionalProperties": false,
                ] as [String: Any],
            ],
            [
                "name": "set_volume",
                "description": "Set the system output volume in percent (0-100).",
                "input_schema": [
                    "type": "object",
                    "properties": ["percent": ["type": "integer", "description": "0-100"]],
                    "required": ["percent"], "additionalProperties": false,
                ] as [String: Any],
            ],
        ]
    }

    static let toolNames: Set<String> = ["open_application", "open_url", "media_control", "set_volume"]

    /// Wykonuje narzędzie i zwraca krótki opis wyniku dla modelu.
    @MainActor
    static func run(_ name: String, input: [String: Any]) -> (result: String, isError: Bool) {
        switch name {
        case "open_application":
            let appName = (input["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard let url = applicationURL(named: appName) else { return ("Nie znalazłem aplikacji \(appName).", true) }
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
            return ("Otwarto \(url.deletingPathExtension().lastPathComponent).", false)
        case "open_url":
            var raw = (input["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if !raw.contains("://") { raw = "https://" + raw }
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return ("Nieprawidłowy adres.", true)
            }
            NSWorkspace.shared.open(url)
            return ("Otwarto \(url.host ?? raw).", false)
        case "media_control":
            let action = input["action"] as? String ?? "play_pause"
            postMediaKey(action == "next" ? NX_KEYTYPE_NEXT : action == "previous" ? NX_KEYTYPE_PREVIOUS : NX_KEYTYPE_PLAY)
            return ("Wykonano \(action).", false)
        case "set_volume":
            let percent = max(0, min(100, input["percent"] as? Int ?? (input["percent"] as? NSNumber)?.intValue ?? 50))
            return setOutputVolume(Float(percent) / 100) ? ("Głośność \(percent)%.", false) : ("Nie udało się zmienić głośności.", true)
        default:
            return ("Nieznane narzędzie \(name).", true)
        }
    }

    /// Szuka aplikacji po nazwie: dokładnie, potem bez wielkości liter i
    /// spacji, potem po fragmencie — „chrome” ma trafić w „Google Chrome”.
    static func applicationURL(named name: String) -> URL? {
        let wanted = normalize(name)
        guard !wanted.isEmpty else { return nil }
        let directories = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                           NSHomeDirectory() + "/Applications", "/Applications/Utilities"]
        var candidates: [URL] = []
        for directory in directories {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            candidates += items.filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: directory).appendingPathComponent($0) }
        }
        let named = candidates.map { ($0, normalize($0.deletingPathExtension().lastPathComponent)) }
        if let exact = named.first(where: { $0.1 == wanted }) { return exact.0 }
        if let contains = named.filter({ $0.1.contains(wanted) }).min(by: { $0.1.count < $1.1.count }) { return contains.0 }
        return nil
    }

    private static func normalize(_ text: String) -> String {
        HallucinationFilter.normalize(text).replacingOccurrences(of: " ", with: "")
    }

    // MARK: - Klawisze multimedialne (NX_SYSDEFINED, tak jak klawiatura Apple)

    private static func postMediaKey(_ key: Int32) {
        func post(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((key << 16) | ((down ? 0xA : 0xB) << 8))
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
        post(down: true)
        post(down: false)
    }

    // MARK: - Głośność wyjścia (CoreAudio, główny kanał domyślnego wyjścia)

    private static func setOutputVolume(_ value: Float) -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return false }
        var volume = value
        var volumeAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                       mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(device, &volumeAddress, 0, nil, UInt32(MemoryLayout<Float>.size), &volume) == noErr
    }
}

/// Zaznaczony tekst w aktywnej aplikacji (Dostępność). Tylko odczyt; zamiana
/// odbywa się przez wklejenie, które nadpisuje zaznaczenie.
enum SelectionReader {
    static func selectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success,
              let text = selected as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }
}
