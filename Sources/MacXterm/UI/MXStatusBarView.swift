import AppKit

public final class MXStatusBarView: NSView {
    public var statusText: String = "就绪" {
        didSet {
            actionTitle = nil
            onAction = nil
            needsDisplay = true
        }
    }
    public var detailText: String = "" {
        didSet { needsDisplay = true }
    }
    /// 非空时状态栏文字可点击（如完成后的“显示文件”/“显示包含文件”），不覆盖终端内容。
    public var actionTitle: String? {
        didSet {
            // 旧命中区在动作被清空/改写后立即失效，避免未重绘前点击仍触发旧回调。
            if actionTitle != oldValue { actionRect = .zero }
            needsDisplay = true
        }
    }
    public var onAction: (() -> Void)?
    /// 最近一次绘制的动作按钮区域（视图坐标）；供鼠标命中与测试定位。
    public private(set) var actionRect: NSRect = .zero

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public override func layout() {
        super.layout()
        // 宽度变化后旧按钮矩形不再有效，等下一次重绘重新计算。
        actionRect = .zero
    }

    public override func mouseDown(with event: NSEvent) {
        guard actionTitle != nil, !actionRect.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        if actionRect.contains(point) { onAction?() }
    }

    public func applyTheme() {
        wantsLayer = true
        layer?.backgroundColor = MXTheme.palette.panel.cgColor
        needsDisplay = true
    }

    private func fitted(_ text: String, font: NSFont, maxWidth: CGFloat, keepTail: Bool) -> String {
        guard maxWidth > 0 else { return "" }
        let ns = text as NSString
        if ns.size(withAttributes: [.font: font]).width <= maxWidth { return text }
        let ellipsis = "…"
        let ellipsisWidth = (ellipsis as NSString).size(withAttributes: [.font: font]).width
        guard maxWidth > ellipsisWidth else { return "" }
        let budget = maxWidth - ellipsisWidth
        var low = 0, high = ns.length
        while low < high {
            let mid = (low + high + 1) / 2
            let slice: String
            if keepTail {
                slice = ns.substring(from: ns.length - mid)
            } else {
                slice = ns.substring(to: mid)
            }
            if (slice as NSString).size(withAttributes: [.font: font]).width <= budget {
                low = mid
            } else {
                high = mid - 1
            }
        }
        if keepTail {
            return ellipsis + ns.substring(from: ns.length - low)
        }
        return ns.substring(to: low) + ellipsis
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

        let font = MXTheme.font(size: 11)
        let bold = MXTheme.font(size: 11, weight: .medium)
        let rightEdge = bounds.width - 12
        var detailRight = rightEdge
        actionRect = .zero

        if let actionTitle, !actionTitle.isEmpty {
            let fullAction = actionTitle as NSString
            let actionWidth = min(fullAction.size(withAttributes: [.font: bold]).width, max(0, rightEdge - 12))
            let fittedAction = fitted(actionTitle, font: bold, maxWidth: actionWidth, keepTail: false)
            let shownWidth = (fittedAction as NSString).size(withAttributes: [.font: bold]).width
            let actionX = max(12, rightEdge - shownWidth)
            let rect = NSRect(x: actionX - 4, y: 3, width: shownWidth + 8, height: 18)
            actionRect = rect
            p.cyan.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            (fittedAction as NSString).draw(at: NSPoint(x: actionX, y: 5), withAttributes: [
                .font: bold, .foregroundColor: p.panel
            ])
            detailRight = rect.minX - 8
        }

        let detailFitWidth = max(0, detailRight - 12)
        let shownDetail = fitted(detailText, font: font, maxWidth: detailFitWidth, keepTail: true)
        let detailWidth = (shownDetail as NSString).size(withAttributes: [.font: font]).width
        let detailLeft = max(12, detailRight - detailWidth)
        (shownDetail as NSString).draw(at: NSPoint(x: detailLeft, y: 5), withAttributes: [
            .font: font, .foregroundColor: p.secondary
        ])

        let statusFitWidth = max(0, detailLeft - 12 - (shownDetail.isEmpty ? 0 : 8))
        let shownStatus = fitted(statusText, font: font, maxWidth: statusFitWidth, keepTail: false)
        (shownStatus as NSString).draw(at: NSPoint(x: 12, y: 5), withAttributes: [
            .font: font, .foregroundColor: p.secondary
        ])
    }
}
