import AppKit
import Foundation

@MainActor
protocol SwitcherPresenting: AnyObject {
    var selectedWindow: WindowItem? { get }
    func show(with windows: [WindowItem], selectedIndex: Int)
    func cycleNext()
    func cyclePrevious()
    func hide()
}

struct WindowScan: Sendable {
    let windows: [WindowItem]
    let focusedID: CGWindowID?
    // nil when the system could not provide a complete inventory.
    var allWindowOwners: [CGWindowID: pid_t]? = nil
    var focusChanged = false
}

protocol WindowEnumerating {
    @MainActor func cancel()
    @MainActor func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void)
}

/// Coordinates one press/hold/release sequence with the asynchronous window scan.
@MainActor
final class WindowSwitcher {
    private final class Request {
        // Start one window past the current window, then apply any queued steps.
        var position = 1
        var confirmedAt: TimeInterval?
    }

    private struct Activation {
        let target: WindowIdentity
        let revision: UInt64
        let time: TimeInterval
    }

    // Only the immediately following shortcut may consume a delayed focus event.
    private var lastActivation: Activation?

    // A quick tap must not steal focus long after the user has moved on.
    private static let maxReleaseDelay: TimeInterval = 0.35
    private let now: @MainActor () -> TimeInterval
    private let currentPID: @MainActor () -> pid_t?
    private var pending: Request?
    private var presentedFocus: (pid: pid_t, revision: UInt64)?
    private let panel: any SwitcherPresenting
    private let tracker: MRUTracker
    private let enumerator: any WindowEnumerating
    private var activation: WindowActivation?
    private let activate: @MainActor (WindowItem, WindowActivation) -> Void

    init(panel: any SwitcherPresenting, tracker: MRUTracker,
         enumerator: any WindowEnumerating = WindowEnumerator(),
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         currentPID: @escaping @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.resolvedPID() },
         activate: @escaping @MainActor (WindowItem, WindowActivation) -> Void = WindowActivator.activate) {
        self.now = now
        self.currentPID = currentPID
        self.panel = panel
        self.tracker = tracker
        self.enumerator = enumerator
        self.activate = activate
    }

    func begin(mode: HotkeyManager.SwitcherMode, frontmostPID: pid_t?) {
        activation?.cancel()
        activation = nil
        if pending != nil { enumerator.cancel() }
        presentedFocus = nil
        let request = Request()
        pending = request
        let start = tracker.focusSnapshot
        let previous = lastActivation
        lastActivation = nil
        let scanStartedAt = ProcessInfo.processInfo.systemUptime
        enumerator.enumerate(frontmostPID: frontmostPID) { [weak self] scan in
            // Escape or a new shortcut invalidates the old scan, including its MRU update.
            guard let self, self.pending === request else { return }
            self.pending = nil

            let deadline = request.confirmedAt.map { $0 + Self.maxReleaseDelay } ?? .infinity
            guard self.now() < deadline else { return }
            guard let frontmostPID, frontmostPID > 0,
                  let activePID = self.currentPID(), self.now() < deadline,
                  self.focusIsCurrent(scan, mode: mode, frontmostPID: frontmostPID,
                                      activePID: activePID, start: start, previous: previous) else { return }

            // Reconcile all apps before filtering to preserve the other apps' history.
            var windows = self.tracker.reconcile(scan.windows, focusedWindowID: scan.focusedID,
                                                 allWindowOwners: scan.allWindowOwners,
                                                 scanStartedAt: scanStartedAt)
            if mode == .currentApp {
                windows = windows.filter { $0.pid == frontmostPID }
            }
            guard !windows.isEmpty else { return }

            let count = windows.count
            let index = ((request.position % count) + count) % count
            if request.confirmedAt != nil {
                // The modifier was released before the scan finished. Skip the panel entirely.
                guard self.now() < deadline else { return }
                self.activateWindow(windows[index], from: activePID, deadline: deadline)
            } else {
                self.presentedFocus = (activePID, self.tracker.focusSnapshot.revision)
                self.panel.show(with: windows, selectedIndex: index)
            }
        }
    }

    private func activateWindow(_ window: WindowItem, from origin: pid_t, deadline: TimeInterval) {
        let revision = tracker.focusSnapshot.revision
        let target = window.identity
        let request = WindowActivation(deadline: deadline) { [weak self] started in
            guard let self, self.now() < deadline,
                  let pid = self.currentPID(), self.now() < deadline else { return false }
            let focus = self.tracker.focusSnapshot
            // After raising a window we may receive its own focus notification
            // before the remaining activation steps finish.
            guard pid == origin || (started && pid == target.pid),
                  focus.revision == revision ||
                  (started && focus.revision == revision &+ 1 && focus.window == target) else { return false }
            if !started && window.hasNativeWindowID {
                self.lastActivation = Activation(target: target, revision: revision, time: self.now())
            }
            return true
        }
        activation = request
        activate(window, request)
    }

    private func focusIsCurrent(
        _ scan: WindowScan, mode: HotkeyManager.SwitcherMode, frontmostPID: pid_t,
        activePID pid: pid_t, start: MRUTracker.FocusSnapshot, previous: Activation?
    ) -> Bool {
        let current = tracker.focusSnapshot
        // The workspace may identify the active app before its first AX event.
        // Accept that one event only when it confirms a stable scan of the same app.
        if previous == nil, pid == frontmostPID, start.window?.pid != pid,
           current.revision == start.revision &+ 1, !scan.focusChanged,
           let id = scan.focusedID, current.window == WindowIdentity(pid: pid, id: id) {
            return true
        }

        // Both AX reads can occur after a silent change. Also compare against
        // the focus already recorded when the shortcut was pressed.
        if pid == frontmostPID, current.revision == start.revision, !scan.focusChanged {
            guard let origin = start.window, origin.pid == pid, let id = scan.focusedID,
                  id != origin.id else { return true }
            // Synchronize a silent app so the next shortcut starts at the new window.
            tracker.updateFocus(windowID: id, pid: pid)
        }

        // A rapid second tap can race the first tap's workspace or AX notification.
        // A different app, sibling window or intervening focus change still cancels it.
        guard let previous, now() - previous.time <= Self.maxReleaseDelay,
              previous.revision == start.revision, pid == previous.target.pid,
              mode == .allApps || pid == frontmostPID,
              scan.windows.contains(where: { $0.identity == previous.target && $0.hasNativeWindowID })
        else { return false }

        let observed = current.revision == start.revision &+ 1 && current.window == previous.target
        guard observed || current.revision == start.revision else { return false }
        let scanned = scan.focusedID == previous.target.id
        if scan.focusChanged { return scanned }
        return observed || scanned
    }

    func cycle(forward: Bool) {
        if let pending {
            if pending.confirmedAt == nil { pending.position += forward ? 1 : -1 }
        } else if forward {
            panel.cycleNext()
        } else {
            panel.cyclePrevious()
        }
    }

    func confirm() {
        if let pending {
            if pending.confirmedAt == nil { pending.confirmedAt = now() }
        } else {
            let deadline = now() + Self.maxReleaseDelay
            guard let presentedFocus, currentPID() == presentedFocus.pid,
                  tracker.focusSnapshot.revision == presentedFocus.revision else {
                cancel()
                return
            }
            let selected = panel.selectedWindow
            cancel()
            if let selected { activateWindow(selected, from: presentedFocus.pid, deadline: deadline) }
        }
    }

    func select(_ window: WindowItem?) {
        let deadline = now() + Self.maxReleaseDelay
        cancel()
        if let window, let pid = currentPID() {
            activateWindow(window, from: pid, deadline: deadline)
        }
    }

    func cancel() {
        activation?.cancel()
        activation = nil
        enumerator.cancel()
        presentedFocus = nil
        pending = nil
        lastActivation = nil
        panel.hide()
    }
}
