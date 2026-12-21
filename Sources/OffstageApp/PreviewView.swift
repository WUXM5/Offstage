import AppKit
import SwiftUI
import OffstageKit

/// 监视窗本身只读。进入操作时把同一块屏交给总览。
struct PreviewView: View {
    let id: String
    @EnvironmentObject var m: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var preview = Preview()
    @State private var ratio: CGFloat = 16.0 / 9
    @State private var failure: String?
    @State private var pinned = true
    @State private var targeted = false
    @Environment(\.openWindow) private var openWindow

    static let bar: CGFloat = 36

    var body: some View {
        // 看的是一块常驻屏、它又正在录：顶上照样显示那一段的时间和停止键
        let info = m.recordings.first { $0.id == id || $0.screen == id }
        VStack(spacing: 0) {
            // 顶栏永远是深色的：里面的灰字按深色取
            hud(info).frame(height: Self.bar).environment(\.colorScheme, .dark).focusEffectDisabled()
            ZStack {
                if let task = m.managed(id) {
                    ManagedPreview(task:task).allowsHitTesting(false)
                } else { LayerHost(layer: preview.layer).allowsHitTesting(false) }
                if pinned, m.screens.contains(where: { $0.id == id }), m.desktop.agent(on: id) == nil,
                   let size = m.recorder.desktopSize(id), failure == nil {
                    MonitorDrop(size: size, accept: { window, original, at in
                        m.desktop.move(WindowDrag(window), to: id, point: at, original: original)
                    }, targeted: $targeted)
                }
                if targeted {
                    RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.cyan, lineWidth: 4)
                        .background(Theme.teal.opacity(0.17))
                        .overlay {
                            Text(L("松开移入虚拟屏", "Release to move to display")).foregroundStyle(.white)
                                .padding(10).background(.black.opacity(0.7), in: Capsule())
                        }
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.white).padding()
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { overview(control: m.managed(id) == nil) }
            .overlay(alignment: .bottomTrailing) {
                Text(L("仅预览 · ", "View only · ") + spec(info)).font(.system(size: 10)).monospacedDigit().foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 5).frame(height: 16)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.45))).padding(7)
            }
            if let task = m.managed(id) {
                ActivityDetails(task:task).foregroundStyle(.white).frame(height:40)
            }
        }
        .frame(minWidth: 360, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
        .background(Theme.bezel)
        .overlay(RoundedRectangle(cornerRadius: corner).strokeBorder(Theme.teal.opacity(0.65), lineWidth: 1).allowsHitTesting(false))
        .ignoresSafeArea()
        .background(WindowTuner(ratio: ratio, chrome: Self.bar + (m.managed(id) == nil ? 0 : 40), pinned: pinned))
        .task {
            do {
                if let task = m.managed(id) {
                    ratio = task.layout.area.width / task.layout.area.height
                    return
                }
                let source = try await m.recorder.previewSource(id)
                try Task.checkCancellation()
                ratio = source.size.width / source.size.height
                preview.onEnd = { dismissWindow(id: "preview", value: id) }
                try await preview.start(source)
                await preview.seed(source)
            } catch {
                failure = error.localizedDescription
            }
        }
        .onChange(of: m.recordings.map(\.id) + m.desktopIDs) { _, alive in
            if !alive.contains(id) { dismissWindow(id: "preview", value: id) }
        }
        .onDisappear { preview.stop() }
    }

    /// 系统窗口的圆角：macOS 26 起更圆
    private var corner: CGFloat { if #available(macOS 26, *) { 16 } else { 10 } }

    private func overview(control: Bool) {
        m.desktop.open(id: id, control: control)
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "desktop")
        dismissWindow(id: "preview", value: id)
    }

    private func hud(_ info: RecordingInfo?) -> some View {
        HStack(spacing: 7) {
            Button { dismissWindow(id: "preview", value: id) } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                    .frame(width: 16, height: 16).background(Circle().fill(.white.opacity(0.14))).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("关闭监视窗（不影响录制）", "Close the monitor window (the recording goes on)"))
            if let info {
                HStack(spacing: 4) {
                    Circle().fill(Theme.red).frame(width: 6, height: 6)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(clockText(ctx.date.timeIntervalSince(info.startedAt)))
                            .font(.system(size: 11.5, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                    }
                }
                RecordingIcon(info: info).frame(width: 14, height: 14)
            } else {
                Text(m.managed(id)?.stateLabel ?? L("待机", "Standby")).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.cyan)
                    .padding(.horizontal, 5).frame(height: 15).background(Capsule().fill(Theme.cyan.opacity(0.16)))
            }
            Text(m.screenName(id))
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
            if let info, m.byAgent.contains(info.id) {
                Text("✦ Agent").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.cyan)
                    .padding(.horizontal, 5).frame(height: 15).background(Capsule().fill(Theme.cyan.opacity(0.16))).fixedSize()
            }
            Spacer(minLength: 4)
            Button { overview(control: true) } label: {
                Label(L("进入操作", "Control"), systemImage: "cursorarrow")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.cyan)
                    .padding(.horizontal, 7).frame(height: 23)
                    .background(Theme.cyan.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).fixedSize()
            IconButton(symbol: "square.grid.2x2", kind: .bare, help: L("虚拟屏总览", "Display Overview")) {
                overview(control: false)
            }
            Button { pinned.toggle() } label: {
                Image(systemName: pinned ? "pin.fill" : "pin").font(.system(size: 10)).foregroundStyle(pinned ? Theme.cyan : .white.opacity(0.5))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(pinned ? L("已置顶，点一下取消", "Always on top. Click to turn off") : L("置顶", "Keep on top"))
            if m.managed(id) == nil { ScreenRecordButton(id: id, compact: true) }
        }
        .padding(.horizontal, 8)
    }

    private func spec(_ info: RecordingInfo?) -> String {
        if let info { return "\(Int(info.size.width))×\(Int(info.size.height)) · \(info.fps)fps" }
        if let task = m.managed(id) { return "\(Int(task.layout.area.width))×\(Int(task.layout.area.height))" }
        return m.screens.first { $0.id == id }?.size.replacingOccurrences(of: "x", with: "×") ?? ""
    }
}

/// 一段录制的图标：只录一个应用时是它的图标；并排的几个应用、常驻屏各用一个符号。
struct RecordingIcon: View {
    let info: RecordingInfo

    var body: some View {
        if Set(info.pids).count == 1, let image = NSRunningApplication(processIdentifier: info.pids[0])?.icon {
            Image(nsImage: image).resizable()
        } else {
            Image(systemName: info.screen == nil ? "rectangle.split.3x1" : "display").font(.system(size: 10)).foregroundStyle(Theme.text2)
        }
    }
}

/// 监视窗的窗口：没有标题栏和红绿灯，拖哪里都能挪，可以置顶；高度按画面的宽高比跟着宽度走，不留黑边
/// （拖着改大小的过程中画面先按比例缩在中间，松手时窗口对齐）。
struct WindowTuner: NSViewRepresentable {
    let ratio: CGFloat
    let chrome: CGFloat
    let pinned: Bool

    @MainActor
    final class Coordinator {
        weak var window: NSWindow?
        var ratio: CGFloat = 0
        var chrome: CGFloat = 0
        var watching: NSObjectProtocol?

        func snap() {
            guard let window, ratio > 0 else { return }
            var frame = window.frame
            let maxHeight = window.screen?.visibleFrame.height ?? .greatestFiniteMagnitude
            let width = max(window.contentMinSize.width, min(frame.width, (maxHeight - chrome) * ratio))
            let height = min(maxHeight, (width / ratio).rounded() + chrome)
            frame.size.width = width
            guard abs(frame.height - height) > 0.5 || abs(window.frame.width - width) > 0.5 else { return }
            // 顶边不动
            frame.origin.y += frame.height - height
            frame.size.height = height
            window.setFrame(frame, display: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let (state, ratio, chrome, pinned) = (context.coordinator, ratio, chrome, pinned)
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if state.window !== window {
                state.window = window
                window.isMovableByWindowBackground = true
                window.backgroundColor = NSColor(hex: 0x151B22)
                for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(b)?.isHidden = true }
                state.watching = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { state.snap() }
                }
            }
            window.level = pinned ? .floating : .normal
            state.chrome = chrome
            if state.ratio != ratio {
                state.ratio = ratio
                state.snap()
            }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let watching = coordinator.watching { NotificationCenter.default.removeObserver(watching) }
    }
}
