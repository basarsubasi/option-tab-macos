import Testing
import Foundation
import CoreGraphics
@testable import OptionTab

final class MRUTrackerTests {

    private func makeWindow(id: CGWindowID, pid: pid_t = 1000, lastFocusTime: TimeInterval = 0) -> WindowItem {
        WindowItem(
            id: id,
            pid: pid,
            appName: "TestApp",
            title: "Window \(id)",
            bounds: .zero,
            isMinimized: false,
            appIcon: nil,
            lastFocusTime: lastFocusTime
        )
    }

    @Test("MRUTracker sortedWindows returns windows sorted by lastFocusTime descending")
    func testSortedByFocusTime() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)
        let w2 = makeWindow(id: 2, lastFocusTime: 300)
        let w3 = makeWindow(id: 3, lastFocusTime: 200)

        tracker.replaceAll([w1, w2, w3])

        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id) == [2, 3, 1])
    }

    @Test("MRUTracker updateFocus(windowID:) promotes window to top")
    func testUpdateFocusByID() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)
        let w2 = makeWindow(id: 2, lastFocusTime: 200)
        let w3 = makeWindow(id: 3, lastFocusTime: 300)

        tracker.replaceAll([w1, w2, w3])

        // Focus w1 — it should become most recent
        tracker.updateFocus(windowID: 1)

        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id) == [1, 3, 2])
    }

    @Test("MRUTracker updateFocus(window:) adds new window to top")
    func testUpdateFocusNewWindow() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)

        tracker.replaceAll([w1])

        let w2 = makeWindow(id: 2, lastFocusTime: 0)
        tracker.updateFocus(window: w2)

        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id) == [2, 1])
    }

    @Test("MRUTracker removeWindow removes specific window")
    func testRemoveWindow() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)
        let w2 = makeWindow(id: 2, lastFocusTime: 200)

        tracker.replaceAll([w1, w2])
        tracker.removeWindow(windowID: 1)

        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id) == [2])
    }

    @Test("MRUTracker removeWindows(for:) removes all windows of a given app")
    func testRemoveWindowsForPID() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, pid: 1000, lastFocusTime: 100)
        let w2 = makeWindow(id: 2, pid: 1000, lastFocusTime: 200)
        let w3 = makeWindow(id: 3, pid: 2000, lastFocusTime: 300)

        tracker.replaceAll([w1, w2, w3])
        tracker.removeWindows(for: 1000)

        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id) == [3])
    }

    @Test("MRUTracker addWindow does not duplicate existing window")
    func testAddWindowNoDuplicate() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)

        tracker.replaceAll([w1])
        tracker.addWindow(w1)  // should not duplicate

        let sorted = tracker.sortedWindows()
        #expect(sorted.count == 1)
    }

    @Test("MRUTracker second-most-recent window is at index 1")
    func testSecondMostRecent() {
        let tracker = MRUTracker()
        let w1 = makeWindow(id: 1, lastFocusTime: 100)
        let w2 = makeWindow(id: 2, lastFocusTime: 200)
        let w3 = makeWindow(id: 3, lastFocusTime: 300)

        tracker.replaceAll([w1, w2, w3])

        let sorted = tracker.sortedWindows()
        // Index 0 = most recent (currently focused), index 1 = switcher start
        #expect(sorted.prefix(2).map(\.id) == [3, 2])
    }

    @Test("MRUTracker empty list returns empty")
    func testEmptyList() {
        let tracker = MRUTracker()
        let sorted = tracker.sortedWindows()
        #expect(sorted.isEmpty)
    }

    @Test("A cold start preserves front-to-back order for windows with no history")
    func testInitialOrder() {
        let tracker = MRUTracker()
        let live = [4, 2, 3, 1].map { makeWindow(id: $0) }
        let sorted = tracker.reconcile(live, focusedWindowID: 3)
        #expect(sorted.map(\.id) == [3, 4, 2, 1])
    }

    @Test("Focus before the first scan outranks sibling windows raised with an app")
    func testFocusBeforeEnumeration() {
        let tracker = MRUTracker()
        let first = makeWindow(id: 1)
        let sibling = makeWindow(id: 2)
        let other = makeWindow(id: 3, pid: 2000)
        tracker.updateFocus(windowID: other.id, pid: other.pid)
        tracker.updateFocus(windowID: first.id, pid: first.pid)

        let sorted = tracker.reconcile([first, sibling, other], focusedWindowID: first.id)
        #expect(sorted.map(\.id) == [1, 3, 2])

        // Repeated switches should alternate between the two most recent windows.
        let back = tracker.reconcile([other, first, sibling], focusedWindowID: other.id)
        #expect(back.map(\.id) == [3, 1, 2])
        let again = tracker.reconcile([first, sibling, other], focusedWindowID: first.id)
        #expect(again.map(\.id) == [1, 3, 2])
    }

    @Test("Fresh titles and minimized state keep the window's previous rank")
    func testRefreshMetadata() {
        let tracker = MRUTracker()
        let first = makeWindow(id: 1)
        let second = makeWindow(id: 2)
        let third = makeWindow(id: 3)
        _ = tracker.reconcile([second, first, third], focusedWindowID: 2)
        let minimized = WindowItem(id: 2, pid: second.pid, appName: second.appName,
                                   title: "Renamed", bounds: .zero, isMinimized: true,
                                   appIcon: nil, lastFocusTime: 0)
        let sorted = tracker.reconcile([first, third, minimized], focusedWindowID: 1)
        #expect(sorted.map(\.id) == [1, 2, 3])
        #expect(sorted.dropFirst().first?.title == "Renamed")
        #expect(sorted.dropFirst().first?.isMinimized == true)
    }

    @Test("Closed windows and IDs reused by another process lose their history")
    func testPruneMissingAndReusedWindows() {
        let tracker = MRUTracker()
        let live = [1, 2, 3, 4].map { makeWindow(id: $0) }
        tracker.updateFocus(windowID: 2, pid: 1000)
        tracker.updateFocus(windowID: 3, pid: 1000)
        let reused = makeWindow(id: 3, pid: 2000)
        let sorted = tracker.reconcile([live[0], live[3], reused], focusedWindowID: 1,
                                       allWindowOwners: [1: 1000, 3: 2000, 4: 1000])
        #expect(sorted.map(\.id) == [1, 4, 3])
        let next = tracker.reconcile([live[0], live[3], live[1]], focusedWindowID: 1)
        #expect(next.map(\.id) == [1, 4, 2])
    }

    @Test("Other Spaces and hidden apps retain their order without appearing in the panel")
    func testPartialScansPreserveHistory() {
        let tracker = MRUTracker()
        let original = [1, 2, 3].map { makeWindow(id: $0) }
        let other = makeWindow(id: 4, pid: 2000)
        let owners: [CGWindowID: pid_t] = [1: 1000, 2: 1000, 3: 1000, 4: 2000]
        tracker.updateFocus(windowID: 3, pid: 1000)
        let initial = tracker.reconcile(original, focusedWindowID: 1, allWindowOwners: owners)
        #expect(initial.map(\.id) == [1, 3, 2])
        let away = tracker.reconcile([other], focusedWindowID: 4, allWindowOwners: owners)
        #expect(away.map(\.id) == [4])
        let back = tracker.reconcile(original, focusedWindowID: 1, allWindowOwners: owners)
        #expect(back.map(\.id) == [1, 3, 2])
    }

    @Test("A failed inventory cannot erase history, but a new off-screen owner invalidates it")
    func testUnavailableInventoryAndOffscreenReuse() {
        let tracker = MRUTracker()
        let live = [1, 2, 3].map { makeWindow(id: $0) }
        tracker.updateFocus(windowID: 3, pid: 1000)
        _ = tracker.reconcile([], focusedWindowID: nil)
        #expect(tracker.reconcile(live, focusedWindowID: 1).map(\.id) == [1, 3, 2])
        _ = tracker.reconcile([], focusedWindowID: nil, allWindowOwners: [1: 1000, 2: 1000, 3: 2000])
        #expect(tracker.reconcile(live, focusedWindowID: 1).map(\.id) == [1, 2, 3])
    }

    @Test("A duplicate focus notification cannot block a stable scan from correcting stale history")
    func duplicateDuringStaleScan() {
        let tracker = MRUTracker()
        let live = [1, 2, 3].map { makeWindow(id: $0) }
        tracker.updateFocus(windowID: 1, pid: 1000)
        let start = tracker.focusSnapshot
        tracker.updateFocus(windowID: 1, pid: 1000)
        let sorted = tracker.reconcile(live, focusedWindowID: 2, since: start)
        #expect(sorted.map(\.id) == [2, 1, 3])
        #expect(tracker.focusSnapshot.window == live[1].identity)
    }

    @Test("Focus changes during a scan take precedence over its older snapshot")
    func testFocusDuringEnumeration() {
        let tracker = MRUTracker()
        let live = [1, 2, 3].map { makeWindow(id: $0) }
        let start = tracker.focusSnapshot
        tracker.updateFocus(windowID: 3, pid: 1000)
        let sorted = tracker.reconcile(live, focusedWindowID: 1, since: start)
        #expect(sorted.map(\.id) == [3, 1, 2])

        let secondStart = tracker.focusSnapshot
        tracker.updateFocus(windowID: 4, pid: 1000)
        _ = tracker.reconcile(live, focusedWindowID: 3, allWindowOwners: [1: 1000, 2: 1000, 3: 1000],
                              since: secondStart)
        let next = tracker.reconcile(live + [makeWindow(id: 4)], focusedWindowID: nil)
        #expect(next.map(\.id) == [4, 3, 1, 2])
    }

    @Test("Concurrent additions, focus changes, reads and removals do not lose updates")
    func testConcurrentMutations() {
        let tracker = MRUTracker()
        let windows = (1...128).map { makeWindow(id: CGWindowID($0)) }
        DispatchQueue.concurrentPerform(iterations: windows.count) { i in
            let window = windows[i]
            tracker.addWindow(window)
            tracker.updateFocus(windowID: window.id)
            _ = tracker.sortedWindows()
            if window.id.isMultiple(of: 2) {
                tracker.removeWindow(windowID: window.id)
            }
        }
        let sorted = tracker.sortedWindows()
        #expect(sorted.map(\.id).sorted() == windows.map(\.id).filter { !$0.isMultiple(of: 2) })
        #expect(sorted.allSatisfy { $0.lastFocusTime > 0 })
        #expect(zip(sorted, sorted.dropFirst()).allSatisfy { $0.lastFocusTime > $1.lastFocusTime })
    }
}
