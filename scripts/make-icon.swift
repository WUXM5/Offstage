// 出 App 图标：swift scripts/make-icon.swift <输出的 .iconset 目录>
// 图在 Resources/AppIcon.svg（1024 画布，雾蓝折叠 O）；这里用系统的 SVG 渲染出各个尺寸。
import AppKit

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../Resources/AppIcon.svg")
guard let icon = NSImage(contentsOf: source) else { fatalError("读不了 \(source.path)") }

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try png(px).write(to: dir.appendingPathComponent("icon_\(name).png"))
}
