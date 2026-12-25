import ApplicationServices
import Foundation

/// Limit both a single unresponsive AX element and the total time spent
/// starting optional queries. AX timeouts apply to each element individually.
struct AXScanBudget {
    private let deadline: TimeInterval

    init(deadline: TimeInterval) {
        self.deadline = deadline
    }

    init(seconds: TimeInterval, start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        deadline = start + seconds
    }

    func timeout(at time: TimeInterval) -> Float? {
        let remaining = deadline - time
        guard remaining > 0 else { return nil }
        return Float(min(remaining, 0.05))
    }

    func prepare(_ element: AXUIElement) -> Bool {
        guard !Task.isCancelled, let timeout = timeout(at: ProcessInfo.processInfo.systemUptime) else { return false }
        return AXUIElementSetMessagingTimeout(element, timeout) == .success
    }
}
