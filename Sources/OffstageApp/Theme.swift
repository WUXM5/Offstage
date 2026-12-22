import AppKit
import SwiftUI
import OffstageKit

/// 界面的颜色和到处用的小零件，照 2026-12-22 选定的 v19 稿。只有一种强调：光。Agent 在操作的屏发光，
/// 你在操作的屏是实线框。红色只给录制，琥珀色只给待处理。
enum Theme {
    static func dyn(_ light: UInt32, _ dark: UInt32, _ lightAlpha: CGFloat = 1, _ darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    static let bg = dyn(0xF4F5F7, 0x191B20)
    static let rail = dyn(0xE8EAEE, 0x22252B)
    static let card = dyn(0xFFFFFF, 0x24272E)
    /// 菜单栏面板和提醒的底：比系统的毛玻璃实，字在亮壁纸上也看得清
    static let pop = dyn(0xFCFCFD, 0x2A2D34, 0.94, 0.95)
    static let text = dyn(0x14171C, 0xF1F3F6)
    static let text2 = dyn(0x565D69, 0xB0B6C1)
    static let text3 = dyn(0x7B828E, 0x8B929E)
    static let line = dyn(0x141820, 0xFFFFFF, 0.10, 0.10)
    static let fill = dyn(0x141820, 0xFFFFFF, 0.06, 0.075)
    static let fill2 = dyn(0x141820, 0xFFFFFF, 0.11, 0.14)
    /// 主要按键：浅色下是墨色，深色下是白
    static let main = dyn(0x14171C, 0xF1F3F6)
    static let onMain = dyn(0xFFFFFF, 0x14171C)
    static let knob = dyn(0xFFFFFF, 0x4A4F5A)
    static let red = dyn(0xD93A3F, 0xFF6A68)
    static let redFill = Color(nsColor: NSColor(hex: 0xD93A3F))
    static let amber = dyn(0x9A5B00, 0xF3B95C)
    static let amberTint = dyn(0xFDF0D8, 0x3B2E17)
    static let amberFill = Color(nsColor: NSColor(hex: 0xE8A13A))
    static let glow = dyn(0x5C96FF, 0x80B2FF)
    /// 虚拟屏没有画面时的底
    static let bezel = Color(nsColor: NSColor(hex: 0x16202F))
    static let ink = Color(nsColor: NSColor(hex: 0x14171C))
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

// MARK: 按键

struct KeyStyle: ButtonStyle {
    enum Kind { case bare, small, round, record, stop, main, redMain, text, quiet, glass }
    let kind: Kind
    var size: CGFloat = 40
    var on = false

    func makeBody(configuration: Configuration) -> some View {
        Face(style: self, configuration: configuration)
    }

    private struct Face: View {
        let style: KeyStyle
        let configuration: Configuration
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var still

        var body: some View {
            let lit = (hover && enabled) || style.on
            sized
                .foregroundStyle(ink(lit))
                .background(ground(lit), in: shape)
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.42)
                .scaleEffect(configuration.isPressed && !still ? 0.95 : 1)
                .animation(.easeOut(duration: 0.14), value: lit)
                .onHover { hover = $0 }
        }

        @ViewBuilder private var sized: some View {
            switch style.kind {
            case .bare, .glass: configuration.label.frame(width: 28, height: 28)
            case .small: configuration.label.frame(width: 22, height: 22)
            case .round, .record, .stop: configuration.label.frame(width: style.size, height: style.size)
            case .main, .redMain:
                configuration.label.fontWeight(.semibold)
                    .padding(.leading, style.size > 30 ? 14 : 12).padding(.trailing, style.size > 30 ? 18 : 12).frame(height: style.size)
            case .text, .quiet: configuration.label.fontWeight(.medium).padding(.horizontal, 12).frame(height: 28)
            }
        }

        private var shape: AnyShape {
            switch style.kind {
            case .round, .record, .stop: AnyShape(Circle())
            case .main, .redMain: AnyShape(RoundedRectangle(cornerRadius: style.size > 30 ? style.size / 2 : 8, style: .continuous))
            default: AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }

        private func ink(_ lit: Bool) -> Color {
            switch style.kind {
            case .bare, .small, .quiet: lit ? Theme.text : Theme.text2
            case .round, .text: Theme.text
            case .record: Theme.red
            case .stop, .glass, .redMain: .white
            case .main: Theme.onMain
            }
        }

        private func ground(_ lit: Bool) -> Color {
            switch style.kind {
            case .bare, .small, .quiet: lit ? Theme.fill : .clear
            case .round, .record, .text: lit ? Theme.fill2 : Theme.fill
            case .stop, .redMain: Theme.redFill.opacity(lit ? 0.86 : 1)
            case .main: Theme.main.opacity(lit ? 0.86 : 1)
            case .glass: .white.opacity(lit ? 0.22 : 0)
            }
        }
    }
}

/// 一个按键：只有图标时说明进悬停提示和辅助功能，有字时字就是说明。
struct Key: View {
    let symbol: String?
    var kind: KeyStyle.Kind = .bare
    let label: String
    var text: String?
    var size: CGFloat = 40
    var on = false
    var id = ""
    let action: () -> Void

    private var points: CGFloat {
        switch kind {
        case .small: 10
        case .bare, .glass, .text, .quiet: 13
        case .record: size * 0.27
        case .stop: size * 0.3
        default: size * 0.36
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol { Image(systemName: symbol).font(.system(size: points, weight: .medium)) }
                if let text { Text(text).lineLimit(1).fixedSize() }
            }
        }
        .buttonStyle(KeyStyle(kind: kind, size: size, on: on))
        .help(text == nil ? label : "")
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

// MARK: 小件

struct AppIcon: View {
    let pid: pid_t
    var size: CGFloat = 18

    var body: some View {
        Image(nsImage: NSRunningApplication(processIdentifier: pid)?.icon ?? NSWorkspace.shared.icon(for: .application))
            .resizable().frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Agent 上报的步数。步子少就一格一步，多了并成一条。
struct Steps: View {
    let progress: TaskProgress
    var step: CGFloat = 14

    var body: some View {
        Group {
            if progress.total <= 12 {
                HStack(spacing: 3) {
                    ForEach(0..<progress.total, id: \.self) { i in
                        Capsule().fill(i < progress.completed ? Theme.text2 : Theme.fill2).frame(width: step, height: 4)
                    }
                }
            } else {
                Capsule().fill(Theme.fill2).frame(width: 96, height: 4).overlay(alignment: .leading) {
                    Capsule().fill(Theme.text2).frame(width: 96 * CGFloat(progress.completed) / CGFloat(progress.total), height: 4)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("已完成 \(progress.completed) / \(progress.total)", "Done \(progress.completed) of \(progress.total)"))
        .help("\(progress.completed) / \(progress.total)")
    }
}

/// 选中的先后，或一个勾
struct Tick: View {
    let mark: String

    var body: some View {
        Group {
            if mark.isEmpty { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
            else { Text(mark).font(.system(size: 11, weight: .bold)) }
        }
        .foregroundStyle(Theme.onMain).frame(width: 20, height: 20).background(Theme.main, in: Circle())
        .accessibilityHidden(true)
    }
}

/// 一个小图标说明一件事，悬停看是什么
struct Hint: View {
    let symbol: String
    let label: String

    var body: some View {
        Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.text3).help(label).accessibilityLabel(label)
    }
}

/// 在录的那一段：红点和时长；太小的画面上只留红点
struct RecordingClock: View {
    let since: Date?
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Color(nsColor: NSColor(hex: 0xFF4D4A))).frame(width: 8, height: 8)
            if let since, !compact {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    Text(clockText(tick.date.timeIntervalSince(since))).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
            }
        }
        .foregroundStyle(.white).padding(.horizontal, compact || since == nil ? 5 : 8).padding(.vertical, compact || since == nil ? 5 : 2)
        .background(.black.opacity(0.74), in: Capsule())
        .accessibilityElement(children: .combine).accessibilityLabel(L("正在录制", "Recording"))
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

/// 窗口的小图，按原比例放进给的框。还没截到时是应用图标。
struct WindowShot: View {
    @EnvironmentObject private var m: AppModel
    let id: Int
    let pid: pid_t

    var body: some View {
        if let image = m.thumbs[id] {
            Image(nsImage: image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.dyn(0x000000, 0xFFFFFF, 0.2, 0.2), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.2), radius: 5, y: 3)
        } else {
            AppIcon(pid: pid, size: 44)
        }
    }
}

/// 视频的封面，上面压一个播放三角
struct Poster: View {
    @EnvironmentObject private var m: AppModel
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
                Color.black.opacity(0.24)
                Image(systemName: "play.fill").font(.system(size: play)).foregroundStyle(.white)
            }
        }
    }
}

// MARK: 光

/// 一块屏现在由谁操作，画面外面就是什么样的光。
enum Light { case none, lit, mine, warn, dim }

struct Framed: ViewModifier {
    let light: Light
    let radius: CGFloat
    /// 缩略图用细一点的
    var small = false
    /// 实线框里面空出来的一圈，颜色和背后一致
    var gap = Theme.bg

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .overlay { Color.black.opacity(light == .dim ? 0.36 : 0).allowsHitTesting(false) }
            .clipShape(shape)
            .overlay { ring.allowsHitTesting(false) }
            .background {
                shape.fill(Theme.bezel)
                    .shadow(color: light == .lit ? Theme.glow.opacity(small ? 0.6 : 0.5) : .clear, radius: small ? 6 : 11)
                    .shadow(color: light == .lit && !small ? Theme.glow.opacity(0.26) : .clear, radius: 32)
            }
            .animation(.easeOut(duration: 0.3), value: light)
    }

    @ViewBuilder private var ring: some View {
        switch light {
        case .none, .dim: outline(Theme.line, 1, out: 1)
        case .lit: outline(Theme.glow, 1.5, out: 1.5)
        case .warn: outline(Theme.amberFill, 2.5, out: 2.5)
        case .mine:
            ZStack {
                outline(gap, small ? 1 : 2, out: small ? 1 : 2)
                outline(Theme.main, small ? 2 : 3, out: small ? 3 : 5)
            }
        }
    }

    private func outline(_ color: Color, _ width: CGFloat, out: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius + out, style: .continuous).strokeBorder(color, lineWidth: width).padding(-out)
    }
}

/// Agent 的指针
struct PointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let k = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: 4 * k, y: 2 * k))
        p.addLine(to: CGPoint(x: 20 * k, y: 11 * k))
        p.addLine(to: CGPoint(x: 13 * k, y: 13 * k))
        p.addLine(to: CGPoint(x: 10 * k, y: 20 * k))
        p.closeSubpath()
        return p
    }
}

struct AgentPointer: View {
    var size: CGFloat = 24

    var body: some View {
        PointerShape().fill(Theme.glow).overlay(PointerShape().stroke(.white, style: StrokeStyle(lineWidth: size / 15, lineJoin: .round)))
            .shadow(color: .black.opacity(0.5), radius: 2, y: 2)
            .frame(width: size, height: size).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// 标题栏加高到 52 点，红绿灯竖直居中。内容自己画到顶。
struct TallTitleBar: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.toolbar == nil else { return }
            Self.apply(window)
        }
        static func apply(_ window: NSWindow) {
            let bar = NSToolbar(identifier: "offstage.bar")
            window.toolbar = bar
            window.toolbarStyle = .unified
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.titleVisibility = .hidden
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
