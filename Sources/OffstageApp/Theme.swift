import AppKit
import SwiftUI
import OffstageKit

/// 界面的颜色和几个到处用的小零件。浅色照 2026-12-06 选定的设计稿，深色是照浅色推出来的。
enum Theme {
    static func dyn(_ light: UInt32, _ dark: UInt32, _ lightAlpha: CGFloat = 1, _ darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    static let text = dyn(0x1A1D21, 0xE8EAED)
    static let text2 = dyn(0x646D78, 0x9BA4AF)
    static let text3 = dyn(0x8C95A1, 0x737C88)
    static let mist = dyn(0x355676, 0xBBD0EA)
    static let accent = dyn(0x285FC7, 0x97BFFF)
    static let accentFill = Color(nsColor: NSColor(hex: 0x306CE0))
    static let accentWash = dyn(0xE7EFFF, 0x283F66)
    static let teal = dyn(0x0897B8, 0x2BB5D4)
    /// 青色的字
    static let tealInk = dyn(0x007B98, 0x53C6E0)
    static let tealDeep = dyn(0x006B84, 0x7AD3E8)
    /// 上面放白字的青色底
    static let tealFill = Color(nsColor: NSColor(hex: 0x007B98))
    static let tealTint = dyn(0xE8F6FA, 0x2BB5D4, 1, 0.16)
    static let red = Color(nsColor: NSColor(hex: 0xDC2626))
    static let redText = dyn(0xB91C1C, 0xF87171)
    static let redTint = dyn(0xFEF2F2, 0xDC2626, 1, 0.2)
    static let green = dyn(0x16A34A, 0x34C06A)
    static let greenText = dyn(0x15803D, 0x4ADE80)
    static let amber = dyn(0xD97706, 0xF0A63A)
    static let amberText = dyn(0xB45309, 0xF5C06A)
    static let amberTint = dyn(0xFFFBEB, 0xD97706, 1, 0.16)
    /// 面板的底：比系统的毛玻璃实，灰字在亮壁纸上也看得清
    static let panel = dyn(0xF8F9FB, 0x1F2328, 0.92, 0.92)
    /// 卡片的底
    static let card = dyn(0xFFFFFF, 0xFFFFFF, 0.78, 0.07)
    /// 分段选择里选中的那一块
    static let knob = dyn(0xFFFFFF, 0x6B7280)
    static let line = dyn(0x0F172A, 0xFFFFFF, 0.10, 0.12)
    /// 小块灰底：标签、没亮的按钮
    static let fill = dyn(0x0F172A, 0xFFFFFF, 0.07, 0.10)
    /// 深色屏框：虚拟屏的样子
    static let bezel = Color(nsColor: NSColor(hex: 0x151B22))
    static let cyan = Color(nsColor: NSColor(hex: 0x67E8F9))
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// 文件大小写成 14.8 MB
func sizeText(_ bytes: Int64) -> String {
    let mb = Double(bytes) / 1_000_000
    if mb < 1 { return String(format: "%.0f KB", max(1, Double(bytes) / 1000)) }
    return mb >= 1000 ? String(format: "%.2f GB", mb / 1000) : String(format: mb >= 100 ? "%.0f MB" : "%.1f MB", mb)
}

/// 行首的勾选环。mark：nil 没选；"" 只选了它；"2" 多选里的第二个。
struct CheckRing: View {
    let mark: String?

    var body: some View {
        ZStack {
            if let mark {
                Circle().fill(Theme.tealFill)
                if mark.isEmpty {
                    Image(systemName: "checkmark").font(.system(size: 7.5, weight: .heavy)).foregroundStyle(.white)
                } else {
                    Text(mark).font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white)
                }
            } else {
                Circle().strokeBorder(Theme.text3, lineWidth: 1.25)
            }
        }
        .frame(width: 14, height: 14)
    }
}

/// 小标签：最小化、其他桌面、待机、✦ Agent
struct Pill: View {
    let text: String
    let fg: Color
    let bg: Color
    var height: CGFloat = 16

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(fg)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: height / 2).fill(bg))
    }

    static var agent: Pill { Pill(text: "✦ Agent", fg: Theme.tealInk, bg: Theme.tealTint, height: 15) }
}

/// 24×24 的图标按钮
struct IconButton: View {
    enum Kind { case plain, bare, stop, record, eject }

    let symbol: String
    var kind: Kind = .plain
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: kind == .plain || kind == .bare ? 12 : 9.5, weight: .semibold))
                .foregroundStyle(fg)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(bg))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var fg: Color {
        switch kind {
        case .plain, .bare: Theme.text2
        case .stop: .white
        case .record: Theme.red
        case .eject: Theme.tealDeep
        }
    }

    private var bg: Color {
        switch kind {
        case .plain: Theme.fill
        case .bare: .clear
        case .stop: Theme.red
        case .record: Theme.redTint
        case .eject: Theme.tealTint
        }
    }
}

/// 一节的小标题，右边可以带个数
struct SecHead: View {
    let title: String
    var meta: String?
    var color: Color = Theme.text2

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).lineLimit(1)
            Spacer(minLength: 0)
            if let meta {
                Text(meta).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Theme.text3).lineLimit(1)
            }
        }
    }
}

/// 灰底小条：录制参数
struct Chip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill))
    }
}

/// 把一个 CALayer 当作视图的内容
struct LayerHost: NSViewRepresentable {
    let layer: CALayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// 视频的封面，上面压一个播放三角
struct Poster: View {
    @EnvironmentObject var m: AppModel
    let url: URL
    let play: CGFloat

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.bezel
                if let image = m.posters[url], image.size.width > 0 {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                }
                Image(systemName: "play.fill")
                    .font(.system(size: play * 0.42))
                    .foregroundStyle(.white)
                    .frame(width: play, height: play)
                    .background(Circle().fill(.black.opacity(0.45)))
            }
        }
    }
}
