@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics

/// Enumerates accessible windows on a background queue,
/// delivering results to the main queue.
final class WindowEnumerator: WindowEnumerating, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.optiontab.enumerator", qos: .userInitiated)

    /// Enumerate all accessible windows and deliver the result on the main queue.
    func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void) {
        queue.async {
            let owners = Self.allWindowOwners()
            let options: CGWindowListOption = [.excludeDesktopElements, .optionOnScreenOnly]
            let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            var candidates = Set((owners ?? [:]).values)
            candidates.formUnion(list.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
            let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            let apps = Self.resolvedApplications(regular) { $0.resolvedPID(owners: candidates) }
            let onScreen = WindowFilter.filterOnScreenWindows(from: list, validPIDs: Set(apps.map(\.pid)))
            let focusedID = Self.focusedID(in: onScreen, frontmostPID: frontmostPID,
                                           focusedWindow: FocusTracker.focusedWindowID(for:))
            let minimized = AccessibilityHelper.isAccessibilityGranted
                ? self.enumerateMinimized(apps)
                : []
            let merged = WindowFilter.mergeMinimizedWindows(
                onScreen: onScreen,
                minimized: minimized
            )
            let filtered = WindowFilter.filterForCurrentSpace(windows: merged)
            DispatchQueue.main.async {
                completion(WindowScan(windows: filtered, focusedID: focusedID, allWindowOwners: owners))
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
        in windows: [WindowItem], frontmostPID: pid_t?, focusedWindow: (pid_t) -> CGWindowID?
    ) -> CGWindowID? {
        guard let pid = frontmostPID, pid > 0 else { return nil }
        if let id = focusedWindow(pid), windows.contains(where: { $0.pid == pid && $0.id == id }) {
            return id
        }
        return windows.first { $0.pid == pid }?.id
    }

    private func enumerateMinimized(_ apps: [(app: NSRunningApplication, pid: pid_t)]) -> [WindowItem] {
        var minimizedWindows: [WindowItem] = []
        for (app, pid) in apps {
            let appElement = AXUIElementCreateApplication(pid)
            var windowsValue: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(
                appElement,
                kAXWindowsAttribute as CFString,
                &windowsValue
            )

            guard result == .success, let axWindows = windowsValue as? [AXUIElement] else {
                continue
            }

            for axWindow in axWindows {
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

                // Get window title
                var titleValue: CFTypeRef?
                let titleResult = AXUIElementCopyAttributeValue(
                    axWindow,
                    kAXTitleAttribute as CFString,
                    &titleValue
                )
                let title = (titleResult == .success) ? (titleValue as? String ?? "") : ""

                // Get window position and size
                var positionValue: CFTypeRef?
                let posResult = AXUIElementCopyAttributeValue(
                    axWindow,
                    kAXPositionAttribute as CFString,
                    &positionValue
                )
                var sizeValue: CFTypeRef?
                let sizeResult = AXUIElementCopyAttributeValue(
                    axWindow,
                    kAXSizeAttribute as CFString,
                    &sizeValue
                )

                var bounds: CGRect = .zero
                if posResult == .success, sizeResult == .success {
                    var point = CGPoint.zero
                    var cgSize = CGSize.zero
                    if let posVal = positionValue, let sizeVal = sizeValue,
                       AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
                       AXValueGetValue(sizeVal as! AXValue, .cgSize, &cgSize) {
                        bounds = CGRect(origin: point, size: cgSize)
                    }
                }

                // Preserve the same identity across minimize/restore when AX exposes it.
                let windowID = FocusTracker.windowID(of: axWindow)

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
        }

        return minimizedWindows
    }
}
