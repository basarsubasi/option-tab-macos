import CoreGraphics
import Foundation
import os

/// Focus notifications can arrive before a window is enumerated. Keep their
/// timestamps separately from the latest window metadata, under the same lock.
final class MRUTracker: Sendable {
    private struct Focus: Sendable {
        let pid: pid_t?
        let time: TimeInterval
        let revision: UInt64
    }

    private struct State: Sendable {
        var windows: [WindowItem] = []
        var focus: [CGWindowID: Focus] = [:]
        var latestTime: TimeInterval = 0
        var focusRevision: UInt64 = 0

        mutating func recordFocus(_ id: CGWindowID, pid: pid_t?) {
            // Duplicate AX and workspace notifications for one window are common.
            if focus[id]?.time != latestTime || focus[id]?.pid != pid {
                focusRevision &+= 1
            }
            // Keep a strict order even for two events in the same clock tick.
            latestTime = max(ProcessInfo.processInfo.systemUptime, latestTime.nextUp)
            focus[id] = Focus(pid: pid, time: latestTime, revision: focusRevision)
        }

        func orderedWindows() -> [WindowItem] {
            // Swift's stable sort retains front-to-back order for unfocused windows.
            windows.map { window in
                var item = window
                if let event = focus[item.id], event.pid == nil || event.pid == item.pid {
                    item.lastFocusTime = max(item.lastFocusTime, event.time)
                }
                return item
            }.sorted { $0.lastFocusTime > $1.lastFocusTime }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    struct FocusSnapshot: Sendable {
        let revision: UInt64
        let window: WindowIdentity?
    }

    var focusSnapshot: FocusSnapshot {
        state.withLock { state in
            let latest = state.focus.first { $0.value.time == state.latestTime }
            let window = latest.flatMap { id, event in
                event.pid.map { WindowIdentity(pid: $0, id: id) }
            }
            return FocusSnapshot(revision: state.focusRevision, window: window)
        }
    }

    func updateFocus(windowID: CGWindowID, pid: pid_t? = nil) {
        state.withLock { state in
            let owner = pid ?? state.windows.first { $0.id == windowID }?.pid
            state.recordFocus(windowID, pid: owner)
        }
    }

    func updateFocus(window: WindowItem) {
        state.withLock { state in
            state.windows.removeAll { $0.id == window.id }
            state.windows.append(window)
            state.latestTime = max(state.latestTime, window.lastFocusTime)
            state.recordFocus(window.id, pid: window.pid)
        }
    }

    func addWindow(_ window: WindowItem) {
        state.withLock { state in
            guard !state.windows.contains(where: { $0.id == window.id }) else { return }
            state.windows.append(window)
            state.latestTime = max(state.latestTime, window.lastFocusTime)
        }
    }

    func removeWindow(windowID: CGWindowID) {
        state.withLock { state in
            state.windows.removeAll { $0.id == windowID }
            state.focus.removeValue(forKey: windowID)
        }
    }

    func removeWindows(for pid: pid_t) {
        state.withLock { state in
            state.windows.removeAll { $0.pid == pid }
            state.focus = state.focus.filter { $0.value.pid != pid }
        }
    }

    /// Reset the tracker from an explicit set of timestamped windows.
    func replaceAll(_ newWindows: [WindowItem]) {
        state.withLock { state in
            state = State(windows: newWindows, latestTime: newWindows.map(\.lastFocusTime).max() ?? 0)
        }
    }

    /// Refresh titles, icons and minimized state without resetting focus history.
    /// The panel starts at index 1, so the current window belongs at index 0.
    func reconcile(
        _ liveWindows: [WindowItem],
        focusedWindowID: CGWindowID?,
        allWindowOwners: [CGWindowID: pid_t]? = nil,
        since start: FocusSnapshot? = nil
    ) -> [WindowItem] {
        state.withLock { state in
            // Consecutive events may share an uptime reading. Only an actual
            // change of focus advances the revision captured by the scan.
            let revision = start?.revision ?? state.focusRevision
            let owners = Dictionary(liveWindows.map { ($0.id, $0.pid) }, uniquingKeysWith: { first, _ in first })
            state.focus = state.focus.filter { id, event in
                // A window can gain focus after the scan has already passed it.
                if event.revision > revision { return true }
                // Missing from this Space or a failed AX query does not mean closed.
                guard let pid = owners[id] ?? allWindowOwners?[id] else {
                    return allWindowOwners == nil
                }
                return event.pid == nil || event.pid == pid
            }
            state.windows = liveWindows
            if state.focusRevision == revision, let id = focusedWindowID, let pid = owners[id] {
                state.recordFocus(id, pid: pid)
            }
            return state.orderedWindows()
        }
    }

    func sortedWindows() -> [WindowItem] {
        state.withLock { $0.orderedWindows() }
    }
}
