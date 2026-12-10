import Darwin
import Foundation

/// Reads Call Assist's crash-safe PID sentinel file; `HotkeyMonitor` passes Right ⌘
/// through to Call Assist while its call is live.
enum CallAssistPresence {
    static var defaultSentinelURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CallAssist/call-active.pid", isDirectory: false)
    }

    static func isLiveCallActive(
        sentinelURL: URL = defaultSentinelURL,
        isProcessAlive: (pid_t) -> Bool = defaultIsProcessAlive
    ) -> Bool {
        guard let raw = try? String(contentsOf: sentinelURL, encoding: .utf8) else {
            return false
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(trimmed), pid > 0 else {
            return false
        }
        return isProcessAlive(pid)
    }

    static func defaultIsProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}
