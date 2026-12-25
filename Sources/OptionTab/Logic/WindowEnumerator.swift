@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics

/// Enumerates accessible windows on a background queue,
/// delivering results to the main queue.
final class WindowEnumerator: WindowEnumerating {
    @MainActor private var scan: Task<Void, Never>?

    @MainActor func cancel() {
        scan?.cancel()
        scan = nil
    }

    /// Enumerate all accessible windows and deliver the result on the main queue.
    @MainActor func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void) {
        // A superseded scan may be blocked in AX. Start the new focus read
        // independently instead of queuing it behind obsolete work.
        cancel()
        scan = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            // Some apps never post focus-change notifications. Compare AX focus
            // before and after the scan without blocking the main thread.
            let canReadAX = AccessibilityHelper.isAccessibilityGranted
            let initialFocus = canReadAX ? frontmostPID.flatMap {
                FocusTracker.focusedWindowID(for: $0, timeout: 0.04)
            } : nil
            guard !Task.isCancelled else { return }
            let owners = Self.allWindowOwners()
            let options: CGWindowListOption = [.excludeDesktopElements, .optionOnScreenOnly]
            let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            var candidates = Set((owners ?? [:]).values)
            candidates.formUnion(list.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
            let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            let apps = Self.resolvedApplications(regular) { $0.resolvedPID(owners: candidates) }
            let onScreen = WindowFilter.filterOnScreenWindows(from: list, validPIDs: Set(apps.map(\.pid)))
            guard !Task.isCancelled else { return }
            let minimized = canReadAX
                ? Self.enumerateMinimized(apps, frontmostPID: frontmostPID, read: Self.minimizedWindows)
                : []
            guard !Task.isCancelled else { return }
            let finalFocus = initialFocus == nil ? nil : frontmostPID.flatMap {
                FocusTracker.focusedWindowID(for: $0, timeout: 0.04)
            }
            let focusedID = Self.focusedID(in: onScreen, frontmostPID: frontmostPID,
                                           reportedID: finalFocus ?? initialFocus)
            let merged = WindowFilter.mergeMinimizedWindows(
                onScreen: onScreen,
                minimized: minimized
            )
            let filtered = WindowFilter.filterForCurrentSpace(windows: merged, accessibilityGranted: canReadAX)
            await MainActor.run {
                guard !Task.isCancelled else { return }
                completion(WindowScan(windows: filtered, focusedID: focusedID, allWindowOwners: owners,
                                      focusChanged: finalFocus != nil && finalFocus != initialFocus))
            }
        }
    }

    /// Off-screen owners also identify minimized apps. Keep the separate on-screen
    /// query for front-to-back order, which optionAll does not preserve.
    static func allWindowOwners() -> [CGWindowID: pid_t]? {
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]],
              !list.isEmpty else { return nil }
        var owners: [CGWindowID: pid_t] = [:]
        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            owners[id] = pid
        }
        return owners
    }

    /// Share the same verified owners across the on-screen and minimized scans.
    static func resolvedApplications<App>(
        _ regular: [App], resolve: (App) -> pid_t?
    ) -> [(app: App, pid: pid_t)] {
        regular.compactMap { app in
            guard let pid = resolve(app), pid > 0, pid != WindowFilter.ownPID else { return nil }
            return (app, pid)
        }
    }

    static func focusedID(
        in windows: [WindowItem], frontmostPID: pid_t?, reportedID: CGWindowID?
    ) -> CGWindowID? {
        guard let pid = frontmostPID, pid > 0 else { return nil }
        if let id = reportedID, windows.contains(where: { $0.pid == pid && $0.id == id }) {
            return id
        }
        return windows.first { $0.pid == pid }?.id
    }

    /// Query the frontmost app first, then divide the remaining time among
    /// unvisited apps. Fast replies leave more time for the remaining apps.
    static func enumerateMinimized<App>(
        _ apps: [(app: App, pid: pid_t)], frontmostPID: pid_t?,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        read: (App, pid_t, AXScanBudget) -> [WindowItem]
    ) -> [WindowItem] {
        let deadline = now() + 0.15
        var order = Array(apps.indices)
        if let front = apps.firstIndex(where: { $0.pid == frontmostPID }) {
            order.insert(order.remove(at: front), at: 0)
        }
        var results = Array(repeating: [WindowItem](), count: apps.count)
        for (position, index) in order.enumerated() {
            let start = now()
            guard !Task.isCancelled, start < deadline else { break }
            let (app, pid) = apps[index]
            let remaining = deadline - start
            let share = remaining / Double(apps.count - position)
            let seconds = pid == frontmostPID ? max(share, remaining / 3) : share
            results[index] = read(app, pid, AXScanBudget(seconds: seconds, start: start))
        }
        // Scheduling must not change the stable order of unranked windows.
        return results.flatMap { $0 }
    }

    private static func minimizedWindows(
        app: NSRunningApplication, pid: pid_t, budget: AXScanBudget
    ) -> [WindowItem] {
        var minimizedWindows: [WindowItem] = []
        let appElement = AXUIElementCreateApplication(pid)
        guard budget.prepare(appElement) else { return [] }
        var windowsValue: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsValue
        )

        guard result == .success, let axWindows = windowsValue as? [AXUIElement] else {
            return []
        }

        for axWindow in axWindows {
            guard budget.prepare(axWindow) else { break }
            var isMinimizedValue: CFTypeRef?
            let minimizedResult = AXUIElementCopyAttributeValue(
                axWindow,
                kAXMinimizedAttribute as CFString,
                &isMinimizedValue
            )

            guard minimizedResult == .success,
                  let isMinimized = isMinimizedValue as? Bool,
                  isMinimized else {
                continue
            }

            let windowID = FocusTracker.windowID(of: axWindow)
            // Read optional metadata in one round trip so a stalled app
            // cannot spend the per-element timeout on every attribute.
            var title = ""
            var bounds: CGRect = .zero
            let attributes = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
            var result: CFArray?
            if budget.prepare(axWindow),
               AXUIElementCopyMultipleAttributeValues(axWindow, attributes, [], &result) == .success,
               let values = result as? [Any], values.count == 3 {
                title = values[0] as? String ?? ""
                let position = values[1] as CFTypeRef
                let size = values[2] as CFTypeRef
                var point = CGPoint.zero
                var cgSize = CGSize.zero
                if CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                   AXValueGetValue(position as! AXValue, .cgPoint, &point),
                   AXValueGetValue(size as! AXValue, .cgSize, &cgSize) {
                    bounds = CGRect(origin: point, size: cgSize)
                }
            }

            let windowItem = WindowItem(
                id: windowID ?? CGWindowID(truncatingIfNeeded: CFHash(axWindow)),
                pid: pid,
                appName: app.localizedName ?? "",
                title: title,
                bounds: bounds,
                isMinimized: true,
                appIcon: app.icon,
                lastFocusTime: 0,
                hasNativeWindowID: windowID != nil
            )
            minimizedWindows.append(windowItem)
        }

        return minimizedWindows
    }
}
