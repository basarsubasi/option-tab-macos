import Testing
import Foundation
import CoreGraphics
@testable import OptionTab

final class WindowFilterTests {

    private func makeWindowDict(
        windowID: CGWindowID,
        pid: pid_t = 1000,
        ownerName: String = "TestApp",
        title: String = "Test Window",
        layer: Int = 0,
        bounds: [String: CGFloat] = ["X": 0.0, "Y": 0.0, "Width": 800.0, "Height": 600.0]
    ) -> [String: Any] {
        return [
            kCGWindowNumber as String: windowID,
            kCGWindowOwnerPID as String: pid,
            kCGWindowOwnerName as String: ownerName,
            kCGWindowName as String: title,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: bounds,
        ]
    }

    private func makeWindowItem(
        id: CGWindowID,
        pid: pid_t = 1000,
        appName: String = "TestApp",
        title: String = "Test Window",
        isMinimized: Bool = false
    ) -> WindowItem {
        WindowItem(
            id: id,
            pid: pid,
            appName: appName,
            title: title,
            bounds: .zero,
            isMinimized: isMinimized,
            appIcon: nil,
            lastFocusTime: 0
        )
    }

    private struct App: Hashable {
        let id: String
        let pid: pid_t
    }

    @Test("A regular app with no workspace PID keeps its real window owner and order")
    func testMissingWorkspacePID() {
        let discord = App(id: "com.hnc.Discord", pid: -1)
        let other = App(id: "other", pid: 1000)
        let windows = [
            makeWindowDict(windowID: 1, pid: 2000, ownerName: "Discord"),
            makeWindowDict(windowID: 2, pid: 1000),
            makeWindowDict(windowID: 3, pid: 2000, ownerName: "Discord")
        ]
        let resolver = ApplicationPIDResolver<App>()
        let apps = WindowEnumerator.resolvedApplications([discord, other]) { app in
            resolver.resolve(app, reportedPID: app.pid, candidates: [1000, 2000]) {
                $0 == 2000 ? discord : other
            }
        }
        #expect(apps.map(\.pid) == [2000, 1000])
        let result = WindowFilter.filterOnScreenWindows(from: windows, ownPID: 9999, validPIDs: Set(apps.map(\.pid)))
        #expect(result.map(\.id) == [1, 2, 3])
        #expect(result.map(\.pid) == [2000, 1000, 2000])
        #expect(WindowEnumerator.focusedID(in: result, frontmostPID: apps.first?.pid, reportedID: 3) == 3)
        #expect(WindowEnumerator.focusedID(in: result, frontmostPID: apps.first?.pid, reportedID: nil) == 1)
    }

    @Test("Unrelated helpers and missing owners stay excluded even with the same window owner name")
    func testUnverifiedOwnerIsRejected() {
        let resolver = ApplicationPIDResolver<App>()
        let app = App(id: "com.hnc.Discord", pid: -1)
        let pid = resolver.resolve(app, reportedPID: app.pid, candidates: [-1, 0, 2000, 3000]) { pid in
            #expect(pid > 0)
            return pid == 2000 ? App(id: "com.hnc.Discord.helper", pid: -1) : nil
        }
        #expect(pid == nil)
    }

    @Test("Known regular app PIDs need no extra owner lookups")
    func testKnownWorkspacePIDs() {
        let resolver = ApplicationPIDResolver<App>()
        let app = App(id: "regular", pid: 1000)
        let result = resolver.resolve(app, reportedPID: app.pid, candidates: [2000]) { _ in
            Issue.record("Unexpected owner lookup")
            return nil
        }
        #expect(result == 1000)
    }

    @Test("A verified owner survives minimizing all windows and is forgotten on termination")
    func testMinimizedOwner() {
        let resolver = ApplicationPIDResolver<App>()
        let app = App(id: "com.hnc.Discord", pid: -1)
        let pid = resolver.resolve(app, reportedPID: -1, candidates: [2000]) { _ in app }
        #expect(pid == 2000)
        let minimized = WindowEnumerator.resolvedApplications([app]) { item in
            resolver.resolve(item, reportedPID: -1, candidates: []) { _ in app }
        }
        #expect(minimized.map(\.pid) == [2000])
        #expect(resolver.forget(app) == 2000)
        #expect(resolver.resolve(app, reportedPID: -1, candidates: []) { _ in app } == nil)
    }

    @Test("A cached PID reused by another application must be re-resolved")
    func testReusedPID() {
        let resolver = ApplicationPIDResolver<App>()
        let app = App(id: "com.hnc.Discord", pid: -1)
        let other = App(id: "another", pid: 2000)
        _ = resolver.resolve(app, reportedPID: -1, candidates: [2000]) { _ in app }
        let updated = resolver.resolve(app, reportedPID: -1, candidates: [2000, 3000]) {
            $0 == 3000 ? app : other
        }
        #expect(updated == 3000)
        #expect(resolver.forget(app) == 3000)
    }

    @Test("A frozen AX element cannot consume the entire scan budget")
    func testAXScanBudget() {
        let budget = AXScanBudget(seconds: 0.15, start: 10)
        #expect(budget.timeout(at: 10) == 0.05)
        #expect(budget.timeout(at: 10.14) == 0.01)
        #expect(budget.timeout(at: 10.15) == nil)
        #expect(budget.timeout(at: 11) == nil)
    }

    @Test("Stalled apps cannot starve the current app or later responsive apps")
    func minimizedScanSharesTime() {
        let apps = (1...6).map { (app: $0, pid: pid_t($0)) }
        var clock = 0.0
        var queried: [Int] = []
        let result = WindowEnumerator.enumerateMinimized(apps, frontmostPID: 6, now: { clock }) { app, pid, budget in
            queried.append(app)
            guard let timeout = budget.timeout(at: clock) else {
                Issue.record("No time reserved for app \(app)")
                return []
            }
            if app <= 4 {
                clock += Double(timeout)
                return []
            }
            clock += 0.001
            return [makeWindowItem(id: CGWindowID(app), pid: pid, isMinimized: true)]
        }
        #expect(queried == [6, 1, 2, 3, 4, 5])
        #expect(result.map(\.id) == [5, 6])
        #expect(clock < 0.15)
    }

    @Test("A minimized scan stops at the overall deadline even when an AX call overruns")
    func minimizedScanDeadline() {
        var clock = 0.0
        var queried: [Int] = []
        let apps = [(app: 1, pid: pid_t(100)), (app: 2, pid: pid_t(200))]
        _ = WindowEnumerator.enumerateMinimized(apps, frontmostPID: nil, now: { clock }) { app, _, _ in
            queried.append(app)
            clock += 0.16
            return []
        }
        #expect(queried == [1])
    }

    // MARK: - filterOnScreenWindows tests

    @Test("WindowFilter excludes windows with layer != 0")
    func testFilterExcludesNonZeroLayer() {
        let layer1 = makeWindowDict(windowID: 1, layer: 1)
        let layer0 = makeWindowDict(windowID: 2, layer: 0)

        let result = WindowFilter.filterOnScreenWindows(from: [layer1, layer0], ownPID: 9999)
        #expect(result.count == 1)
        #expect(result[0].id == 2)
    }

    @Test("WindowFilter excludes own app windows")
    func testFilterExcludesOwnApp() {
        let ownPID: pid_t = 12345
        let ownWindow = makeWindowDict(windowID: 1, pid: ownPID)
        let otherWindow = makeWindowDict(windowID: 2, pid: 1000)

        let result = WindowFilter.filterOnScreenWindows(from: [ownWindow, otherWindow], ownPID: ownPID)
        #expect(result.count == 1)
        #expect(result[0].pid == 1000)
    }

    @Test("WindowFilter excludes Dock and Window Server")
    func testFilterExcludesDockAndWindowServer() {
        let dockWindow = makeWindowDict(windowID: 1, ownerName: "Dock")
        let windowServerWindow = makeWindowDict(windowID: 2, ownerName: "Window Server")
        let normalWindow = makeWindowDict(windowID: 3, ownerName: "Safari")

        let result = WindowFilter.filterOnScreenWindows(from: [dockWindow, windowServerWindow, normalWindow], ownPID: 9999)
        #expect(result.count == 1)
        #expect(result[0].appName == "Safari")
    }

    @Test("WindowFilter passes valid windows through")
    func testFilterPassesValidWindows() {
        let w1 = makeWindowDict(windowID: 1, ownerName: "Safari")
        let w2 = makeWindowDict(windowID: 2, ownerName: "Terminal")

        let result = WindowFilter.filterOnScreenWindows(from: [w1, w2], ownPID: 9999)
        #expect(result.count == 2)
    }

    // MARK: - mergeMinimizedWindows tests

    @Test("mergeMinimizedWindows deduplicates by CGWindowID")
    func testMergeDeduplicates() {
        let onScreen = [
            makeWindowItem(id: 1, isMinimized: false),
            makeWindowItem(id: 2, isMinimized: false),
        ]
        let minimized = [
            makeWindowItem(id: 2, isMinimized: true),  // duplicate ID
            makeWindowItem(id: 3, isMinimized: true),
        ]

        let result = WindowFilter.mergeMinimizedWindows(onScreen: onScreen, minimized: minimized)
        #expect(result.count == 3)  // 2 on-screen + 1 unique minimized
        #expect(result.filter { $0.isMinimized }.count == 1)
    }

    @Test("mergeMinimizedWindows adds all minimized when no overlap")
    func testMergeNoOverlap() {
        let onScreen = [
            makeWindowItem(id: 1, isMinimized: false),
        ]
        let minimized = [
            makeWindowItem(id: 2, isMinimized: true),
            makeWindowItem(id: 3, isMinimized: true),
        ]

        let result = WindowFilter.mergeMinimizedWindows(onScreen: onScreen, minimized: minimized)
        #expect(result.count == 3)
    }

    // MARK: - filterForCurrentSpace tests

    @Test("filterForCurrentSpace includes minimized when Accessibility granted")
    func testFilterIncludesMinimizedWithAccessibility() {
        let windows = [
            makeWindowItem(id: 1, isMinimized: false),
            makeWindowItem(id: 2, isMinimized: true),
        ]

        let result = WindowFilter.filterForCurrentSpace(windows: windows, accessibilityGranted: true)
        #expect(result.count == 2)
    }

    @Test("filterForCurrentSpace excludes minimized when Accessibility not granted")
    func testFilterExcludesMinimizedWithoutAccessibility() {
        let windows = [
            makeWindowItem(id: 1, isMinimized: false),
            makeWindowItem(id: 2, isMinimized: true),
        ]

        let result = WindowFilter.filterForCurrentSpace(windows: windows, accessibilityGranted: false)
        #expect(result.count == 1)
        #expect(result[0].isMinimized == false)
    }
}