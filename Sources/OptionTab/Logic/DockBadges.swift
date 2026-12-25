@preconcurrency import AppKit
@preconcurrency import ApplicationServices

/// A Dock tile can report a count, an activity indicator, or no badge at all.
enum NotificationBadge: Equatable, Sendable {
    case count(String)
    case dot

    init?(statusLabel: String?) {
        guard let label = statusLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else { return nil }

        // Only display digits and a possible plus. Never copy arbitrary status text.
        let pattern = /^(\d{1,3}(?:[.,\u{00a0}\u{202f}]\d{3})+|\d+)(\+)?(?:\s+[^\d]+)?$/
        guard let match = label.wholeMatch(of: pattern) else {
            self = .dot
            return
        }
        let digits = match.1.compactMap(\.wholeNumberValue).drop(while: { $0 == 0 })
        guard !digits.isEmpty else { return nil }
        self = .count(digits.map(String.init).joined() + (match.2 == nil ? "" : "+"))
    }

    var displayText: String? {
        guard case .count(let count) = self else { return nil }
        let digits = count.prefix(while: \.isNumber)
        return digits.count > 2 ? "99+" : count
    }
}

/// Dock application badges belong to the app. Only a uniquely matched
/// minimized window tile can override the app badge for an individual window.
struct DockBadges: Sendable {
    var byBundleID: [String: NotificationBadge] = [:]
    var byAppName: [String: NotificationBadge] = [:]
    var byMinimizedTitle: [String: NotificationBadge] = [:]

    func resolve(
        for windows: [WindowItem],
        bundleID: (pid_t) -> String?
    ) -> [CGWindowID: NotificationBadge] {
        let apps = Dictionary(grouping: windows, by: \.pid)
        let names = Dictionary(grouping: windows, by: \.appName)
        let minimized = Dictionary(grouping: windows.filter(\.isMinimized), by: \.title)
        var result: [CGWindowID: NotificationBadge] = [:]
        for (pid, items) in apps {
            let appBadge = bundleID(pid).flatMap { byBundleID[$0] }
            for item in items {
                var badge = appBadge
                if badge == nil, names[item.appName]?.allSatisfy({ $0.pid == pid }) == true {
                    badge = byAppName[item.appName]
                }
                if item.isMinimized, !item.title.isEmpty, minimized[item.title]?.count == 1,
                   let specific = byMinimizedTitle[item.title] {
                    badge = specific
                }
                result[item.id] = badge
            }
        }
        return result
    }
}

protocol BadgeReading: Sendable {
    func badges(for windows: [WindowItem]) async -> [CGWindowID: NotificationBadge]
}

/// Read the Dock off the main thread, independently of the keyboard switching path.
actor DockBadgeReader: BadgeReading {
    func badges(for windows: [WindowItem]) -> [CGWindowID: NotificationBadge] {
        guard !Task.isCancelled, AccessibilityHelper.isAccessibilityGranted,
              let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                .first?.processIdentifier, pid > 0 else { return [:] }

        let dock = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(dock, 0.15)
        var snapshot = DockBadges()
        for list in children(of: dock) {
            for item in children(of: list) {
                if Task.isCancelled { return [:] }
                read(item, into: &snapshot)
            }
        }
        return snapshot.resolve(for: windows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success
        else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private func read(_ item: AXUIElement, into snapshot: inout DockBadges) {
        let attributes = [kAXSubroleAttribute, "AXStatusLabel", kAXTitleAttribute, kAXURLAttribute] as CFArray
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(item, attributes, [], &result) == .success,
              let values = result as? [Any], values.count == 4,
              let subrole = values[0] as? String,
              let badge = NotificationBadge(statusLabel: values[1] as? String) else { return }

        let title = values[2] as? String
        switch subrole {
        case kAXApplicationDockItemSubrole:
            let url = (values[3] as? URL) ?? (values[3] as? String).flatMap(URL.init(string:))
            if let url, url.isFileURL, let id = Bundle(url: url)?.bundleIdentifier {
                snapshot.byBundleID[id] = badge
            } else if let title, !title.isEmpty {
                snapshot.byAppName[title] = badge
            }
        case kAXMinimizedWindowDockItemSubrole:
            if let title, !title.isEmpty {
                snapshot.byMinimizedTitle[title] = badge
            }
        default:
            break
        }
    }
}
