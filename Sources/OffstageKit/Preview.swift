import AppKit
import ScreenCaptureKit

/// 预览的画面来源：录制用的同一个过滤器和区域。
public struct PreviewSource {
    public let filter: SCContentFilter
    /// 相对虚拟屏左上角的区域
    public let rect: CGRect
    /// 画面大小（点）
    public let size: CGSize
    var showsCursor = true
}

/// 实时画面与控制层分离：另开一路低负担的采集，和录制互不影响。
/// 预览窗口用 1 倍像素、每秒 30 帧；面板里的小画面更小更慢。
public final class Preview: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// 画面画在这一层上
    public let layer: CALayer = {
        let l = CALayer()
        l.contentsGravity = .resizeAspect
        l.backgroundColor = NSColor.black.cgColor
        // 不关掉的话，每换一帧系统都做 0.25 秒的淡入淡出：画面有重影，5 帧的小图也要一直按屏幕刷新率合成
        l.actions = ["contents": NSNull()]
        return l
    }()
    /// 画面来源没了（录制停了、虚拟屏移除了）
    public var onEnd: (@MainActor () -> Void)?
    private var stream: SCStream?
    /// 已经出过画面了
    @MainActor public private(set) var live = false

    public override init() {}

    // 配置只记指针、不持有颜色，临时建的会在复制配置时崩（macOS 27.2 实测）
    private static let night = CGColor(srgbRed: 0x26 / 255, green: 0x36 / 255, blue: 0x4E / 255, alpha: 1)

    private static func config(_ source: PreviewSource, fps: Int, width: Int?) -> SCStreamConfiguration {
        let k = width.map { CGFloat($0) / source.size.width } ?? 1
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = source.rect
        cfg.width = Int(source.size.width * k)
        cfg.height = Int(source.size.height * k)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.showsCursor = source.showsCursor
        // 只采某个应用时，桌面那部分没有画面：垫夜蓝，不留纯黑
        cfg.backgroundColor = night
        return cfg
    }

    /// width：画面缩到多少像素宽；nil 是 1 倍像素。已经在放的再调一次不重开。
    @MainActor
    public func start(_ source: PreviewSource, fps: Int = 30, width: Int? = nil) async throws {
        guard stream == nil else { return }
        let s = SCStream(filter: source.filter, configuration: Self.config(source, fps: fps, width: width), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .userInteractive))
        // 先记下再开始：头一帧可能赶在 startCapture 返回之前到
        stream = s
        do {
            try await s.startCapture()
        } catch {
            if stream === s { stream = nil }
            throw error
        }
    }

    /// 换取景的窗口，画面不断
    @MainActor
    public func update(_ source: PreviewSource) async { try? await stream?.updateContentFilter(source.filter) }

    /// 截一张当前画面垫着。采集那一路只在画面有变化时才来帧：画面不动、又正赶上刚开始录，可能一帧都等不到
    /// （2026-12-06 虚拟机里面板上的小画面一直黑过）。已经来过帧、或者已经停了，就不动。
    @MainActor @discardableResult
    public func seed(_ source: PreviewSource, width: Int? = nil) async -> CGImage? {
        guard let owner = stream, !live, !Task.isCancelled else { return nil }
        let still = try? await SCScreenshotManager.captureImage(contentFilter: source.filter, configuration: Self.config(source, fps: 1, width: width))
        if let still, stream === owner, !live { layer.contents = still }
        return still
    }

    @MainActor
    public func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        layer.contents = nil
        live = false
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // 画面没变化时来的是不带图像的帧
        guard type == .screen, let image = CMSampleBufferGetImageBuffer(buffer),
              let surface = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() else { return }
        nonisolated(unsafe) let frame = surface
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // 停了以后才到的帧不要
                guard self.stream === stream else { return }
                self.layer.contents = frame
                self.live = true
            }
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { MainActor.assumeIsolated {
            guard self.stream === stream else { return }
            self.stop()
            self.onEnd?()
        } }
    }
}
