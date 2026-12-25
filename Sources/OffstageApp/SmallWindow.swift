import AppKit
import SwiftUI
import OffstageKit

// NSWindow.performDrag can consume typing in the foreground app for the
// duration of a drag, even when this panel never becomes key. Move only
// this window in response to its own mouse events.
private struct MonitorDragRegion: NSViewRepresentable {
    let open: () -> Void

    final class Handle: NSView {
        var open: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { false }
        private var anchor: NSPoint?
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { open?(); return }
            anchor = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let anchor else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(NSPoint(x: point.x - anchor.x, y: point.y - anchor.y))
        }

        override func mouseUp(with event: NSEvent) {
            anchor = nil
        }
    }

    func makeNSView(context: Context) -> Handle {
        let view = Handle()
        view.identifier = NSUserInterfaceItemIdentifier("notice.monitor.drag")
        return view
    }

    func updateNSView(_ view: Handle, context: Context) { view.open = open }
}

/// 右下角拖着改大小，宽高比不变。和挪动一样自己算，不进系统的拖动循环。
private struct ResizeCorner: NSViewRepresentable {
    let ratio: CGFloat

    final class Handle: NSView {
        var ratio: CGFloat = 1
        private var start: (mouse: NSPoint, frame: NSRect)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all)) }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            start = (window.convertPoint(toScreen: event.locationInWindow), window.frame)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let window, let start else { return }
            let room = window.screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
            let dx = window.convertPoint(toScreen: event.locationInWindow).x - start.mouse.x
            let width = min(max(280, start.frame.width + dx), room.width * 0.9, room.height * 0.9 * ratio).rounded()
            let height = (width / ratio).rounded()
            window.setFrame(NSRect(x: start.frame.minX, y: start.frame.maxY - height, width: width, height: height), display: true)
        }
        override func mouseUp(with event: NSEvent) { start = nil }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.ratio = ratio }
}

/// 小窗不是当前窗口，自己盯着指针在不在上面。
private struct HoverProbe: NSViewRepresentable {
    @Binding var inside: Bool

    final class Probe: NSView {
        var change: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { change?(true) }
        override func mouseExited(with event: NSEvent) { change?(false) }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.change = { inside = $0 } }
}

/// 小窗：只有画面。鼠标移上去才出现按键，拖哪里都能挪，双击放大到主窗口。
struct SmallWindow: View {
    @EnvironmentObject private var m: AppModel
    @Environment(\.accessibilityVoiceOverEnabled) private var spoken
    let id: String
    let ratio: CGFloat
    let close: () -> Void
    let pin: (Bool) -> Void
    let expand: (Bool) -> Void
    @State private var pinned = true
    @State private var hover: Bool
    @State private var targeted = false

    init(id: String, ratio: CGFloat, hover: Bool = false, close: @escaping () -> Void, pin: @escaping (Bool) -> Void, expand: @escaping (Bool) -> Void) {
        self.id = id
        self.ratio = ratio
        self.close = close
        self.pin = pin
        self.expand = expand
        _hover = State(initialValue: hover)
    }

    var body: some View {
        let shown = hover || spoken
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack(alignment: .top) {
            ScreenPicture(id: id).allowsHitTesting(false).overlay { Color.black.opacity(m.light(id) == .dim ? 0.36 : 0) }
            if pinned, m.screens.contains(where: { $0.id == id }), m.desktop.agent(on: id) == nil, let size = m.recorder.desktopSize(id) {
                MonitorDrop(size: size, accept: { window, original, at in
                    m.desktop.move(WindowDrag(window), to: id, point: at, original: original)
                }, targeted: $targeted)
            }
            MonitorDragRegion { expand(false) }
            // 透明时也留在辅助功能里：读屏和脚本不用先把指针移过来
            hud.opacity(shown ? 1 : 0.001).allowsHitTesting(shown)
        }
        .overlay(alignment: .bottomLeading) {
            if m.recordingOn(id) != nil || m.managed(id)?.recording == true {
                RecordingClock(since: m.recordingOn(id)?.startedAt).padding(8).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) { ResizeCorner(ratio: ratio).frame(width: 18, height: 18) }
        .background { HoverProbe(inside: $hover) }
        .background(Theme.bezel)
        .clipShape(shape)
        .overlay { shape.strokeBorder(edge, lineWidth: targeted ? 4 : 1.5).allowsHitTesting(false) }
        .animation(.easeOut(duration: 0.16), value: shown)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var edge: Color {
        if targeted { return .white }
        switch m.light(id) {
        case .lit: return Theme.glow
        case .warn: return Theme.amberFill
        default: return .white.opacity(0.22)
        }
    }

    private var hud: some View {
        let task = m.managed(id), recording = m.recordingOn(id)
        return HStack(spacing: 8) {
            Key(symbol: "xmark", kind: .glass, label: L("关闭小窗，任务继续", "Close. The task continues."), id: "notice.monitor.close", action: close)
            Text(m.screenName(id)).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading).allowsHitTesting(false)
            if task.map({ !$0.waiting && !$0.command }) ?? (id != AgentActivity.sample) {
                Key(symbol: "cursorarrow", kind: .glass, label: task == nil ? L("操作", "Control") : L("接管", "Take over"), id: "notice.takeover") { expand(true) }
                    .disabled(task.map { !["running", "paused"].contains($0.phase) || $0.layout.windows.isEmpty } ?? false)
            }
            if task == nil, id != AgentActivity.sample {
                if let recording {
                    Key(symbol: "stop.fill", kind: .glass, label: L("停止录制", "Stop recording"), id: "notice.record") { m.stopRecording(recording.id) }
                        .disabled(m.stopping.contains(recording.id))
                } else {
                    Key(symbol: "record.circle", kind: .glass, label: L("录制", "Record"), id: "notice.record") { m.recordScreen(id) }.disabled(m.busy)
                }
            }
            Key(symbol: pinned ? "pin.fill" : "pin", kind: .glass, label: L("置顶", "Keep on top"), on: pinned, id: "notice.pin") { pinned.toggle(); pin(pinned) }
                .accessibilityAddTraits(pinned ? .isSelected : [])
            Key(symbol: "arrow.up.left.and.arrow.down.right", kind: .glass, label: L("在主窗口打开", "Open in the main window"), id: "notice.overview") { expand(false) }
        }
        .foregroundStyle(.white).padding(9).padding(.bottom, 19)
        .background(LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }
}
