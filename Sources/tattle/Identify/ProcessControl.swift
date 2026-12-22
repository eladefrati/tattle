import AppKit
import Foundation

/// Asking a process to quit. Only processes of the current user can be signalled, and only the
/// one that was listed: `started` is when the list says it started, and a pid that another
/// process has by now, or none, gets nothing. It is nil for one that was gone before it could
/// be listed.
enum ProcessControl {
    enum ControlError: Error, Equatable, CustomStringConvertible {
        case notYours
        case failed(errno: Int32)

        /// What the panel shows.
        var description: String {
            switch self {
            case .notYours: "The process runs as another user, so Tattle cannot quit it."
            case .failed(let errno): "The process could not be signalled: \(String(cString: strerror(errno)))."
            }
        }
    }

    static func canQuit(uid: UInt32) -> Bool { uid == getuid() }

    /// What a detail says in place of Quit. Root's code is not always macOS's: it says whose
    /// process it is, not that the process is the system.
    static func whyNoQuit(uid: UInt32) -> String { "Runs as \(UserName.describe(uid)), so Tattle cannot quit it" }

    /// An app gets the regular quit; anything else gets SIGTERM, and so does an app the quit
    /// could not be sent to.
    @MainActor
    static func quit(pid: Int32, uid: UInt32, started: Date?) throws {
        guard canQuit(uid: uid) else { throw ControlError.notYours }
        if let app = NSRunningApplication(processIdentifier: pid), quitsAsApp(bundle: app.bundleURL?.path) {
            try confirm(pid, started: started)
            if app.terminate() { return }
        }
        try signal(SIGTERM, to: pid, started: started)
    }

    /// Whether what Launch Services reports for a process is an app someone opened. A
    /// command-line process it registered is reported under its bare executable, and answers
    /// no quit event.
    static func quitsAsApp(bundle: String?) -> Bool { bundle.flatMap(AppBundle.opened) != nil }

    /// SIGKILL: the process gets no chance to save or clean up.
    static func forceQuit(pid: Int32, uid: UInt32, started: Date?) throws {
        guard canQuit(uid: uid) else { throw ControlError.notYours }
        try signal(SIGKILL, to: pid, started: started)
    }

    private static func signal(_ signal: Int32, to pid: Int32, started: Date?) throws {
        try confirm(pid, started: started)
        guard kill(pid, signal) == 0 else { throw ControlError.failed(errno: errno) }
    }

    private static func confirm(_ pid: Int32, started: Date?) throws {
        guard let started, ProcessTable.started(pid) == started else { throw ControlError.failed(errno: ESRCH) }
    }
}
