@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics

/// Enumerates accessible windows on a background queue,
/// delivering results to the main queue.
final class WindowEnumerator: WindowEnumerating, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.optiontab.enumerator", qos: .userInitiated)

    /// Enumerate all accessible windows and deliver the result on the main queue.
    func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor ([WindowItem], CGWindowID?) -> Void) {
        queue.async {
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
                completion(filtered, focusedID)
            }
        }
    }

    /// Enumerate on-screen windows using CGWindowListCopyWindowInfo.
    private func enumerateOnScreen() -> [WindowItem] {
        let options: CGWindowListOption = [.excludeDesktopElements, .optionOnScreenAboveWindow, .optionOnScreenBelowWindow, .optionOnScreenOnly, .optionIncludingWindow,]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let validPIDs = Set(regularApps.map { $0.processIdentifier })

        return WindowFilter.filterOnScreenWindows(from: windowList, validPIDs: validPIDs)
    }

    /// Enumerate minimized windows by querying each running app's AXUIElement.
    private func enumerateMinimized() -> [WindowItem] {
        var minimizedWindows: [WindowItem] = []
        let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }

        for app in runningApps {
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { continue }
            guard app.processIdentifier != 0 else { continue }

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
                    ?? CGWindowID(truncatingIfNeeded: CFHash(axWindow))

                let appIcon = NSRunningApplication(processIdentifier: pid)?.icon

                let windowItem = WindowItem(
                    id: windowID,
                    pid: pid,
                    appName: app.localizedName ?? "",
                    title: title,
                    bounds: bounds,
                    isMinimized: true,
                    appIcon: appIcon,
                    lastFocusTime: 0
                )
                minimizedWindows.append(windowItem)
            }
        }

        return minimizedWindows
    }
}
