import AppKit

public final class MXSessionTreeView: NSView {
    private final class Node {
        let title: String
        let path: SessionPath?
        let session: Session?
        var children: [Node] = []
        var expanded = true
        init(title: String, path: SessionPath?, session: Session?) {
            self.title = title
            self.path = path
            self.session = session
        }
    }

    public var onSelectSession: ((Session) -> Void)?
    public var onActivateSession: ((Session) -> Void)?
    private var roots: [Node] = []
    private var flatRows: [(node: Node, level: Int)] = []
    private var selectedKey: String?
    private var filter = ""

    public override var isFlipped: Bool { true }

    public var visibleRows: [(title: String, level: Int, session: Session?)] {
        flatRows.map { ($0.node.title, $0.level, $0.node.session) }
    }

    public func reload(sessions: [Session], filter: String = "") {
        self.filter = filter.lowercased()
        var folders: [String: Node] = [:]
        roots.removeAll()
        for session in sessions {
            let segments = session.path.segments
            guard !segments.isEmpty else { continue }
            var prefix = ""
            var parent: Node?
            for (index, segment) in segments.enumerated() {
                let isLeaf = index == segments.count - 1
                prefix = prefix.isEmpty ? segment : prefix + "\\" + segment
                if !isLeaf, let folder = folders[prefix] {
                    parent = folder
                    continue
                }
                let node = Node(title: segment, path: isLeaf ? session.path : nil,
                                session: isLeaf ? session : nil)
                if let parent { parent.children.append(node) } else { roots.append(node) }
                if !isLeaf { folders[prefix] = node }
                parent = node
            }
        }
        roots = roots.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        rebuildRows()
        needsDisplay = true
    }

    private func matchesFilter(_ node: Node) -> Bool {
        if node.title.lowercased().contains(filter) ||
            (node.session?.displayAddr.lowercased().contains(filter) ?? false) { return true }
        return node.children.contains { matchesFilter($0) }
    }

    private func rebuildRows() {
        flatRows = []
        func walk(_ nodes: [Node], level: Int) {
            for node in nodes {
                if !filter.isEmpty && !matchesFilter(node) { continue }
                flatRows.append((node, level))
                if node.expanded || !filter.isEmpty { walk(node.children, level: level + 1) }
            }
        }
        walk(roots, level: 0)
        frame.size.height = max(rowsHeight, enclosingScrollView?.contentSize.height ?? 0)
    }

    var rowsHeight: CGFloat { CGFloat(flatRows.count) * MXMetrics.treeRowHeight }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // flipped 视图里首行上方的负 y 会被 Int() 截断成第 0 行，误选首行。
        guard point.y >= 0 else { return }
        let row = Int(point.y / MXMetrics.treeRowHeight)
        guard flatRows.indices.contains(row) else { return }
        let entry = flatRows[row]
        let indent = 35 + CGFloat(entry.level) * 28
        if point.x < indent + 14 && entry.node.session == nil && !entry.node.children.isEmpty {
            entry.node.expanded.toggle()
            rebuildRows()
            needsDisplay = true
            return
        }
        selectedKey = entry.node.path?.key
        if let session = entry.node.session { onSelectSession?(session) }
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.y >= 0 else { return }
        let row = Int(point.y / MXMetrics.treeRowHeight)
        guard flatRows.indices.contains(row), event.clickCount == 2,
              let session = flatRows[row].node.session else { return }
        onActivateSession?(session)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let p = MXTheme.palette
        p.panel.setFill()
        dirtyRect.fill()
        let rowHeight = MXMetrics.treeRowHeight
        for (index, entry) in flatRows.enumerated() {
            let y = CGFloat(index) * rowHeight
            let row = NSRect(x: 0, y: y, width: bounds.width, height: rowHeight)
            let selected = selectedKey != nil && entry.node.path?.key == selectedKey
            if selected {
                p.selectionFill.setFill()
                row.fill()
                p.selectionBorder.setStroke()
                NSBezierPath(rect: row.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
            let x = 35 + CGFloat(entry.level) * 28
            let iconName = entry.node.session == nil ? "userfolder" : "keybox"
            if let icon = MXAssets.image(iconName) {
                icon.draw(in: NSRect(x: x + 4, y: y + 3, width: 22, height: 18))
            }
            if entry.node.session == nil && !entry.node.children.isEmpty {
                p.treeText.setFill()
                let arrow = entry.node.expanded ? "▾" : "▸"
                (arrow as NSString).draw(at: NSPoint(x: x - 14, y: y + 6), withAttributes: [
                    .font: MXTheme.font(size: 10), .foregroundColor: p.treeText
                ])
            }
            let textColor = selected ? p.titleText : p.treeText
            (entry.node.title as NSString).draw(at: NSPoint(x: x + 30, y: y + 5), withAttributes: [
                .font: MXTheme.font(size: 11), .foregroundColor: textColor
            ])
        }
    }
}
