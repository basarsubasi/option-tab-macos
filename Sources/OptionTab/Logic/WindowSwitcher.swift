import CoreGraphics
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
}

protocol WindowEnumerating {
    @MainActor func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void)
}

/// Coordinates one press/hold/release sequence with the asynchronous window scan.
@MainActor
final class WindowSwitcher {
    private final class Request {
        // Start one window past the current window, then apply any queued steps.
        var position = 1
        var confirmed = false
    }

    private var pending: Request?
    private let panel: any SwitcherPresenting
    private let tracker: MRUTracker
    private let enumerator: any WindowEnumerating
    private let activate: @MainActor (WindowItem) -> Void

    init(panel: any SwitcherPresenting, tracker: MRUTracker,
         enumerator: any WindowEnumerating = WindowEnumerator(),
         activate: @escaping @MainActor (WindowItem) -> Void = WindowActivator.activate) {
        self.panel = panel
        self.tracker = tracker
        self.enumerator = enumerator
        self.activate = activate
    }

    func begin(mode: HotkeyManager.SwitcherMode, frontmostPID: pid_t?) {
        let request = Request()
        pending = request
        let scanStartedAt = ProcessInfo.processInfo.systemUptime
        enumerator.enumerate(frontmostPID: frontmostPID) { [weak self] scan in
            // Escape or a new shortcut invalidates the old scan, including its MRU update.
            guard let self, self.pending === request else { return }
            self.pending = nil

            // Reconcile all apps before filtering to preserve the other apps' history.
            var windows = self.tracker.reconcile(scan.windows, focusedWindowID: scan.focusedID,
                                                 allWindowOwners: scan.allWindowOwners,
                                                 scanStartedAt: scanStartedAt)
            if mode == .currentApp {
                guard let frontmostPID, frontmostPID > 0 else { return }
                windows = windows.filter { $0.pid == frontmostPID }
            }
            guard !windows.isEmpty else { return }

            let count = windows.count
            let index = ((request.position % count) + count) % count
            if request.confirmed {
                // The modifier was released before the scan finished. Skip the panel entirely.
                self.activate(windows[index])
            } else {
                self.panel.show(with: windows, selectedIndex: index)
            }
        }
    }

    func cycle(forward: Bool) {
        if let pending {
            if !pending.confirmed { pending.position += forward ? 1 : -1 }
        } else if forward {
            panel.cycleNext()
        } else {
            panel.cyclePrevious()
        }
    }

    func confirm() {
        if let pending {
            pending.confirmed = true
        } else {
            select(panel.selectedWindow)
        }
    }

    func select(_ window: WindowItem?) {
        cancel()
        if let window { activate(window) }
    }

    func cancel() {
        pending = nil
        panel.hide()
    }
}
