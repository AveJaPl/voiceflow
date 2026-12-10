import Foundation
import ServiceManagement

/// Starts VoiceFlow at login through `SMAppService.mainApp`.
///
/// Before this the app had no login item and no LaunchAgent, so every restart
/// of the Mac left dictation dead until someone remembered to open the app by
/// hand (observed 2026-12-10: reboots on 8.12 and 10.12, nothing running, the
/// F5 key silently doing nothing).
///
/// The preference defaults to on. Only a copy installed in an `Applications`
/// folder registers itself, so a debug build from DerivedData never replaces
/// the real app as the login item.
enum LaunchAtLogin {
    static let preferenceKey = "voiceflow.launchAtLogin"

    /// The stored choice, `true` when the user has never touched the switch.
    static func preference(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    /// Whether this bundle may register itself at all.
    static func isInstalledCopy(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        bundleURL.deletingLastPathComponent().lastPathComponent == "Applications"
    }

    /// What to ask ServiceManagement for, or `nil` when nothing should change.
    static func action(preference: Bool, status: SMAppService.Status, installedCopy: Bool) -> Bool? {
        guard installedCopy else { return nil }
        switch (preference, status) {
        case (true, .enabled), (false, .notRegistered), (false, .notFound):
            return nil
        case (true, _):
            return true
        case (false, _):
            return false
        }
    }

    /// Called at launch and whenever the setting changes.
    static func apply(preference: Bool) {
        let service = SMAppService.mainApp
        guard let register = action(preference: preference, status: service.status, installedCopy: isInstalledCopy()) else {
            DebugLog.write("LoginItem", "bez zmian (preferencja \(preference), status \(describe(service.status)))")
            return
        }
        do {
            if register {
                try service.register()
            } else {
                try service.unregister()
            }
            DebugLog.write("LoginItem", "\(register ? "zarejestrowano" : "wyrejestrowano"), status \(describe(service.status))")
        } catch {
            DebugLog.write("LoginItem", "\(register ? "rejestracja" : "wyrejestrowanie") nie powiodło się: \(error.localizedDescription), status \(describe(service.status))")
        }
    }

    static var isRegistered: Bool { SMAppService.mainApp.status == .enabled }

    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: return "włączony"
        case .notRegistered: return "niezarejestrowany"
        case .requiresApproval: return "czeka na zgodę w Ustawieniach systemowych"
        case .notFound: return "nie znaleziono"
        @unknown default: return "nieznany (\(status.rawValue))"
        }
    }
}
