import ApplicationServices
import Foundation

/// Bound AX work both per element and across an entire operation.
struct AXScanBudget {
    private let deadline: TimeInterval

    private let perCall: TimeInterval

    init(seconds: TimeInterval, start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.init(deadline: start + seconds, perCall: 0.05)
    }

    private init(deadline: TimeInterval, perCall: TimeInterval) {
        self.deadline = deadline
        self.perCall = perCall
    }

    /// Give the selected app longer than an enumeration query. Reserve time
    /// for app activation on a late tap and bound AX work on explicit choices.
    static func activation(deadline: TimeInterval, start: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Self {
        Self(deadline: min(start + 0.6, deadline - 0.025), perCall: 0.2)
    }

    /// Start at the click so a delayed worker cannot issue a stale close.
    static func close(start: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Self {
        Self(deadline: start + 0.6, perCall: 0.2)
    }

    func timeout(at time: TimeInterval) -> Float? {
        let remaining = deadline - time
        guard remaining > 0 else { return nil }
        return Float(min(remaining, perCall))
    }

    func prepare(_ element: AXUIElement) -> Bool {
        guard !Task.isCancelled, let timeout = timeout(at: ProcessInfo.processInfo.systemUptime) else { return false }
        return AXUIElementSetMessagingTimeout(element, timeout) == .success
    }
}
