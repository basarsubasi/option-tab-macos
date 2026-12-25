import AppKit
import Testing
@testable import OptionTab

@MainActor
struct WindowCloseButtonTests {
    @Test("An invisible close button passes clicks through to the icon before and after hover")
    func clickThroughWhenInvisible() {
        let icon = NSView(frame: NSRect(x: 0, y: 0, width: 72, height: 72))
        icon.wantsLayer = true
        let button = WindowCloseButton(frame: NSRect(x: 6, y: 46, width: 20, height: 20))
        icon.addSubview(button)
        let point = NSPoint(x: 16, y: 56)

        button.alphaValue = 0
        #expect(icon.hitTest(point) === icon)
        button.alphaValue = 1
        #expect(icon.hitTest(point) === button)
        button.alphaValue = 0
        #expect(icon.hitTest(point) === icon)
    }
}
