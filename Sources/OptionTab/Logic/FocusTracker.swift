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

        let front = workspace.frontmostApplication
        for app in workspace.runningApplications {
            trackApp(app, active: app == front)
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

    private func trackApp(_ app: NSRunningApplication, active: Bool = false) {
        guard app.activationPolicy == .regular, let pid = app.resolvedPID(), pid != WindowFilter.ownPID else { return }
        if active, let id = Self.focusedWindowID(for: pid) {
            tracker.updateFocus(windowID: id, pid: pid)
        }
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
        // A newly launched app may not have been ready to accept an AX observer.
        trackApp(app, active: true)
    }

    @objc private func appDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        guard let pid = app.forgetPID() else { return }
        tracker.removeWindows(for: pid)
        queue.async { [self] in removeObserver(for: pid) }
    }

    static func focusedWindowID(for pid: pid_t, timeout: Float = 0.1) -> CGWindowID? {
        guard pid > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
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
          NSWorkspace.shared.frontmostApplication?.resolvedPID() == pid else { return }

    // Apps can report the new window itself or the application element.
    guard let id = FocusTracker.windowID(of: element) ?? FocusTracker.focusedWindowID(for: pid) else { return }
    let tracker = Unmanaged<MRUTracker>.fromOpaque(refcon).takeUnretainedValue()
    tracker.updateFocus(windowID: id, pid: pid)
}
