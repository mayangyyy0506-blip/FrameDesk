import AppKit

// Master brand icon, shared by Mac sidebar, macOS .icns bundle, and Windows .ico executable.
enum Brand {
    private static let sourceImage: NSImage? = {
        if let url = Bundle.main.url(forResource: "LuXian-brand", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let paths = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tools/icon/brand-icon.png"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/LuXian-brand.png")
        ]
        for u in paths {
            if let img = NSImage(contentsOf: u) { return img }
        }
        return nil
    }()

    static func mark(_ n: CGFloat, inset: CGFloat = 0) -> NSImage {
        let size = NSSize(width: n, height: n)
        return NSImage(size: size, flipped: false) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let box = NSRect(x: inset, y: inset, width: n - 2 * inset, height: n - 2 * inset)
            let radius = box.width * 0.225
            let clip = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            clip.addClip()
            if let img = sourceImage {
                NSColor.white.setFill()
                box.fill()
                NSGraphicsContext.current?.imageInterpolation = .high
                img.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1.0)
                NSColor.black.withAlphaComponent(0.08).setStroke()
                clip.lineWidth = max(1, box.width * 0.012)
                clip.stroke()
            } else {
                let gradient = NSGradient(
                    starting: NSColor(srgbRed: 0.29, green: 0.66, blue: 1, alpha: 1),
                    ending: NSColor(srgbRed: 0.19, green: 0.19, blue: 0.89, alpha: 1)
                )!
                gradient.draw(in: clip, angle: -65)
            }
            return true
        }
    }

    static let logo = mark(42)
}
