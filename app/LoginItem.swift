// LoginItem.swift — "start at login" LaunchAgent. All file/launchctl work is in Rust (syscore).

import Foundation

enum LoginItem {
    static let label = "com.nullmoth.smcngpustatus"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    private static var executablePath: String {
        Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
    }

    static var isEnabled: Bool {
        executablePath.withCString { sc_login_enabled($0) != 0 }
    }

    @discardableResult
    static func enable() -> Bool {
        executablePath.withCString { sc_login_enable($0) != 0 }
    }

    static func disable() {
        sc_login_disable()
    }

    /// Keeps a previously enabled agent valid after the app has been moved or updated.
    static func repairIfNeeded() {
        executablePath.withCString { _ = sc_login_repair($0) }
    }
}
