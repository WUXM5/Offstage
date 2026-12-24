import AppKit
import ImageIO
import ScreenCaptureKit

/// 虚拟屏的背景。没设就是系统给的桌面图片，和主屏一样。
public enum Backdrop: Equatable, Sendable {
    /// 0xRRGGBB
    case color(UInt32)
    case image(URL)

    /// "#RRGGBB" 或图片的绝对路径。"default" 是和主屏一样，返回 nil。
    public static func parse(_ text: String) throws -> Backdrop? {
        if text == "default" { return nil }
        if text.hasPrefix("#") {
            guard text.count == 7, let rgb = UInt32(text.dropFirst(), radix: 16) else {
                throw OffstageError(L("颜色要写成 #RRGGBB", "Write a color as #RRGGBB"))
            }
            return .color(rgb)
        }
        guard text.hasPrefix("/") else {
            throw OffstageError(L("背景要写 #RRGGBB、图片的绝对路径或 default", "The background must be #RRGGBB, the absolute path of an image, or default"))
        }
        let url = URL(fileURLWithPath: text)
        // 接屏之前就查，读不了就不白接一次
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { throw unreadable(url) }
        return .image(url)
    }

    private static func unreadable(_ url: URL) -> OffstageError {
        OffstageError(L("读不了这张图片：\(url.path)", "Could not read this image: \(url.path)"))
    }

    public var text: String {
        switch self {
        case .color(let rgb): String(format: "#%06X", rgb)
        case .image(let url): url.path
        }
    }

    /// 主屏现在的桌面图片。直接截那扇窗，动态壁纸也认得
    public static func wallpaper(pixels: Int) async -> CGImage? {
        let main = CGDisplayBounds(CGMainDisplayID()), icons = Int(CGWindowLevelForKey(.desktopIconWindow))
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowLayer < icons && $0.frame == main }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = pixels
        config.height = Int(Double(pixels) * main.height / main.width)
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
    }

    /// 图片先缩到屏幕用得上的大小再放，不占着原图
    public func image(pixels: Int) async throws -> CGImage? {
        guard case .image(let url) = self else { return nil }
        return try await Task.detached(priority: .userInitiated) {
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: pixels] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                throw Self.unreadable(url)
            }
            return image
        }.value
    }
}

/// 盖住桌面图片的一层，在所有窗口下面。不改系统的壁纸设置：那是按显示器记的，会留在用户的设置里。
@MainActor
final class BackdropWindow {
    let backdrop: Backdrop
    private let display: CGDirectDisplayID
    private let window: NSWindow
    private var observer: NSObjectProtocol?
    var number: Int { window.windowNumber }

    init(_ backdrop: Backdrop, on display: CGDirectDisplayID) async throws {
        let bounds = CGDisplayBounds(display)
        let image = try await backdrop.image(pixels: Int(max(bounds.width, bounds.height)) * 2)
        self.backdrop = backdrop
        self.display = display
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.canHide = false
        window.animationBehavior = .none
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.contents = image
        if case .color(let rgb) = backdrop { view.layer?.backgroundColor = Self.color(rgb) }
        window.contentView = view
        place()
        window.orderFrontRegardless()
        // 插拔显示器时虚拟屏会换位置
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
    }

    private static func color(_ rgb: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    private func place() {
        let bounds = CGDisplayBounds(display), top = CGDisplayBounds(CGMainDisplayID()).height
        window.setFrame(NSRect(x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height), display: true)
    }

    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        window.close()
    }
}
