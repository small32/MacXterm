import AppKit

public final class MXStatusBarView: NSView {
    public var statusText: String = "就绪" {
        didSet { needsDisplay = true }
    }
    public var detailText: String = "" {
        didSet { needsDisplay = true }
    }

    public override var isFlipped: Bool { true }

    public func applyTheme() {
        wantsLayer = true
        layer?.backgroundColor = MXTheme.palette.panel.cgColor
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        let p = MXTheme.palette
        p.panel.setFill()
        dirtyRect.fill()
        p.border.setStroke()
        let top = NSBezierPath()
        top.move(to: NSPoint(x: 0, y: 0.5))
        top.line(to: NSPoint(x: bounds.width, y: 0.5))
        top.stroke()
        (statusText as NSString).draw(at: NSPoint(x: 12, y: 5), withAttributes: [
            .font: MXTheme.font(size: 11), .foregroundColor: p.secondary
        ])
        let detail = detailText as NSString
        let size = detail.size(withAttributes: [.font: MXTheme.font(size: 11)])
        detail.draw(at: NSPoint(x: bounds.width - size.width - 12, y: 5), withAttributes: [
            .font: MXTheme.font(size: 11), .foregroundColor: p.secondary
        ])
    }
}
