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

    private func makeSwitcher() -> WindowSwitcher {
        WindowSwitcher(panel: self, tracker: tracker, enumerator: self) { window in
            self.activated.append(window.id)
        }
    }

    private func window(_ id: CGWindowID, pid: pid_t = 100) -> WindowItem {
        WindowItem(id: id, pid: pid, appName: "Test", title: "", bounds: .zero,
                   isMinimized: false, appIcon: nil, lastFocusTime: 0)
    }

    func enumerate(frontmostPID: pid_t?, completion: @escaping @MainActor (WindowScan) -> Void) {
        scans.append { windows, focusedID in
            completion(WindowScan(windows: windows, focusedID: focusedID))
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
