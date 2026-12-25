import AppKit
import Testing
@testable import OptionTab

@MainActor
struct WindowCloseButtonTests {
    private func wrapper() -> HoverWrapperView {
        let icon = HoverWrapperView(frame: NSRect(x: 0, y: 0, width: 72, height: 72))
        icon.windowItem = WindowItem(id: 1, pid: 100, appName: "Test", title: "", bounds: .zero,
                                     isMinimized: false, appIcon: nil, lastFocusTime: 0)
        icon.wantsLayer = true
        icon.closeButton.frame = NSRect(x: 6, y: 46, width: 20, height: 20)
        icon.addSubview(icon.closeButton)
        return icon
    }

    private func mouseEvent() throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 16, y: 56),
                                        modifierFlags: [], timestamp: 0, windowNumber: 0,
                                        context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
    }

    @Test("The close button becomes visible and clickable together without an opacity animation")
    func atomicHoverVisibility() throws {
        let icon = wrapper()
        let event = try mouseEvent()
        let button = icon.closeButton
        #expect(button.isHidden)
        #expect(icon.hitTest(event.locationInWindow) === icon)
        icon.mouseEntered(with: event)
        #expect(!button.isHidden)
        #expect(button.alphaValue == 1)
        #expect(button.layer?.animation(forKey: "opacity") == nil)
        #expect(icon.hitTest(event.locationInWindow) === button)
        icon.mouseExited(with: event)
        #expect(button.isHidden)
        #expect(icon.hitTest(event.locationInWindow) === icon)
    }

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
