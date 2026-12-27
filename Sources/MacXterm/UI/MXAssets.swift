import AppKit

public enum MXAssets {
    public static let names = ["star", "knife", "plane", "userfolder", "folder", "keybox",
                               "keybox-sm", "circle", "hometab", "plusbtn", "statusbar"]

    public static func image(_ name: String) -> NSImage? {
        guard names.contains(name) else { return nil }
        if let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Assets"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return Bundle.module.image(forResource: name)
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
