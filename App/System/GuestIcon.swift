import HarborCore
import UIKit

/// Reads a guest app's own icon out of its bundle.
///
/// From the image files the app names, and only when there are none from
/// its asset catalog, through CoreUI rather than UIKit (`HarborCatalogIcon`).
/// `UIImage(named:in:)` looks in the catalog first, and when UIKit cannot
/// make an image of what it finds there it throws an Objective-C exception,
/// which Swift cannot catch: Instagram 454's catalog icon did, on iOS 27.2,
/// and Harbor closed every time the Library drew it (20 November 2026).
/// Flighty 3.4.2 has its icon only in its catalog.
enum GuestIcon {
    /// The largest icon the app declares, or `nil` when it declares none
    /// that can be read.
    static func image(inBundleAt url: URL) -> UIImage? {
        guard let bundle = Bundle(url: url), let info = bundle.infoDictionary else { return nil }

        // Apps name their icon files in a few places, smallest first.
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let primary = (info[key] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any] else { continue }
            names += primary["CFBundleIconFiles"] as? [String] ?? []
            if let name = primary["CFBundleIconName"] as? String {
                names.append(name)
            }
        }
        names += info["CFBundleIconFiles"] as? [String] ?? []
        if let name = info["CFBundleIconFile"] as? String {
            names.append(name)
        }

        let files = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        var best: UIImage?
        for file in files where names.contains(where: { iconFile(file, isNamed: $0) }) {
            // Reading a file returns nil for anything it cannot decode.
            guard let image = UIImage(contentsOfFile: url.appendingPathComponent(file).path) else { continue }
            if (image.size.width * image.scale) > (best.map { $0.size.width * $0.scale } ?? 0) {
                best = image
            }
        }
        if best == nil, !names.isEmpty {
            best = HarborCatalogIcon.iconInCatalog(
                at: url.appendingPathComponent("Assets.car"), named: names.reversed())
        }
        return best.map(fitted)
    }

    /// The largest an icon is drawn, in points: the picture a guest starts
    /// with (`LaunchPlaceholder`), with room to spare.
    static let largestSide: CGFloat = 120

    /// `image` no larger than Harbor draws it. Apps ship 1024-pixel icons,
    /// about 4 MB each once decoded; the Library keeps every one it shows.
    private static func fitted(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        let pixels = image.size.width * image.scale
        guard pixels > largestSide * format.scale, image.size.width > 0 else { return image }
        let size = CGSize(width: largestSide, height: largestSide * image.size.height / image.size.width)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Whether `file` is one of the images an app's icon `name` stands for:
    /// `name.png`, with a scale (`@2x`, `@3x`) and a device (`~ipad`) or not.
    /// A name may already end in `.png`.
    static func iconFile(_ file: String, isNamed name: String) -> Bool {
        let base = name.hasSuffix(".png") ? String(name.dropLast(4)) : name
        guard !base.isEmpty, file.hasPrefix(base), file.hasSuffix(".png") else { return false }
        var rest = Substring(file.dropFirst(base.count).dropLast(4))
        for device in ["~ipad", "~iphone"] where rest.hasSuffix(device) {
            rest = rest.dropLast(device.count)
        }
        return ["", "@2x", "@3x"].contains(String(rest))
    }

    /// A square PNG for a Home Screen shortcut. iOS rounds the corners.
    static func shortcutPNG(from image: UIImage, side: CGFloat = 180) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
