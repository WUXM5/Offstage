import AVFoundation
import CoreImage
import ImageIO
import Testing
@testable import OffstageKit

@MainActor
struct DesktopFeedTests {
    private func solidFrame() throws -> CVPixelBuffer {
        var frame: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil,320,240,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &frame)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(frame)
        CIContext().render(CIImage(color: CIColor(red:0.9,green:0.8,blue:0.5)),to:buffer)
        return buffer
    }

    private func color(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        let pixel = try #require(image.cropping(to: CGRect(x:x,y:y,width:1,height:1)))
        let ctx = try #require(CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(pixel,in:CGRect(x:0,y:0,width:1,height:1))
        let values = try #require(ctx.data?.assumingMemoryBound(to:UInt8.self))
        return (0...2).map { Int(values[$0]) }
    }

    @Test func cleanAndPointerFeedsHaveIndependentPixels() async throws {
        let buffer = try solidFrame()
        for pointer in [false,true] {
            let feed = DesktopFeed(pointer:pointer,movie:nil)
            try feed.prepare(size:CGSize(width:320,height:240))
            feed.position(CGPoint(x:0.25,y:0.25))
            feed.renderFrame(buffer)
            let latest = try #require(try await feed.latest())
            let source = try #require(CGImageSourceCreateWithData(latest.jpeg as CFData,nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
            let tip = try color(image,x:84,y:70)
            let mirror = try color(image,x:84,y:170)
            #expect(mirror[0] > mirror[2])
            #expect((tip[2] > tip[0]) == pointer)
            let ok = await feed.stop().value
            #expect(ok)
        }
        let clean = try #require(CIContext().createCGImage(CIImage(cvPixelBuffer:buffer),from:CGRect(x:0,y:0,width:320,height:240)))
        let original = try color(clean,x:84,y:70)
        #expect(original[0] > original[2])
    }

    @Test func demoCanBeDecodedAfterAsynchronousFinish() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at:url) }
        let buffer = try solidFrame()
        let feed = DesktopFeed(pointer:true,movie:url)
        try feed.prepare(size:CGSize(width:320,height:240))
        for i in 0..<12 {
            feed.position(CGPoint(x:0.2+Double(i)/24,y:0.25))
            feed.renderFrame(buffer)
            try await Task.sleep(for:.milliseconds(33))
        }
        #expect(try await feed.latest()?.index == 12)
        let complete = await feed.stop().value
        let again = await feed.stop().value
        #expect(complete && again)
        let asset = AVURLAsset(url:url)
        let tracks = try await asset.loadTracks(withMediaType:.video)
        #expect(tracks.count == 1)
        let duration = try await asset.load(.duration)
        #expect(duration.seconds >= 0.25)
        let generator = AVAssetImageGenerator(asset:asset)
        let first = try await generator.image(at:.zero).image
        #expect(first.width == 320 && first.height == 240)
        let tip = try color(first,x:68,y:70)
        #expect(tip[2] > tip[0])
    }

    @Test func movieLastsWhileNothingMoves() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at:url) }
        let feed = DesktopFeed(pointer:false,movie:url)
        try feed.prepare(size:CGSize(width:320,height:240))
        feed.renderFrame(try solidFrame())
        try await Task.sleep(for:.milliseconds(600))
        #expect(await feed.stop().value)
        let asset = AVURLAsset(url:url)
        #expect(try await asset.load(.duration).seconds >= 0.6)
        // ffmpeg goes by the last frame.
        let reader = try AVAssetReader(asset:asset)
        let output = AVAssetReaderTrackOutput(track:try #require(try await asset.loadTracks(withMediaType:.video).first),outputSettings:nil)
        reader.add(output)
        reader.startReading()
        var last = 0.0
        while let sample = output.copyNextSampleBuffer() {
            if sample.numSamples > 0 { last = max(last,sample.presentationTimeStamp.seconds) }
        }
        #expect(last >= 0.5)
    }
}
