import AppKit

@MainActor
enum IconBadgeStyle {
    static let diameter: CGFloat = 16
    static let inset: CGFloat = 8
    static let red = NSColor(srgbRed: 0.86, green: 0.10, blue: 0.16, alpha: 1)

    static func applyShadow(to view: NSView) {
        view.wantsLayer = true
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowRadius = 1.25
        view.layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        view.layer?.shadowOpacity = 0.28
    }

    static func drawBackground(in rect: NSRect, pressed: Bool = false) {
        let radius = rect.height / 2
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        red.setFill()
        shape.fill()
        if pressed {
            NSColor.black.withAlphaComponent(0.2).setFill()
            shape.fill()
        }
    }
}

/// Keep the clickable area slightly larger than the visible circle.
@MainActor
final class WindowCloseButton: NSButton {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        setAccessibilityLabel("Close window")
        translatesAutoresizingMaskIntoConstraints = false
        IconBadgeStyle.applyShadow(to: self)
    }

    required init?(coder: NSCoder) { nil }

    override var alignmentRectInsets: NSEdgeInsets { .init(top: 0, left: 0, bottom: 0, right: 0) }

    override func draw(_ dirtyRect: NSRect) {
        let size: CGFloat = 14
        let circle = NSRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
        IconBadgeStyle.drawBackground(in: circle, pressed: isHighlighted)

        let mark = NSBezierPath()
        let cross = circle.insetBy(dx: 4.5, dy: 4.5)
        mark.move(to: NSPoint(x: cross.minX, y: cross.minY))
        mark.line(to: NSPoint(x: cross.maxX, y: cross.maxY))
        mark.move(to: NSPoint(x: cross.minX, y: cross.maxY))
        mark.line(to: NSPoint(x: cross.maxX, y: cross.minY))
        mark.lineWidth = 1.5
        mark.lineCapStyle = .round
        NSColor.white.setStroke()
        mark.stroke()
    }
}
