import AppKit

public enum MXThemeMode: String {
    case dark, light
}

public struct MXPalette {
    public let titlebar: NSColor
    public let panel: NSColor
    public let main: NSColor
    public let terminal: NSColor
    public let activeTabHome: NSColor
    public let activeTabTerm: NSColor
    public let inactiveTab: NSColor
    public let border: NSColor
    public let line: NSColor
    public let secondary: NSColor
    public let toolbarLabel: NSColor
    public let treeText: NSColor
    public let mainText: NSColor
    public let brightText: NSColor
    public let titleText: NSColor
    public let cyan: NSColor
    public let green: NSColor
    public let amber: NSColor
    public let blue: NSColor
    public let red: NSColor
    public let buttonFill: NSColor
    public let buttonBorder: NSColor
    public let searchBorder: NSColor
    public let selectionFill: NSColor
    public let selectionBorder: NSColor

    private static func hex(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255,
                green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255,
                alpha: 1)
    }

    public static let dark = MXPalette(
        titlebar: hex(0x202020), panel: hex(0x141414), main: hex(0x202020), terminal: hex(0x1c1c1c),
        activeTabHome: hex(0x545454), activeTabTerm: hex(0x1e1e1e), inactiveTab: hex(0x141414),
        border: hex(0x6a6a6a), line: hex(0x8c8c8c), secondary: hex(0x909090),
        toolbarLabel: hex(0x9f9f9f), treeText: hex(0xb9b9b9), mainText: hex(0xd9d9d9),
        brightText: hex(0xececec), titleText: hex(0xffffff),
        cyan: hex(0x54ccef), green: hex(0x0eb16c), amber: hex(0xf1c100),
        blue: hex(0x1d94f3), red: hex(0xf34134),
        buttonFill: hex(0x323232), buttonBorder: hex(0x6a6a6a), searchBorder: hex(0xdadada),
        selectionFill: hex(0x626262), selectionBorder: hex(0x60cdff)
    )

    public static let light = MXPalette(
        titlebar: hex(0xf3f3f3), panel: hex(0xffffff), main: hex(0xffffff), terminal: hex(0x1c1c1c),
        activeTabHome: hex(0xeaeaea), activeTabTerm: hex(0x1e1e1e), inactiveTab: hex(0xffffff),
        border: hex(0xb4b4b4), line: hex(0xf0f0f0), secondary: hex(0x878787),
        toolbarLabel: hex(0x646464), treeText: hex(0x333333), mainText: hex(0x333333),
        brightText: hex(0x333333), titleText: hex(0x333333),
        cyan: hex(0x00bbd5), green: hex(0x4daf52), amber: hex(0xcd8f41),
        blue: hex(0x88bbff), red: hex(0xf34134),
        buttonFill: hex(0xf0f0f0), buttonBorder: hex(0xb4b4b4), searchBorder: hex(0xb4b4b4),
        selectionFill: hex(0xd1f5fa), selectionBorder: hex(0x88bbff)
    )
}

public enum MXTheme {
    public static var mode: MXThemeMode = .dark
    public static var palette: MXPalette { mode == .dark ? .dark : .light }

    public static func font(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size, weight: weight)
    }

    public static var terminalFont: NSFont {
        NSFont(name: "SF Mono", size: 12.5) ?? NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    }
}

public enum MXMetrics {
    public static let titlebarReserve: CGFloat = 28
    public static let toolbarIconRow: CGFloat = 32
    public static let toolbarTextRow: CGFloat = 27
    public static let toolbarHeight: CGFloat = titlebarReserve + toolbarIconRow + toolbarTextRow
    public static let tabStripHeight: CGFloat = 24
    public static let sidebarWidth: CGFloat = 244
    public static let sidebarIconBar: CGFloat = 35
    public static let sidebarDivider: CGFloat = 5
    public static let statusBarHeight: CGFloat = 24
    public static let treeRowHeight: CGFloat = 24
    public static let homeButtonHeight: CGFloat = 31
    public static let searchWidth: CGFloat = 403
    public static let searchHeight: CGFloat = 24
    public static let terminalRowHeight: CGFloat = 15
    public static let toolbarIconSpacing: CGFloat = 56
}
