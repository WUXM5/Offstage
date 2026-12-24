import AppKit
import Testing
@testable import OffstageKit

struct BackdropTests {
    @Test func acceptsAColorAnImageOrTheDefault() throws {
        #expect(try Backdrop.parse("default") == nil)
        #expect(try Backdrop.parse("#1e6f5C")?.text == "#1E6F5C")
        for text in ["#12", "#GGGGGG", "#1E6F5CFF", "red", "relative.png", "/no/such/image.png", #filePath] {
            #expect(throws: OffstageError.self) { try Backdrop.parse(text) }
        }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .png, properties: [:])).write(to: file)
        #expect(try Backdrop.parse(file.path) == .image(file))
    }
}
