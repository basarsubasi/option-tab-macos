import Testing
@testable import OptionTab

final class WindowActivatorTests {

    @Test("Targeted AX actions have longer timeouts than scans and reserve the app fallback")
    func activationTimeout() {
        let scan = AXScanBudget(seconds: 0.15, start: 1)
        let tap = AXScanBudget.activation(deadline: 1.35, start: 1)
        #expect(scan.timeout(at: 1) == 0.05)
        #expect(tap.timeout(at: 1) == 0.2)
        #expect(tap.timeout(at: 1.30) == 0.025)
        #expect(tap.timeout(at: 1.33) == nil)
        #expect(AXScanBudget.activation(deadline: 1.35, start: 1.34).timeout(at: 1.34) == nil)
    }

    @Test("A held selection limits AX work without expiring app activation")
    func explicitActivationTimeout() {
        let budget = AXScanBudget.activation(deadline: .infinity, start: 1)
        #expect(budget.timeout(at: 1.4) == 0.2)
        #expect(budget.timeout(at: 1.6) == nil)
    }

    @MainActor
    @Test("An unavailable AX window still allows activation unless the request was cancelled or expired",
          arguments: ["missing", "cancelled", "expired"])
    func appFallback(scenario: String) async {
        let request = WindowActivation(deadline: .infinity) { _ in scenario != "expired" }
        var appActivations = 0
        await request.run {
            // Lookup ended before any window action could be attempted.
            if scenario == "cancelled" { await request.cancel() }
        } activateApp: {
            appActivations += 1
        }.value
        #expect(appActivations == (scenario == "missing" ? 1 : 0))
    }

    @MainActor
    @Test("A failed restore, raise or focus action still reaches the app fallback while valid",
          arguments: [1, 2, 3])
    func fallbackAfterWindowAction(attempts: Int) async {
        var checks = 0
        let request = WindowActivation(deadline: .infinity) { _ in
            checks += 1
            return true
        }
        var appActivations = 0
        await request.run {
            for _ in 0..<attempts {
                guard await request.authorize() else { return }
            }
            // Simulate the last AX call timing out.
        } activateApp: {
            appActivations += 1
        }.value
        #expect(checks == attempts + 1)
        #expect(appActivations == 1)
    }

    @MainActor
    @Test("A timeout during AX work cannot bypass the final validity check")
    func fallbackAfterExpiry() async {
        let request = WindowActivation(deadline: .infinity) { started in !started }
        await request.run {
            _ = await request.authorize()
        } activateApp: {
            Issue.record("Expired switch brought an app forward")
        }.value
    }

    @Test("Closing requires an exact native ID and never falls back to the first window")
    func closeRequiresExactMatch() {
        var window = WindowItem(id: 42, pid: 100, appName: "Test", title: "", bounds: .zero,
                                isMinimized: false, appIcon: nil, lastFocusTime: 0)
        var pressed: [Int] = []
        func close(_ target: WindowItem, accepted: Bool = true) -> Bool {
            WindowActivator.close(target, among: [1, 2, 3], id: { [11, nil, 42][$0 - 1] }) {
                pressed.append($0)
                return accepted
            }
        }
        #expect(close(window))
        #expect(pressed == [3])
        #expect(!close(window, accepted: false))
        #expect(pressed == [3, 3])

        window.hasNativeWindowID = false
        #expect(!close(window))
        let missing = WindowItem(id: 77, pid: 100, appName: "Test", title: "", bounds: .zero,
                                 isMinimized: false, appIcon: nil, lastFocusTime: 0)
        #expect(!close(missing))
        #expect(pressed == [3, 3])
    }

    @Test("WindowItem equality is based on CGWindowID")
    func testWindowItemEquality() {
        let w1 = WindowItem(
            id: 42,
            pid: 1000,
            appName: "Safari",
            title: "Google",
            bounds: .zero,
            isMinimized: false,
            appIcon: nil,
            lastFocusTime: 100
        )
        let w2 = WindowItem(
            id: 42,
            pid: 2000,
            appName: "Terminal",
            title: "Different",
            bounds: .zero,
            isMinimized: true,
            appIcon: nil,
            lastFocusTime: 200
        )
        // Same CGWindowID means equal regardless of other fields
        #expect(w1 == w2)
    }

    @Test("WindowItem inequality for different IDs")
    func testWindowItemInequality() {
        let w1 = WindowItem(id: 1, pid: 1000, appName: "Safari", title: "", bounds: .zero, isMinimized: false, appIcon: nil, lastFocusTime: 0)
        let w2 = WindowItem(id: 2, pid: 1000, appName: "Safari", title: "", bounds: .zero, isMinimized: false, appIcon: nil, lastFocusTime: 0)
        #expect(w1 != w2)
    }

    @Test("WindowItem with different PIDs but same ID are equal")
    func testWindowItemSameIDDifferentPID() {
        let w1 = WindowItem(id: 99, pid: 1000, appName: "A", title: "", bounds: .zero, isMinimized: false, appIcon: nil, lastFocusTime: 0)
        let w2 = WindowItem(id: 99, pid: 2000, appName: "B", title: "", bounds: .zero, isMinimized: false, appIcon: nil, lastFocusTime: 0)
        #expect(w1 == w2)
    }
}