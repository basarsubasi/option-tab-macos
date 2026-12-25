import AppKit
import CoreGraphics

struct WindowIdentity: Equatable, Sendable {
    let pid: pid_t
    let id: CGWindowID
}

/// Represents a single OS window that can appear in the switcher.
/// Marked Sendable for safe cross-actor transfer (e.g., background enumeration → main actor).
struct WindowItem: Identifiable, Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    let bounds: CGRect
    let isMinimized: Bool
    let appIcon: NSImage?
    var lastFocusTime: TimeInterval
    // A hash can stand in for a missing AX window ID in the panel, never for a close action.
    var hasNativeWindowID = true

    var identity: WindowIdentity { WindowIdentity(pid: pid, id: id) }

    static func == (lhs: WindowItem, rhs: WindowItem) -> Bool {
        lhs.id == rhs.id
    }
}