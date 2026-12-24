import AppKit
import ScreenCaptureKit
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum WindowCapture {
    static func source(pid: pid_t, number: Int, frame: CGRect) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { Int($0.windowID) == number && $0.owningApplication?.processID == pid }),
              w.isOnScreen, w.frame.equalTo(frame) else { throw DesktopError("STALE_TARGET") }
        return SCContentFilter(desktopIndependentWindow: w)
    }
    static func source(display: CGDirectDisplayID, windows: [Int: CGRect]) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == display }) else { throw DesktopError("DISPLAY_CHANGED") }
        let found = content.windows.filter { windows[Int($0.windowID)] == $0.frame }
        guard found.count == windows.count else { throw DesktopError("STALE_TARGET") }
        return SCContentFilter(display: screen, including: found)
    }
    static func config(_ size: CGSize, fps: Int = 15) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = Int(size.width)
        cfg.height = Int(size.height)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.ignoreGlobalClipSingleWindow = true
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 3
        return cfg
    }
    static func encode(_ image: CGImage, jpeg: Bool) throws -> Data {
        let data = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw DesktopError("CAPTURE_FAILED") }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.74] as CFDictionary
        CGImageDestinationAddImage(dest, image, jpeg ? options : nil)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError("CAPTURE_FAILED") }
        return data as Data
    }
}

/// A single latest-frame mailbox. Encoding and the movie writer stay off the UI
/// thread. A slow observer skips frames and never accumulates a queue of images.
final class DesktopFeed: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    struct Frame {
        let index: Int
        let created: TimeInterval
        let jpeg: Data
    }
    private let queue = DispatchQueue(label: "Offstage.desktop.frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var last: Frame?
    private var failed = false
    private var cursor: CGPoint?
    private var previous: CVPixelBuffer?
    private var writer: AVAssetWriter?
    private var track: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var baseline: Double?
    private var index = 0
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var pixelSize = CGSize.zero
    private let showPointer: Bool
    private var stream: SCStream?
    let id = UUID().uuidString
    let movie: URL?

    init(pointer: Bool, movie: URL?) {
        showPointer = pointer
        self.movie = movie
    }
    @MainActor
    func prepare(size: CGSize) throws {
        let k = min(1, 1280 / size.width, 900 / size.height)
        pixelSize = CGSize(width: max(2, (size.width * k / 2).rounded() * 2),
                           height: max(2, (size.height * k / 2).rounded() * 2))
        if let movie {
            let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
            let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                             AVVideoWidthKey: Int(pixelSize.width), AVVideoHeightKey: Int(pixelSize.height)]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw DesktopError("RECORDING_FAILED") }
            writer.add(input)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(pixelSize.width), kCVPixelBufferHeightKey as String: Int(pixelSize.height)])
            guard writer.startWriting() else { throw DesktopError("RECORDING_FAILED") }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            track = input
        }
    }

    @MainActor
    func start(source: SCContentFilter, size: CGSize, fps: Int) async throws {
        try prepare(size: size)
        let stream = SCStream(filter: source, configuration: WindowCapture.config(pixelSize, fps: fps), delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1000 / fps), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.render() }
        self.timer = timer
        timer.resume()
    }
    func position(_ normalized: CGPoint?) {
        lock.withLock { cursor = normalized }
    }
    var dimensions: CGSize { pixelSize }
    func latest() throws -> Frame? {
        try lock.withLock {
            if failed { throw DesktopError("CAPTURE_FAILED") }
            return last
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failed = true }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, type == .screen, sample.isValid,
              let item = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = item[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete, let buffer = sample.imageBuffer else { return }
        accept(buffer)
    }

    private func accept(_ buffer: CVPixelBuffer) {
        previous = buffer
        redraw = true
    }
    // Offline rendering uses the same single-producer queue as ScreenCaptureKit.
    func renderFrame(_ buffer: CVPixelBuffer) {
        queue.sync {
            guard !stopped else { return }
            accept(buffer)
            render()
        }
    }
    private var redraw = true
    private var renderedCursor: CGPoint?
    private func render() {
        guard !stopped, let buffer = previous else { return }
        let point = lock.withLock { showPointer ? cursor : nil }
        guard redraw || point != renderedCursor || writer != nil else { return }
        let base = CIImage(cvPixelBuffer: buffer)
        let w = Int(pixelSize.width), h = Int(pixelSize.height)
        guard let image = context.createCGImage(base, from: base.extent),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            lock.withLock { failed = true }; return
        }
        ctx.draw(image, in: CGRect(origin: .zero, size: pixelSize))
        if let p = point {
            ctx.translateBy(x: p.x * CGFloat(w), y: (1 - p.y) * CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            ctx.beginPath()
            ctx.move(to: .zero)
            for point in [CGPoint(x: 0,y: 20),CGPoint(x: 5,y: 15),CGPoint(x: 10,y: 24),
                          CGPoint(x: 14,y: 22),CGPoint(x: 9,y: 13),CGPoint(x: 18,y: 13)] { ctx.addLine(to: point) }
            ctx.closePath()
            ctx.setFillColor(red: 0.01, green: 0.51, blue: 0.63, alpha: 1)
            ctx.setStrokeColor(gray: 1, alpha: 1)
            ctx.setLineWidth(1.5)
            ctx.drawPath(using: .fillStroke)
        }
        guard let result = ctx.makeImage(), let data = try? WindowCapture.encode(result, jpeg: true) else {
            lock.withLock { failed = true }; return
        }
        renderedCursor = point
        redraw = false
        index += 1
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock { last = Frame(index: index, created: now, jpeg: data) }
        guard let writer else { return }
        guard writer.status == .writing else { lock.withLock { failed = true }; return }
        guard let pool = adaptor?.pixelBufferPool, track?.isReadyForMoreMediaData == true else { return }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return }
        context.render(CIImage(cgImage: result), to: output)
        if baseline == nil { baseline = now }
        if adaptor?.append(output, withPresentationTime: CMTime(seconds: now - baseline!, preferredTimescale: 600)) != true {
            lock.withLock { failed = true }
        }
    }
    @MainActor
    private var finishing: Task<Bool, Never>?
    @MainActor
    @discardableResult func stop() -> Task<Bool, Never> {
        if let finishing { return finishing }
        timer?.cancel()
        timer = nil
        let active = stream
        stream = nil
        let ending = Task {
            if let active { try? await active.stopCapture() }
            return await withCheckedContinuation { continuation in
                queue.async { [self] in
                    stopped = true
                    previous = nil
                    let good = lock.withLock { !failed }
                    guard let writer else { continuation.resume(returning: good); return }
                    guard baseline != nil else {
                        writer.cancelWriting()
                        continuation.resume(returning: false)
                        return
                    }
                    track?.markAsFinished()
                    writer.finishWriting { continuation.resume(returning: writer.status == .completed && good) }
                }
            }
        }
        finishing = ending
        return ending
    }
}
