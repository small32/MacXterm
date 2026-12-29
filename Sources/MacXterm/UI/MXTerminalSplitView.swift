import AppKit

public final class MXTerminalSplitView: NSView {
    public var onInput: ((UUID, Data) -> Void)?
    var onFocus: ((UUID) -> Void)?
    public var onResize: ((UUID, UInt16, UInt16) -> Void)?
    private var panes: [UUID: MXTerminalView] = [:]
    private var paneLayout: PaneLayout?
    private var lastPlacedBounds: NSRect = .zero

    public override var isFlipped: Bool { true }

    public func render(layout: PaneLayout, retaining openPanes: Set<UUID> = []) {
        lastPlacedBounds = .zero
        let active = Set(layout.paneIDs)
        for (id, view) in panes {
            if active.contains(id) { view.isHidden = false }
            else if openPanes.contains(id) { view.isHidden = true }
            else { discard(id) }
        }
        self.paneLayout = layout
        for id in layout.paneIDs {
            if panes[id] == nil {
                let view = MXTerminalView(paneID: id)
                view.onFocus = { [weak self] in self?.onFocus?(id) }
                view.onInput = { [weak self] data in self?.onInput?(id, data) }
                view.onResize = { [weak self] cols, rows in self?.onResize?(id, cols, rows) }
                panes[id] = view
                addSubview(view)
            }
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func discard(_ id: UUID) {
        panes.removeValue(forKey: id)?.removeFromSuperview()
        if panes.isEmpty { paneLayout = nil }
    }

    public func feed(paneID: UUID, data: Data) {
        panes[paneID]?.feed(data)
    }

    public func focus(paneID: UUID) {
        if let view = panes[paneID] { window?.makeFirstResponder(view) }
    }

    public func applyTheme() {
        for view in panes.values { view.applyTheme() }
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        guard let paneLayout, bounds != lastPlacedBounds else { return }
        lastPlacedBounds = bounds
        place(paneLayout, in: bounds)
    }

    private func place(_ layout: PaneLayout, in rect: NSRect) {
        switch layout {
        case let .pane(id):
            panes[id]?.frame = rect
        case let .split(axis, first, second):
            let gap: CGFloat = 1
            switch axis {
            case .horizontal:
                let left = rect.width / 2
                place(first, in: NSRect(x: rect.minX, y: rect.minY, width: left, height: rect.height))
                place(second, in: NSRect(x: rect.minX + left + gap, y: rect.minY,
                                         width: rect.width - left - gap, height: rect.height))
            case .vertical:
                let top = rect.height / 2
                place(first, in: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: top))
                place(second, in: NSRect(x: rect.minX, y: rect.minY + top + gap,
                                         width: rect.width, height: rect.height - top - gap))
            }
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        MXTheme.palette.border.setFill()
        // draw 只画分隔线，pane frame 统一由 layout 放置，避免两处重复布局。
        guard let paneLayout else { return }
        drawSeparator(paneLayout, in: bounds)
    }

    private func drawSeparator(_ layout: PaneLayout, in rect: NSRect) {
        guard case let .split(axis, first, second) = layout else { return }
        let gap: CGFloat = 1
        switch axis {
        case .horizontal:
            let x = rect.minX + rect.width / 2
            NSRect(x: x, y: rect.minY, width: gap, height: rect.height).fill()
            drawSeparator(first, in: NSRect(x: rect.minX, y: rect.minY, width: x - rect.minX, height: rect.height))
            drawSeparator(second, in: NSRect(x: x + gap, y: rect.minY, width: rect.maxX - x - gap, height: rect.height))
        case .vertical:
            let y = rect.minY + rect.height / 2
            NSRect(x: rect.minX, y: y, width: rect.width, height: gap).fill()
            drawSeparator(first, in: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: y - rect.minY))
            drawSeparator(second, in: NSRect(x: rect.minX, y: y + gap, width: rect.width, height: rect.maxY - y - gap))
        }
    }
}
