@preconcurrency import AppKit
@preconcurrency import ApplicationServices

/// Workspace activation covers switches between apps, even when the app's
/// focused window hasn't changed. AX notifications cover switches within an app.
final class FocusTracker: @unchecked Sendable {
    private let tracker: MRUTracker
    // Only the serial queue touches the observer registry or registers with AX.
    private let queue = DispatchQueue(label: "com.optiontab.focustracker")
    private var observers: [pid_t: (observer: AXObserver, app: AXUIElement)] = [:]

    init(tracker: MRUTracker) {
        self.tracker = tracker
    }

    func start() {
        let workspace = NSWorkspace.shared
        let center = workspace.notificationCenter
        center.addObserver(self, selector: #selector(appDidLaunch(_:)),
                           name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidActivate(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidTerminate(_:)),
                           name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        if let front = workspace.frontmostApplication {
            recordFocus(for: front)
        }
        for app in workspace.runningApplications {
            trackApp(app)
        }
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        queue.sync {
            for pid in Array(observers.keys) {
                removeObserver(for: pid)
            }
        }
    }

    private func trackApp(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, pid != WindowFilter.ownPID, app.activationPolicy == .regular else { return }
        queue.async { [self] in
            guard observers[pid] == nil else { return }
            let application = AXUIElementCreateApplication(pid)
            var observer: AXObserver?
            guard AXObserverCreate(pid, focusCallback, &observer) == .success, let observer else { return }
            let context = Unmanaged.passUnretained(tracker).toOpaque()
            guard AXObserverAddNotification(observer, application, kAXFocusedWindowChangedNotification as CFString,
                                            context) == .success else { return }
            observers[pid] = (observer, application)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    private func removeObserver(for pid: pid_t) {
        guard let (observer, app) = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        AXObserverRemoveNotification(observer, app, kAXFocusedWindowChangedNotification as CFString)
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        trackApp(app)
    }

    @objc private func appDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        recordFocus(for: app)
        // A newly launched app may not have been ready to accept an AX observer.
        trackApp(app)
    }

    @objc private func appDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        tracker.removeWindows(for: pid)
        queue.async { [self] in removeObserver(for: pid) }
    }

    private func recordFocus(for app: NSRunningApplication) {
        guard app.activationPolicy == .regular, app.processIdentifier != WindowFilter.ownPID else { return }
        let pid = app.processIdentifier
        if let id = Self.focusedWindowID(for: pid) {
            tracker.updateFocus(windowID: id, pid: pid)
        }
    }

    static func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return windowID(of: value as! AXUIElement)
    }

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != kCGNullWindowID else { return nil }
        return id
    }
}

private func focusCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    var pid: pid_t = 0
    guard let refcon, AXUIElementGetPid(element, &pid) == .success,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }

    // Apps can report the new window itself or the application element.
    guard let id = FocusTracker.windowID(of: element) ?? FocusTracker.focusedWindowID(for: pid) else { return }
    let tracker = Unmanaged<MRUTracker>.fromOpaque(refcon).takeUnretainedValue()
    tracker.updateFocus(windowID: id, pid: pid)
}
