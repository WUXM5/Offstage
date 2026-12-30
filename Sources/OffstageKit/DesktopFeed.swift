import AppKit
import ScreenCaptureKit
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum WindowCapture {
    /// ScreenCaptureKit lists no displays then, and fails without a reason.
    private static func content() async throws -> SCShareableContent {
        guard !displaysAsleep else { throw DesktopError("DISPLAYS_ASLEEP") }
        return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }
    static func source(pid: pid_t, number: Int, frame: CGRect) async throws -> SCContentFilter {
        let content = try await content()
        guard let w = content.windows.first(where: { Int($0.windowID) == number && $0.owningApplication?.processID == pid }),
              w.isOnScreen, w.frame.equalTo(frame) else { throw DesktopError("STALE_TARGET") }
        return SCContentFilter(desktopIndependentWindow: w)
    }
    static func source(display: CGDirectDisplayID, windows: [Int: CGRect]) async throws -> SCContentFilter {
        let content = try await content()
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
    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw DesktopError("CAPTURE_FAILED") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError("CAPTURE_FAILED") }
        return data as Data
    }
}

/// A single latest-frame mailbox. A slow observer skips frames and never accumulates a queue of images.
/// The GPU puts the picture together and the media engine encodes the movie. A frame is drawn only when it
/// changed, and compressed only when somebody asks for it. On the CPU a movie frame took 6.3 ms, now 0.35 (M4 Max, 1280 x 900).
final class DesktopFeed: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    struct Frame {
        let index: Int
        let created: TimeInterval
        let jpeg: Data
    }
    private let queue = DispatchQueue(label: "Offstage.desktop.frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var picture: (index: Int, created: TimeInterval, buffer: CVPixelBuffer)?
    private var last: Frame?
    private var pool: CVPixelBufferPool?
    private var failed = false
    private var cursor: CGPoint?
    private var previous: CVPixelBuffer?
    private var writer: AVAssetWriter?
    private var track: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var baseline: Double?
    private var written = 0.0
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
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferWidthKey: Int(pixelSize.width), kCVPixelBufferHeightKey: Int(pixelSize.height)] as CFDictionary, &pool)
        if let movie {
            let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
            let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                             AVVideoWidthKey: Int(pixelSize.width), AVVideoHeightKey: Int(pixelSize.height)]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw DesktopError("RECORDING_FAILED") }
            writer.add(input)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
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
    func latest(after index: Int = 0) async throws -> Frame? {
        try await withCheckedThrowingContinuation { reply in queue.async { reply.resume(with: Result { try self.encoded(after: index) }) } }
    }
    private func encoded(after index: Int) throws -> Frame? {
        if lock.withLock({ failed }) { throw DesktopError("CAPTURE_FAILED") }
        guard let picture, picture.index > index else { return nil }
        if let last, last.index == picture.index { return last }
        guard let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: picture.buffer), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.74])
        else { throw DesktopError("CAPTURE_FAILED") }
        last = Frame(index: picture.index, created: picture.created, jpeg: jpeg)
        return last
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
        guard redraw || point != renderedCursor else { return }
        var output = buffer
        if point != nil || writer != nil {
            var fresh: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &fresh) == kCVReturnSuccess, let fresh else {
                lock.withLock { failed = true }; return
            }
            var image = CIImage(cvPixelBuffer: buffer)
            if let p = point {
                image = Self.pointer.transformed(by: CGAffineTransform(translationX: p.x * pixelSize.width, y: (1 - p.y) * pixelSize.height)).composited(over: image)
            }
            context.render(image, to: fresh)
            output = fresh
        }
        renderedCursor = point
        redraw = false
        index += 1
        let now = ProcessInfo.processInfo.systemUptime
        picture = (index, now, output)
        guard let writer else { return }
        guard writer.status == .writing else { lock.withLock { failed = true }; return }
        // The next tick tries again.
        guard track?.isReadyForMoreMediaData == true else { redraw = true; return }
        if baseline == nil { baseline = now }
        write(output, at: now - baseline!)
    }
    private func write(_ buffer: CVPixelBuffer, at time: Double) {
        written = time
        if adaptor?.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)) != true { lock.withLock { failed = true } }
    }
    /// The tip is at the origin.
    private static let pointer: CIImage = {
        let ctx = CGContext(data: nil, width: 24, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 2, y: 28)
        ctx.scaleBy(x: 1, y: -1)
        ctx.addLines(between: [.zero, CGPoint(x: 0, y: 20), CGPoint(x: 5, y: 15), CGPoint(x: 10, y: 24),
                               CGPoint(x: 14, y: 22), CGPoint(x: 9, y: 13), CGPoint(x: 18, y: 13)])
        ctx.closePath()
        ctx.setFillColor(red: 0.01, green: 0.51, blue: 0.63, alpha: 1)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineWidth(1.5)
        ctx.drawPath(using: .fillStroke)
        return CIImage(cgImage: ctx.makeImage()!).transformed(by: CGAffineTransform(translationX: -2, y: -28))
    }()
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
                    guard let writer else { continuation.resume(returning: lock.withLock { !failed }); return }
                    guard let baseline else {
                        writer.cancelWriting()
                        continuation.resume(returning: false)
                        return
                    }
                    // The last picture lasts until now, also when nothing moved for a while. Tools such as ffmpeg only
                    // count up to the last frame, so write it again.
                    let end = ProcessInfo.processInfo.systemUptime - baseline, frame = 1.0 / 30
                    if let picture, writer.status == .writing, track?.isReadyForMoreMediaData == true, end - frame > written { write(picture.buffer, at: end - frame) }
                    writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 600))
                    track?.markAsFinished()
                    let good = lock.withLock { !failed }
                    writer.finishWriting { continuation.resume(returning: writer.status == .completed && good) }
                }
            }
        }
        finishing = ending
        return ending
    }
}
