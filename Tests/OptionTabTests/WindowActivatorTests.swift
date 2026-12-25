import Testing
@testable import OptionTab

final class WindowActivatorTests {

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