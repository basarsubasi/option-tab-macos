import CoreGraphics
import Foundation
import Testing
@testable import OptionTab

/// Hold the scan callback until the test delivers it, so both event orders
/// run deterministically without a real panel or Accessibility permission.
@MainActor
final class WindowSwitcherTests: WindowEnumerating, SwitcherPresenting {
    private let tracker = MRUTracker()
    private var scans: [@MainActor ([WindowItem], CGWindowID?) -> Void] = []
    private var activated: [CGWindowID] = []
    private var showCount = 0
    private var visible: [WindowItem] = []
    private var index = 0
    private var time: TimeInterval = 0
    private var activePID: pid_t?
    private var focusChangedDuringScan = false

    private func makeSwitcher() -> WindowSwitcher {
        WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                       now: { self.time }, currentPID: { self.activePID }) { window, request in
            guard request.authorize() else { return }
            self.activated.append(window.id)
        }
    }

    private func window(_ id: CGWindowID, pid: pid_t = 100) -> WindowItem {
        WindowItem(id: id, pid: pid, appName: "Test", title: "", bounds: .zero,
                   isMinimized: false, appIcon: nil, lastFocusTime: 0)
    }

    func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void) {
        activePID = frontmostPID
        scans.append { [weak self] windows, focusedID in
            completion(WindowScan(windows: windows, focusedID: focusedID,
                                  focusChanged: self?.focusChangedDuringScan ?? false))
        }
    }

    private var cancellationCount = 0
    func cancel() { cancellationCount += 1 }

    var selectedWindow: WindowItem? { visible.isEmpty ? nil : visible[index] }

    func show(with windows: [WindowItem], selectedIndex: Int) {
        showCount += 1
        visible = windows
        index = selectedIndex
    }

    func cycleNext() { index = (index + 1) % visible.count }
    func cyclePrevious() { index = (index + visible.count - 1) % visible.count }
    func hide() { visible = [] }

    @Test("A blocked close leaves the main thread free to complete Option+Tab")
    func switchDuringClose() async {
        let switcher = makeSwitcher()
        let list = [window(1), window(2, pid: 200), window(3)]
        let switched = DispatchSemaphore(value: 0)
        let closer = WindowCloser { _, _ in
            #expect(!Thread.isMainThread)
            // The close cannot finish until the main queue processes a shortcut.
            DispatchQueue.main.async {
                switcher.begin(mode: .allApps, frontmostPID: 100)
                switcher.confirm()
                self.scans[0](list, 1)
                switched.signal()
            }
            return switched.wait(timeout: .now() + 2) == .success
        }

        let accepted: Bool = await withCheckedContinuation { result in
            closer.close(list[2]) { result.resume(returning: $0) }
        }
        #expect(accepted)
        #expect(activated == [2])
        #expect(showCount == 0)
    }

    @Test("Releasing before the scan finishes switches once to the previous MRU window without showing the panel")
    func quickRelease() {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 3, pid: 200)
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        #expect(activated.isEmpty)

        scans[0]([window(1), window(2), window(3, pid: 200)], 1)
        #expect(activated == [3])
        #expect(showCount == 0)
        #expect(visible.isEmpty)
    }

    @Test("A recovered frontmost PID scopes Option+Q and puts the current window first for Option+Tab")
    func recoveredFrontmostPID() {
        let resolver = ApplicationPIDResolver<String>()
        let pid = resolver.resolve("Discord", reportedPID: -1, candidates: [33318]) { _ in "Discord" }
        let windows = [window(1, pid: 33318), window(2), window(3, pid: 300), window(4, pid: 33318)]
        let focus = WindowEnumerator.focusedID(in: windows, frontmostPID: pid, reportedID: nil)
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 3, pid: 300)
        tracker.updateFocus(windowID: 2, pid: 100)
        switcher.begin(mode: .allApps, frontmostPID: pid)
        switcher.confirm()
        scans[0](windows, focus)
        #expect(activated == [2])

        switcher.begin(mode: .currentApp, frontmostPID: pid)
        scans[1](windows, focus)
        #expect(visible.map(\.id) == [1, 4])
        #expect(selectedWindow?.id == 4)
    }

    @Test("Unresolved current-app shortcuts cannot select an unrelated application")
    func missingFrontmostPID() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .currentApp, frontmostPID: nil)
        switcher.confirm()
        scans[0]([window(1), window(2, pid: 200)], nil)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
    }

    @Test("Moving to a different window in the same app invalidates a released scan")
    func focusChangedAfterRelease() {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 1, pid: 100)
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        tracker.updateFocus(windowID: 3, pid: 100)
        scans[0]([window(1), window(2), window(3)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
        #expect(tracker.sortedWindows().isEmpty)
    }

    @Test("A changed AX focus snapshot cancels the release even if the app posts no notifications")
    func silentWindowChange() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        switcher.confirm()
        focusChangedDuringScan = true
        scans[0]([window(1), window(2)], 2)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
    }

    @Test("Switching apps invalidates a quick tap even without an AX focus notification")
    func appChangedAfterRelease() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        switcher.confirm()
        activePID = 200
        scans[0]([window(1), window(2)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
    }

    @Test("A slow scan expires after release and the next shortcut still works")
    func delayedScan() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        time += 1
        switcher.confirm()
        scans[0]([window(1), window(2)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
        #expect(tracker.sortedWindows().isEmpty)

        switcher.begin(mode: .allApps, frontmostPID: 100)
        time += 1 // Time holding the keys does not count against the release deadline.
        switcher.confirm()
        time += 0.05
        scans[1]([window(1), window(2)], 1)
        #expect(activated == [2])
    }

    @Test("Duplicate focus notifications for the current window do not cancel a quick switch")
    func duplicateFocus() {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 1, pid: 100)
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        tracker.updateFocus(windowID: 1, pid: 100)
        scans[0]([window(1), window(2)], 1)
        #expect(activated == [2])
    }

    @Test("A second tap returns to the starting window while the first raise is unfinished",
          arguments: ["beforeRaise", "duringRaise", "sameApp", "afterPanel", "lateFocus", "slowScans"])
    func unfinishedActivation(scenario: String) throws {
        var jobs: [(WindowItem, WindowActivation)] = []
        let switcher = WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                                      now: { self.time }, currentPID: { self.activePID }) { item, request in
            jobs.append((item, request))
        }
        let a = window(1)
        let b = window(2, pid: scenario == "sameApp" ? 100 : 200)
        let list = [a, b, window(3)]
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        if scenario == "afterPanel" { scans[0](list, a.id) }
        switcher.confirm()
        if scenario == "slowScans" { time += 0.29 }
        if scenario != "afterPanel" { scans[0](list, a.id) }
        let first = try #require(jobs.first?.1)
        if scenario == "duringRaise" || scenario == "lateFocus" { #expect(first.authorize()) }

        time += 0.02
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        if scenario == "slowScans" { time += 0.12 }
        scans[1](list, a.id)
        #expect(jobs.map { $0.0.id } == [2, 1])
        #expect(!first.authorize())
        #expect(tracker.focusSnapshot.window == a.identity)
        if scenario == "lateFocus" {
            // The in-flight raise took effect after the return scan finished.
            activePID = b.pid
            tracker.updateFocus(windowID: b.id, pid: b.pid)
        }
        let second = try #require(jobs.last?.1)
        #expect(second.authorize())
        #expect(visible.isEmpty)
    }

    @Test("A second tap that finishes scanning before release highlights the return window",
          arguments: [true, false])
    func returnPanel(cycle: Bool) {
        let switcher = makeSwitcher()
        let list = [window(1), window(2, pid: 200), window(3)]
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        scans[0](list, 1)
        time += 0.03
        switcher.begin(mode: .allApps, frontmostPID: 100)
        scans[1](list, 1)
        #expect(visible.map(\.id) == [2, 1, 3])
        #expect(selectedWindow?.id == 1)
        #expect(tracker.focusSnapshot.window == list[0].identity)
        if cycle { switcher.cycle(forward: true) }
        switcher.confirm()
        #expect(activated == (cycle ? [2, 3] : [2, 1]))
        #expect(visible.isEmpty)
    }

    @Test("A cancelled, expired or displaced target cannot change the next selection",
          arguments: ["cancel", "expired", "newOwner", "silentFocus", "externalFocus"])
    func discardedActivation(reason: String) {
        let switcher = makeSwitcher()
        let a = window(1)
        let b = window(2, pid: 200)
        let c = window(3)
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        scans[0]([a, b, c], a.id)
        if reason == "cancel" { switcher.cancel() }
        if reason == "expired" { time += 1 }
        if reason == "externalFocus" { tracker.updateFocus(windowID: c.id, pid: c.pid) }
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        let changed = reason == "silentFocus" || reason == "externalFocus"
        scans[1]([a, reason == "newOwner" ? window(2, pid: 300) : b, c], changed ? c.id : a.id)
        #expect(activated == (changed ? [2, 1] : [2, 2]))
    }

    @Test("The second quick tap accepts the first activation arriving late", arguments: [100, 200] as [pid_t])
    func lateFirstActivation(otherPID: pid_t) {
        let switcher = makeSwitcher()
        let a = window(1)
        let b = window(2, pid: otherPID)
        tracker.updateFocus(windowID: a.id, pid: a.pid)
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        scans[0]([a, b], a.id)

        time += 0.06
        switcher.begin(mode: .allApps, frontmostPID: b.pid)
        switcher.confirm()
        tracker.updateFocus(windowID: b.id, pid: b.pid)
        scans[1]([b, a], b.id)
        #expect(activated == [2, 1])
        #expect(showCount == 0)
    }

    @Test("A delayed app change can finish after the second tap began on the old app")
    func lateAppChange() {
        let switcher = makeSwitcher()
        let a = window(1)
        let b = window(2, pid: 200)
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        scans[0]([a, b], a.id)
        switcher.begin(mode: .allApps, frontmostPID: a.pid)
        switcher.confirm()
        activePID = b.pid
        tracker.updateFocus(windowID: b.id, pid: b.pid)
        scans[1]([b, a], a.id)
        #expect(activated == [2, 1])
    }

    @Test("An AX-only transition to the previous target is expected, an unrelated one is not",
          arguments: [2, 3] as [CGWindowID])
    func lateAXTransition(to id: CGWindowID) {
        let switcher = makeSwitcher()
        let list = [window(1), window(2), window(3)]
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        switcher.confirm()
        scans[0](list, 1)
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        switcher.confirm()
        focusChangedDuringScan = true
        scans[1](list, id)
        #expect(activated == (id == 2 ? [2, 1] : [2]))
    }

    @Test("An expected activation never excuses a different window, PID or expired notification",
          arguments: ["sibling", "reused", "expired", "intervening"])
    func unrelatedFocus(scenario: String) {
        let switcher = makeSwitcher()
        let list = [window(1), window(2), window(3)]
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        scans[0](list, 1)
        if scenario == "expired" { time += 1 }
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        if scenario == "intervening" { tracker.updateFocus(windowID: 3, pid: 100) }
        let id: CGWindowID = scenario == "sibling" ? 3 : 2
        tracker.updateFocus(windowID: id, pid: scenario == "reused" ? 200 : 100)
        scans[1](list, id)
        #expect(activated == [2])
    }

    @Test("A stable scan refreshes stale focus history and switches on the first shortcut",
          arguments: [true, false])
    func focusChangedBeforeShortcut(quick: Bool) {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 1, pid: 100)
        // The app silently focused 2 before the shortcut. Both AX reads agree on 2.
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        if quick { switcher.confirm() }
        time += 0.14
        scans[0]([window(2), window(3), window(1)], 2)
        #expect(tracker.sortedWindows().map(\.id) == [2, 1, 3])
        if !quick {
            #expect(selectedWindow?.id == 1)
            switcher.confirm()
        }
        #expect(activated == [1])
        #expect(showCount == (quick ? 0 : 1))
    }

    @Test("Holding Option+Q keeps the original app and honors the selection across focus changes",
          arguments: [true, false])
    func appChangeWhileHeld(beforeScan: Bool) {
        let switcher = makeSwitcher()
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        if beforeScan { activePID = 200 }
        focusChangedDuringScan = beforeScan
        scans[0]([window(1), window(2), window(3, pid: 200)], 1)
        #expect(visible.map(\.id) == [1, 2])
        #expect(selectedWindow?.id == 2)
        activePID = 200
        tracker.updateFocus(windowID: 3, pid: 200)
        switcher.confirm()
        #expect(activated == [2])
        #expect(visible.isEmpty)
    }

    @Test("Holding Option+Tab can present a list even when the active PID is unavailable")
    func heldWithUnknownOrigin() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: nil)
        scans[0]([window(1), window(2)], nil)
        #expect(showCount == 1)
        switcher.confirm()
        #expect(activated == [2])
    }

    @Test("An explicit keyboard or mouse choice survives later focus changes and the quick-tap cutoff",
          arguments: [true, false])
    func explicitSelection(mouse: Bool) throws {
        var prepared: WindowActivation?
        let switcher = WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                                      now: { self.time }, currentPID: { self.activePID }) { _, request in
            prepared = request
        }
        switcher.begin(mode: .allApps, frontmostPID: 100)
        scans[0]([window(1), window(2)], 1)
        if mouse { switcher.select(selectedWindow) } else { switcher.confirm() }
        let request = try #require(prepared)
        time += 1
        activePID = 300
        tracker.updateFocus(windowID: 3, pid: 300)
        #expect(request.authorize())
        switcher.cancel()
        #expect(!request.authorize())
    }

    @Test("An unknown frontmost app cannot authorize an automatic switch")
    func unknownFrontmostApp() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: nil)
        switcher.confirm()
        scans[0]([window(1), window(2, pid: 200)], nil)
        #expect(activated.isEmpty)
    }

    @Test("PID resolution counts toward the quick-release deadline")
    func slowPIDResolution() {
        let switcher = WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                                      now: { self.time }, currentPID: {
            self.time += 0.5
            return self.activePID
        }) { window, _ in self.activated.append(window.id) }
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        time += 0.05
        scans[0]([window(1), window(2)], 1)
        #expect(activated.isEmpty)
        #expect(tracker.sortedWindows().isEmpty)
    }

    @Test("Background AX work loses authorization on expiry, cancellation, a newer tap or external focus",
          arguments: ["timeout", "cancel", "new", "app", "window"])
    func pendingActivation(reason: String) throws {
        var prepared: WindowActivation?
        let switcher = WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                                      now: { self.time }, currentPID: { self.activePID }) { _, request in
            prepared = request
        }
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        time += 0.2
        scans[0]([window(1), window(2, pid: 200)], 1)
        let request = try #require(prepared)
        switch reason {
        case "timeout": time += 0.2
        case "cancel": switcher.cancel()
        case "new": switcher.begin(mode: .allApps, frontmostPID: 100)
        case "app": activePID = 300
        default: tracker.updateFocus(windowID: 4, pid: 100)
        }
        #expect(!request.authorize())
    }

    @Test("An AX action can focus its own target but cannot authorize further actions after expiration")
    func recheckActivation() throws {
        var prepared: WindowActivation?
        let switcher = WindowSwitcher(panel: self, tracker: tracker, enumerator: self,
                                      now: { self.time }, currentPID: { self.activePID }) { _, request in
            prepared = request
        }
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        scans[0]([window(1), window(2, pid: 200)], 1)
        let request = try #require(prepared)
        #expect(request.authorize())
        activePID = 200
        tracker.updateFocus(windowID: 2, pid: 200)
        #expect(request.authorize())
        time += 0.5
        #expect(!request.authorize())
    }

    @Test("A delayed first focus event must agree with the unchanged frontmost app and the scan",
          arguments: [1, 3] as [CGWindowID])
    func delayedInitialFocus(reportedID: CGWindowID) {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 2, pid: 200)
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        tracker.updateFocus(windowID: reportedID, pid: 100)
        scans[0]([window(1), window(2, pid: 200), window(3)], 1)
        #expect(activated == (reportedID == 1 ? [2] : []))
    }

    @Test("Holding the shortcut shows the queued selection and release uses the latest highlight")
    func releaseAfterScan() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.cycle(forward: true)
        scans[0]([window(1), window(2), window(3)], 1)
        #expect(selectedWindow?.id == 3)
        #expect(activated.isEmpty)

        switcher.cycle(forward: false)
        switcher.confirm()
        #expect(activated == [2])
        #expect(visible.isEmpty)
    }

    @Test("A quick release honors reverse cycling across the start of the list")
    func quickReverseCycle() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.cycle(forward: false)
        switcher.cycle(forward: false)
        switcher.confirm()
        scans[0]([window(1), window(2), window(3)], 1)
        #expect(activated == [3])
        #expect(showCount == 0)
    }

    @Test("Escape during a scan suppresses both presentation and activation")
    func cancelBeforeScan() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.cancel()
        #expect(cancellationCount == 1)
        scans[0]([window(1), window(2)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
        #expect(tracker.sortedWindows().isEmpty)
    }

    @Test("Rapid taps before any scan completes still toggle between the two most recent windows",
          arguments: [2, 3, 4])
    func overlappingScans(taps: Int) {
        let switcher = makeSwitcher()
        for _ in 0..<taps {
            switcher.begin(mode: .allApps, frontmostPID: 100)
            switcher.confirm()
            time += 0.03
        }
        for scan in scans.reversed() {
            scan([window(1), window(2, pid: 200), window(3)], 1)
        }
        // No raise was started, so an even number of taps needs no AX work.
        #expect(activated == (taps.isMultiple(of: 2) ? [] : [2]))
        #expect(showCount == 0)
    }

    @Test("An earlier scan cannot consume a held shortcut or one after expiry or a focus change",
          arguments: ["held", "expired", "app", "window"])
    func independentScans(reason: String) {
        let switcher = makeSwitcher()
        tracker.updateFocus(windowID: 1, pid: 100)
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        if reason == "expired" { time += 1 }
        if reason == "window" { tracker.updateFocus(windowID: 3, pid: 100) }
        let pid: pid_t = reason == "app" ? 200 : 100
        let focused: CGWindowID = reason == "app" ? 2 : reason == "window" ? 3 : 1
        switcher.begin(mode: .allApps, frontmostPID: pid)
        if reason != "held" { switcher.confirm() }
        for scan in scans { scan([window(1), window(2, pid: 200), window(3)], focused) }
        if reason == "held" {
            #expect(selectedWindow?.id == 2)
            switcher.confirm()
        }
        #expect(activated == (focused == 1 ? [2] : [1]))
    }

    @Test("An older scan cannot activate a window or consume a newer current-app request")
    func supersededScan() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        switcher.begin(mode: .currentApp, frontmostPID: 100)
        #expect(cancellationCount == 1)
        scans[0]([window(1), window(2, pid: 200)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)

        switcher.confirm()
        scans[1]([window(1), window(2, pid: 200), window(3)], 1)
        #expect(activated == [3])
        #expect(showCount == 0)
    }

    @Test("Empty and single-window scans finish without leaving the panel open")
    func shortLists() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        scans[0]([], nil)
        #expect(activated.isEmpty)

        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        scans[1]([window(1)], 1)
        #expect(activated == [1])
        #expect(showCount == 0)
    }
}
