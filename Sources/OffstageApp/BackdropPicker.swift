import AppKit
import OffstageKit
import SwiftUI

/// 换虚拟屏的背景。点了立刻换，不收起，可以接着试。
struct BackdropPicker: View {
    /// "#RRGGBB" 或图片路径，nil 是和主屏一样
    let current: String?
    let choose: (Backdrop?) -> Void
    let chooseImage: () -> Void
    @State private var wallpaper: CGImage?
    @State private var picture: CGImage?

    private static let colors: [(rgb: UInt32, name: String)] = [
        (0xF4F5F7, L("白", "White")), (0xC9D3E0, L("浅灰蓝", "Light blue gray")), (0x5A7396, L("灰蓝", "Blue gray")),
        (0x1E6F5C, L("绿", "Green")), (0xD9804F, L("橙", "Orange")), (0x14171C, L("黑", "Black"))]
    private var file: String? { current.flatMap { $0.hasPrefix("/") ? $0 : nil } }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                tile(L("和主屏一样", "Same as this Mac"), wallpaper, on: current == nil, id: "backdrop.default") { choose(nil) }
                tile(L("选图片…", "Choose image…"), file == nil ? nil : picture, on: file != nil, symbol: "folder", id: "backdrop.image", action: chooseImage)
            }
            HStack(spacing: 0) {
                ForEach(Self.colors, id: \.rgb) { color in
                    let on = current == Backdrop.color(color.rgb).text
                    Button { choose(.color(color.rgb)) } label: {
                        Circle().fill(Color(nsColor: NSColor(hex: color.rgb))).strokeBorder(Theme.line, lineWidth: 1).frame(width: 24, height: 24)
                            .padding(4).overlay { if on { Circle().strokeBorder(Theme.text, lineWidth: 2) } }.contentShape(Circle())
                    }.buttonStyle(.plain).help(color.name).accessibilityLabel(color.name).accessibilityAddTraits(on ? .isSelected : [])
                    if color.rgb != Self.colors.last?.rgb { Spacer(minLength: 0) }
                }
            }
        }
        .padding(12).frame(width: 252)
        .task { wallpaper = await Backdrop.wallpaper(pixels: 220) }
        .task(id: file) { picture = try? await file.map { Backdrop.image(URL(fileURLWithPath: $0)) }?.image(pixels: 220) }
    }

    private func tile(_ label: String, _ image: CGImage?, on: Bool, symbol: String? = nil, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Theme.fill.overlay {
                    if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    else if let symbol { Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(Theme.text2) }
                }
                .frame(height: 66).clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 0.5) }
                .overlay { if on { RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.text, lineWidth: 2).padding(-4) } }
                Text(label).font(.system(size: 12, weight: on ? .semibold : .regular)).foregroundStyle(on ? Theme.text : Theme.text2).lineLimit(1)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier(id)
    }
}
