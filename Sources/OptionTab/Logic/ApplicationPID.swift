import AppKit
import os

/// AppKit can return -1 even for an app looked up by its real PID. Use
/// running-application identity to verify the window owner, never its name.
final class ApplicationPIDResolver<App: Hashable & Sendable>: Sendable {
    private let known = OSAllocatedUnfairLock(initialState: [App: pid_t]())

    func resolve(
        _ app: App, reportedPID: pid_t, candidates: @autoclosure () -> Set<pid_t>,
        lookup: (pid_t) -> App?
    ) -> pid_t? {
        let pid: pid_t
        if reportedPID > 0 {
            pid = reportedPID
        } else if let cached = known.withLock({ $0[app] }), lookup(cached) == app {
            // Minimized apps may no longer own any visible windows.
            return cached
        } else {
            guard let owner = candidates().first(where: { $0 > 0 && lookup($0) == app }) else { return nil }
            pid = owner
        }
        known.withLock { $0[app] = pid }
        return pid
    }

    /// At termination neither AppKit nor the window server may still have a PID.
    func forget(_ app: App) -> pid_t? {
        known.withLock { $0.removeValue(forKey: app) }
    }
}

extension NSRunningApplication {
    private static let pids = ApplicationPIDResolver<NSRunningApplication>()

    func resolvedPID(owners: Set<pid_t>? = nil) -> pid_t? {
        guard !isTerminated else { return nil }
        return Self.pids.resolve(
            self, reportedPID: processIdentifier,
            candidates: owners ?? Set((WindowEnumerator.allWindowOwners() ?? [:]).values),
            lookup: NSRunningApplication.init(processIdentifier:)
        )
    }

    func forgetPID() -> pid_t? {
        let cached = Self.pids.forget(self)
        return cached ?? (processIdentifier > 0 ? processIdentifier : nil)
    }
}
