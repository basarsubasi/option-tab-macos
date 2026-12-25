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
        typealias Origin = (mode: HotkeyManager.SwitcherMode, pid: pid_t?, revision: UInt64)
        let origin: Origin
        var pairsWithPrevious = false

        init(origin: Origin) { self.origin = origin }

        // Start one window past the current window, then apply any queued steps.
        var position = 1
        var confirmedAt: TimeInterval?
    }

    private struct Activation {
        let target: WindowIdentity
        let revision: UInt64
        let deadline: TimeInterval
    }

    // The next tap may arrive before the selected window has taken focus.
    private var lastActivation: Activation?

    // A quick tap must not steal focus long after the user has moved on.
    private static let maxReleaseDelay: TimeInterval = 0.35
    private let now: @MainActor () -> TimeInterval
    private let currentPID: @MainActor () -> pid_t?
    private var pending: Request?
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
        let start = tracker.focusSnapshot
        let request = Request(origin: (mode, frontmostPID, start.revision))
        if let pending {
            enumerator.cancel()
            if pending.origin == request.origin, pending.position == 1, let released = pending.confirmedAt {
                request.pairsWithPrevious = now() < released + Self.maxReleaseDelay
            }
        }
        pending = request
        // Determine whether the two taps overlap when the second one starts.
        // Its own scan can outlast the first activation's deadline.
        let previous = lastActivation.flatMap {
            $0.revision == start.revision && now() < $0.deadline ? $0.target : nil
        }
        lastActivation = nil
        let scanStartedAt = ProcessInfo.processInfo.systemUptime
        enumerator.enumerate(frontmostPID: frontmostPID) { [weak self] scan in
            // Escape or a new shortcut invalidates the old scan, including its MRU update.
            guard let self, self.pending === request else { return }
            self.pending = nil

            // Only an automatic switch can go stale while the scan is pending.
            var quickTap: (origin: pid_t, deadline: TimeInterval)?
            var expected: WindowIdentity?
            if let released = request.confirmedAt {
                if let previous, scan.windows.contains(where: { $0.hasNativeWindowID && $0.identity == previous }) {
                    expected = previous
                }
                let deadline = released + Self.maxReleaseDelay
                guard let frontmostPID, frontmostPID > 0, self.now() < deadline,
                      let pid = self.currentPID(), self.now() < deadline,
                      self.focusIsCurrent(scan, mode: mode, frontmostPID: frontmostPID,
                                          activePID: pid, start: start, previous: expected) else { return }
                quickTap = (pid, deadline)
            }

            // Reconcile all apps before filtering to preserve the other apps' history.
            var windows = self.tracker.reconcile(scan.windows, focusedWindowID: scan.focusedID,
                                                 allWindowOwners: scan.allWindowOwners,
                                                 scanStartedAt: scanStartedAt)
            if mode == .currentApp {
                guard let frontmostPID, frontmostPID > 0 else { return }
                windows = windows.filter { $0.pid == frontmostPID }
            }
            guard !windows.isEmpty else { return }

            // Use the first tap's intended order only for this scan. Do not
            // record a focus event for an AX action that may never run.
            var arriving: WindowIdentity?
            if let expected, let quickTap, start.window?.pid == quickTap.origin,
               self.tracker.focusSnapshot.revision == start.revision,
               windows.first?.identity == start.window,
               let index = windows.firstIndex(where: { $0.identity == expected }), index > 0 {
                windows.insert(windows.remove(at: index), at: 0)
                arriving = expected
            }

            let count = windows.count
            let index = ((request.position % count) + count) % count
            if let quickTap {
                guard self.now() < quickTap.deadline else { return }
                self.activateQuickTap(windows[index], from: quickTap.origin,
                                      deadline: quickTap.deadline, arriving: arriving)
            } else {
                self.panel.show(with: windows, selectedIndex: index)
            }
        }
    }

    private func activateQuickTap(_ window: WindowItem, from origin: pid_t,
                                  deadline: TimeInterval, arriving: WindowIdentity?) {
        let revision = tracker.focusSnapshot.revision
        let target = window.identity
        let request = WindowActivation(deadline: deadline) { [weak self] started in
            guard let self, self.now() < deadline,
                  let pid = self.currentPID(), self.now() < deadline else { return false }
            let focus = self.tracker.focusSnapshot
            // After raising a window we may receive its own focus notification
            // before the remaining activation steps finish.
            guard pid == origin || pid == arriving?.pid || (started && pid == target.pid) else { return false }
            if focus.revision == revision { return true }
            guard focus.revision == revision &+ 1, let focused = focus.window else { return false }
            return focused == arriving || (started && focused == target)
        }
        schedule(window, request, revision: revision)
    }

    private func schedule(_ window: WindowItem, _ request: WindowActivation, revision: UInt64) {
        if window.hasNativeWindowID {
            lastActivation = Activation(target: window.identity, revision: revision,
                                        deadline: min(request.deadline, now() + Self.maxReleaseDelay))
        }
        activation = request
        activate(window, request)
    }

    private func focusIsCurrent(
        _ scan: WindowScan, mode: HotkeyManager.SwitcherMode, frontmostPID: pid_t,
        activePID pid: pid_t, start: MRUTracker.FocusSnapshot, previous: WindowIdentity?
    ) -> Bool {
        let current = tracker.focusSnapshot
        if pid == frontmostPID, !scan.focusChanged {
            // History can lag behind a silent app. Reconcile it from the stable
            // scan unless a newer focus event contradicts that scan.
            if current.revision == start.revision { return true }
            if previous == nil, start.window?.pid != pid,
               current.revision == start.revision &+ 1, let id = scan.focusedID,
               current.window == WindowIdentity(pid: pid, id: id) { return true }
        }

        // A rapid second tap can race the first tap's workspace or AX notification.
        // A different app, sibling window or intervening focus change still cancels it.
        guard let previous, pid == previous.pid,
              mode == .allApps || pid == frontmostPID else { return false }

        let observed = current.revision == start.revision &+ 1 && current.window == previous
        guard observed || current.revision == start.revision else { return false }
        let scanned = scan.focusedID == previous.id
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
            guard pending.confirmedAt == nil else { return }
            // Two simple taps before either scan completes leave focus where
            // it started. Holding or cycling the second shortcut still works.
            if pending.pairsWithPrevious && pending.position == 1 {
                cancel()
            } else {
                pending.confirmedAt = now()
            }
        } else {
            select(panel.selectedWindow)
        }
    }

    func select(_ window: WindowItem?) {
        cancel()
        guard let window else { return }
        // A visible selection is explicit. Only cancellation can revoke it.
        let request = WindowActivation(deadline: .infinity) { _ in true }
        schedule(window, request, revision: tracker.focusSnapshot.revision)
    }

    func cancel() {
        activation?.cancel()
        activation = nil
        enumerator.cancel()
        pending = nil
        lastActivation = nil
        panel.hide()
    }
}
