@preconcurrency import AppKit
@preconcurrency import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: inout CGWindowID) -> AXError

/// One authorization per focus-changing action. Background AX preparation
/// may outlive the shortcut, its deadline, or even the original application.
@MainActor
final class WindowActivation {
    let deadline: TimeInterval
    private let isCurrent: (Bool) -> Bool
    private var started = false
    private var cancelled = false
    fileprivate var worker: Task<Void, Never>?

    init(deadline: TimeInterval, isCurrent: @escaping (Bool) -> Bool) {
        self.deadline = deadline
        self.isCurrent = isCurrent
    }

    /// Raising a specific window is best effort. The app can still be brought
    /// forward when AX is unavailable, times out or has no matching window.
    @discardableResult
    func run(raiseWindow: @escaping @Sendable () async -> Void,
             activateApp: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> {
        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            await raiseWindow()
            await MainActor.run {
                guard self.authorize() else { return }
                activateApp()
            }
        }
        worker = task
        return task
    }

    func cancel() {
        cancelled = true
        worker?.cancel()
        worker = nil
    }

    func authorize() -> Bool {
        guard !cancelled, isCurrent(started) else {
            cancelled = true
            return false
        }
        started = true
        return true
    }
}

enum WindowActivator {
    @MainActor
    static func activate(_ window: WindowItem, _ request: WindowActivation) {
        guard let app = NSRunningApplication(processIdentifier: window.pid), !app.isTerminated else { return }
        request.run {
            guard AccessibilityHelper.isAccessibilityGranted else { return }
            await raise(window, request: request, budget: AXScanBudget(deadline: request.deadline))
        } activateApp: {
            guard !app.isTerminated else { return }
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// Read the target once off the main actor. Each AX call gets at most
    /// the time still available to this shortcut, including any queue delay.
    private static func raise(_ window: WindowItem, request: WindowActivation, budget: AXScanBudget) async {
        let element = AXUIElementCreateApplication(window.pid)
        guard budget.prepare(element) else { return }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value)
        guard result == .success, let windows = value as? [AXUIElement] else { return }
        let target = windows.first { candidate in
            guard budget.prepare(candidate) else { return false }
            if window.hasNativeWindowID {
                return FocusTracker.windowID(of: candidate) == window.id
            }
            return CGWindowID(truncatingIfNeeded: CFHash(candidate)) == window.id
        }
        guard let target else { return }

        if window.isMinimized {
            guard await request.authorize(), budget.prepare(target),
                  AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString,
                                               kCFBooleanFalse) == .success else { return }
        }
        guard await request.authorize(), budget.prepare(target) else { return }
        let raised = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        guard raised != .cannotComplete, raised != .invalidUIElement,
              await request.authorize(), budget.prepare(target) else { return }
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    /// Returns true only when Accessibility accepted the close request.
    @MainActor
    static func close(_ window: WindowItem) -> Bool {
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return false }

        return close(window, among: windows, id: FocusTracker.windowID(of:)) { target in
            var button: CFTypeRef?
            guard AXUIElementCopyAttributeValue(target, kAXCloseButtonAttribute as CFString, &button) == .success,
                  let button, CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
            return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
        }
    }

    static func close<Window>(
        _ window: WindowItem, among windows: [Window],
        id: (Window) -> CGWindowID?, pressClose: (Window) -> Bool
    ) -> Bool {
        guard window.hasNativeWindowID, window.id != kCGNullWindowID,
              let target = windows.first(where: { id($0) == window.id }) else { return false }
        return pressClose(target)
    }
}
