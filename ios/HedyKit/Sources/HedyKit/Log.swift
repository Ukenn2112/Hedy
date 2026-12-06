import Foundation
import os

/// Diagnostic log: unified logging (subsystem: the bundle id) plus stdout, so
/// `devicectl device process launch --console` shows it during development.
public enum HedyLog {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hedy", category: "app")

    public static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        print("[hedy] \(message)")
    }
}
