import AppKit
import Testing
@testable import OptionTab

struct NotificationBadgeTests {
    private func window(
        _ id: CGWindowID, pid: pid_t = 101, name: String = "Chat",
        title: String = "Inbox", minimized: Bool = false
    ) -> WindowItem {
        WindowItem(id: id, pid: pid, appName: name, title: title, bounds: .zero,
                   isMinimized: minimized, appIcon: nil, lastFocusTime: 0)
    }

    @Test("Absent, blank, and zero labels leave the icon clear")
    func noActivity() {
        #expect(NotificationBadge(statusLabel: nil) == nil)
        for label in ["", "  ", "0", "00", "0 unread messages"] {
            #expect(NotificationBadge(statusLabel: label) == nil)
        }
    }

    @Test("Badge numbers accept grouping, localized digits and app-supplied plus signs")
    func numericLabels() {
        #expect(NotificationBadge(statusLabel: " 3 ") == .count("3"))
        #expect(NotificationBadge(statusLabel: "99+") == .count("99+"))
        #expect(NotificationBadge(statusLabel: "12 unread messages") == .count("12"))
        #expect(NotificationBadge(statusLabel: "1,234") == .count("1234"))
        #expect(NotificationBadge(statusLabel: "٤٢") == .count("42"))
    }

    @Test("Counts above 99 display as 99+ while retaining the original count")
    func cappedCount() {
        #expect(NotificationBadge(statusLabel: "99")?.displayText == "99")
        #expect(NotificationBadge(statusLabel: "10+")?.displayText == "10+")
        for label in ["99+", "100", "100+", "٩٩٩", "9999", "10000", "12,345"] {
            #expect(NotificationBadge(statusLabel: label)?.displayText == "99+")
        }
        #expect(NotificationBadge(statusLabel: "12,345") == .count("12345"))
    }

    @Test("Nonnumeric activity has a dot without an invented count")
    func unknownCounts() {
        #expect(NotificationBadge(statusLabel: "•") == .dot)
        #expect(NotificationBadge(statusLabel: "New activity") == .dot)
        #expect(NotificationBadge.dot.displayText == nil)
    }

    @Test("App badges use the bundle identifier and apply to every window of that app")
    func appBadge() {
        let snapshot = DockBadges(byBundleID: ["example.chat": .count("7")])
        let windows = [window(1), window(2, minimized: true), window(3, pid: 102)]
        let badges = snapshot.resolve(for: windows) { $0 == 101 ? "example.chat" : "example.other" }
        #expect(badges == [1: .count("7"), 2: .count("7")])
    }

    @Test("Names can identify an app only when the match is unambiguous")
    func nameFallback() {
        let snapshot = DockBadges(byAppName: ["Chat": .dot])
        let windows = [window(1), window(2)]
        #expect(snapshot.resolve(for: windows) { _ in nil } == [1: .dot, 2: .dot])
        #expect(snapshot.resolve(for: windows + [window(3, pid: 102)]) { _ in nil }.isEmpty)
    }

    @Test("A minimized window's own badge wins without changing sibling windows")
    func minimizedWindowOverride() {
        let snapshot = DockBadges(byBundleID: ["example.chat": .count("7")],
                                  byMinimizedTitle: ["Inbox": .count("2")])
        let windows = [window(1), window(2, minimized: true), window(3, title: "Other", minimized: true)]
        let badges = snapshot.resolve(for: windows) { _ in "example.chat" }
        #expect(badges == [1: .count("7"), 2: .count("2"), 3: .count("7")])
    }

    @Test("Duplicate minimized titles never assign activity to the wrong window")
    func ambiguousWindow() {
        let snapshot = DockBadges(byMinimizedTitle: ["Inbox": .count("1")])
        let windows = [window(1, minimized: true), window(2, pid: 102, minimized: true)]
        #expect(snapshot.resolve(for: windows) { _ in nil }.isEmpty)
    }

    @MainActor
    @Test("The badge fits the icon without taking mouse clicks")
    func badgeLayout() {
        let badge = NotificationBadgeView(.count("5"))
        #expect(badge.intrinsicContentSize == NSSize(width: 16, height: 16))
        badge.setFrameSize(badge.intrinsicContentSize)
        #expect(badge.hitTest(NSPoint(x: 8, y: 8)) == nil)
        #expect(NotificationBadgeView(.count("100")).intrinsicContentSize.width <= 36)
        #expect(NotificationBadgeView(.dot).intrinsicContentSize == NSSize(width: 8, height: 8))
    }
}
