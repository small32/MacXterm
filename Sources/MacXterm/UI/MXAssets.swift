import AppKit

public enum MXAssets {
    public static let names = ["star", "knife", "plane", "userfolder", "folder", "keybox",
                               "keybox-sm", "circle", "hometab", "plusbtn"]

    /// 满幅应用图标（Dock/About），与 `Artwork/MacXterm.png` 同源的运行时资产。
    public static let applicationIcon: NSImage? = load("appicon")

    public static func image(_ name: String) -> NSImage? {
        guard names.contains(name) else { return nil }
        return load(name)
    }

    // SwiftPM 的 .process 会把 Resources 平铺进 bundle 根目录（无 Assets 子目录），直接按文件名查找。
    private static func load(_ name: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    public static func imageView(_ name: String, size: NSSize? = nil) -> NSImageView {
        let view = NSImageView()
        view.image = image(name)
        view.imageScaling = .scaleProportionallyDown
        view.imageAlignment = .alignCenter
        if let size { view.setFrameSize(size) }
        return view
    }
}
