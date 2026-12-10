import ServiceManagement
import XCTest
@testable import VoiceFlow

/// Autostart: the decision logic only, without touching the real login items.
final class LaunchAtLoginTests: XCTestCase {

    func testPreferenceDefaultsToOnAndRemembersOff() {
        let defaults = UserDefaults(suiteName: "LaunchAtLoginTests-\(UUID().uuidString)")!
        XCTAssertTrue(LaunchAtLogin.preference(in: defaults))
        defaults.set(false, forKey: LaunchAtLogin.preferenceKey)
        XCTAssertFalse(LaunchAtLogin.preference(in: defaults))
    }

    func testOnlyACopyInApplicationsRegisters() {
        XCTAssertTrue(LaunchAtLogin.isInstalledCopy(bundleURL: URL(fileURLWithPath: "/Users/x/Applications/VoiceFlow.app")))
        XCTAssertTrue(LaunchAtLogin.isInstalledCopy(bundleURL: URL(fileURLWithPath: "/Applications/VoiceFlow.app")))
        XCTAssertFalse(LaunchAtLogin.isInstalledCopy(bundleURL: URL(fileURLWithPath: "/Users/x/Library/Developer/Xcode/DerivedData/VoiceFlow/Build/Products/Debug/VoiceFlow.app")))
        XCTAssertNil(LaunchAtLogin.action(preference: true, status: .notRegistered, installedCopy: false))
    }

    func testRegistersWhenWantedAndMissing() {
        XCTAssertEqual(LaunchAtLogin.action(preference: true, status: .notRegistered, installedCopy: true), true)
        XCTAssertEqual(LaunchAtLogin.action(preference: true, status: .notFound, installedCopy: true), true)
        XCTAssertNil(LaunchAtLogin.action(preference: true, status: .enabled, installedCopy: true))
    }

    func testUnregistersOnlyWhenSwitchedOff() {
        XCTAssertEqual(LaunchAtLogin.action(preference: false, status: .enabled, installedCopy: true), false)
        XCTAssertEqual(LaunchAtLogin.action(preference: false, status: .requiresApproval, installedCopy: true), false)
        XCTAssertNil(LaunchAtLogin.action(preference: false, status: .notRegistered, installedCopy: true))
    }
}
