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
                       now: { self.time }, currentPID: { self.activePID }) { window in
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

    var selectedWindow: WindowItem? { visible.isEmpty ? nil : visible[index] }

    func show(with windows: [WindowItem], selectedIndex: Int) {
        showCount += 1
        visible = windows
        index = selectedIndex
    }

    func cycleNext() { index = (index + 1) % visible.count }
    func cyclePrevious() { index = (index + visible.count - 1) % visible.count }
    func hide() { visible = [] }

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
        scans[0]([window(1), window(2)], 1)
        #expect(activated.isEmpty)
        #expect(showCount == 0)
        #expect(tracker.sortedWindows().isEmpty)
    }

    @Test("An older scan cannot activate a window or consume a newer current-app request")
    func supersededScan() {
        let switcher = makeSwitcher()
        switcher.begin(mode: .allApps, frontmostPID: 100)
        switcher.confirm()
        switcher.begin(mode: .currentApp, frontmostPID: 100)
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
