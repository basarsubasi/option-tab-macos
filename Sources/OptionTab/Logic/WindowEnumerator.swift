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
            let onScreen = self.enumerateOnScreen()
            // Some apps don't post AX focus changes. Check the actual window
            // when switching and fall back to the app's frontmost visible window.
            let focusedID = frontmostPID.flatMap { pid -> CGWindowID? in
                if let id = FocusTracker.focusedWindowID(for: pid),
                   onScreen.contains(where: { $0.pid == pid && $0.id == id }) {
                    return id
                }
                return onScreen.first { $0.pid == pid }?.id
            }
            let minimized = AccessibilityHelper.isAccessibilityGranted
                ? self.enumerateMinimized()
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

    /// Off-screen owners establish liveness only. Keep the separate on-screen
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

    /// Enumerate on-screen windows using CGWindowListCopyWindowInfo.
    private func enumerateOnScreen() -> [WindowItem] {
        let options: CGWindowListOption = [.excludeDesktopElements, .optionOnScreenOnly]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let validPIDs = Self.regularOwnerPIDs(
            in: windowList, regularApps: regularApps, processID: \.processIdentifier,
            lookup: NSRunningApplication.init(processIdentifier:)
        )

        return WindowFilter.filterOnScreenWindows(from: windowList, validPIDs: validPIDs)
    }

    /// AppKit can report -1 for a running app even when Core Graphics knows
    /// its window's owner PID. Verify that owner against the regular app itself.
    static func regularOwnerPIDs<App: Equatable>(
        in windowList: [[String: Any]],
        regularApps: [App],
        processID: (App) -> pid_t,
        lookup: (pid_t) -> App?
    ) -> Set<pid_t> {
        var validPIDs = Set<pid_t>()
        var unresolved: [App] = []
        for app in regularApps {
            let pid = processID(app)
            if pid > 0 {
                validPIDs.insert(pid)
            } else {
                unresolved.append(app)
            }
        }
        guard !unresolved.isEmpty else { return validPIDs }

        let owners = Set(windowList.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        for pid in owners.subtracting(validPIDs) where pid > 0 {
            if let app = lookup(pid), unresolved.contains(app) {
                validPIDs.insert(pid)
            }
        }
        return validPIDs
    }

    /// Enumerate minimized windows by querying each running app's AXUIElement.
    private func enumerateMinimized() -> [WindowItem] {
        var minimizedWindows: [WindowItem] = []
        let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }

        for app in runningApps {
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { continue }
            guard app.processIdentifier > 0 else { continue }

            let pid = app.processIdentifier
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

                let appIcon = NSRunningApplication(processIdentifier: pid)?.icon

                let windowItem = WindowItem(
                    id: windowID ?? CGWindowID(truncatingIfNeeded: CFHash(axWindow)),
                    pid: pid,
                    appName: app.localizedName ?? "",
                    title: title,
                    bounds: bounds,
                    isMinimized: true,
                    appIcon: appIcon,
                    lastFocusTime: 0,
                    hasNativeWindowID: windowID != nil
                )
                minimizedWindows.append(windowItem)
            }
        }

        return minimizedWindows
    }
}
