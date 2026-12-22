import AppKit
import SwiftUI
import OffstageKit

struct DesktopCanvas: View {
    @ObservedObject var state: DesktopState
    let id: String
    let layout: DesktopLayout
    let control: Bool
    @State private var preview = Preview()
    @State private var error: String?
    @State private var ready = false
    /// 指针下面的窗口，只看不操作时角上出现「放回」
    @State private var under: DesktopWindow?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LayerHost(layer: preview.layer).allowsHitTesting(false)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.white).padding()
                } else if ready {
                    if layout.windows.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "macwindow.on.rectangle").font(.system(size: 26))
                            Text(L("还没有窗口", "No windows yet"))
                        }
                        .foregroundStyle(.white.opacity(0.85)).shadow(color: .black.opacity(0.6), radius: 6).allowsHitTesting(false)
                    }
                    DesktopInput(state: state, id: id, layout: layout, control: control) { if under != $0 { under = $0 } }
                    if let under, !control, !layout.temporary { home(under, scale: geo.size.width / layout.area.width) }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Theme.bezel)
            .modifier(WindowDrop(radius: 10) { item, p in
                guard !layout.temporary, let at = DesktopGeometry(layout.area.size).point(p, in: geo.size) else { return }
                state.move(item, to: id, point: at)
            })
        }
        .task {
            Stills.seed(preview.layer, id)
            do {
                let source = try await state.model.recorder.previewSource(id)
                try Task.checkCancellation()
                preview.onEnd = {
                    ready = false
                    error = L("画面已断开，请重新选择这块屏", "The picture ended. Select this screen again.")
                    state.viewOnly()
                }
                try await preview.start(source)
                Stills.keep(await preview.seed(source), id)
                try Task.checkCancellation()
                ready = true
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onDisappear { preview.onEnd = nil; preview.stop() }
    }

    private func home(_ w: DesktopWindow, scale: CGFloat) -> some View {
        Button { under = nil; state.sendHome(w, from: id) } label: {
            Image(systemName: "arrow.uturn.backward").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26).background(Theme.ink, in: Circle()).overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(state.model.busy)
        .help(L("放回这台 Mac", "Return to this Mac")).accessibilityLabel(L("放回这台 Mac", "Return to this Mac")).accessibilityIdentifier("stage.home")
        .position(x: min(w.frame.maxX, layout.area.width) * scale - 20, y: max(0, w.frame.minY) * scale + 19)
    }
}

private struct DesktopInput: NSViewRepresentable {
    let state: DesktopState
    let id: String
    let layout: DesktopLayout
    let control: Bool
    let hover: (DesktopWindow?) -> Void

    func makeNSView(context: Context) -> InputView {
        InputView(state: state, id: id, layout: layout)
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.hover = hover
        view.update(layout, selected: state.focused, control: control)
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.releaseInput() }
}

/// 只处理本视图收到的输入。键盘始终发给上一次在画面内选中的窗口，绝不全局广播。
private final class InputView: NSView {
    private var transfer: DesktopDrag?
    /// 指针下面是哪扇窗
    var hover: ((DesktopWindow?) -> Void)?
    typealias Edges = DesktopGeometry.Edges
    private let state: DesktopState
    private let id: String
    private var desktop: DesktopLayout
    private var selection: Int?
    private var control = false
    private var pointer: DesktopWindow?
    private var press: (element: AXUIElement, down: NSEvent, point: CGPoint)?
    private var lastPoint = CGPoint.zero
    private var rightDown = false
    private var keys: [UInt16: DesktopWindow] = [:]
    /// 只有在画面中明确点过的窗口能收按键。已关闭的窗口不能把后续输入交给下一扇窗。
    private var keyboardTarget: Int?
    private var gesture: (window: DesktopWindow, start: CGPoint, edges: Edges, down: NSEvent)?
    private var proposed: CGRect?
    private var lastUpdate: TimeInterval = 0
    private var geometry: DesktopGeometry { DesktopGeometry(desktop.area.size) }
    private var scale: CGFloat { bounds.width / desktop.area.width }
    private var enabled: Bool { control && state.canControl(id) && state.prompt == nil }
    private var selectedWindow: DesktopWindow? { desktop.windows.first { $0.id == selection } }

    init(state: DesktopState, id: String, layout: DesktopLayout) {
        self.state = state
        self.id = id
        desktop = layout
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { enabled }
    override var mouseDownCanMoveWindow: Bool { false }

    func update(_ layout: DesktopLayout, selected: Int?, control: Bool) {
        if (self.control && !control) || (keyboardTarget != nil && keyboardTarget != selected) {
            releaseInput()
        }
        if desktop != layout || self.control != control || selection != selected { needsDisplay = true }
        desktop = layout
        selection = selected
        self.control = control
    }

    private func rect(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard enabled, let w = selectedWindow else { return }
        if proposed == nil, desktop.arrangement?.action == .restore { return }
        let frame = proposed ?? w.frame
        let r = rect(frame).intersection(bounds.insetBy(dx: 1.5, dy: 1.5))
        guard r.width > 0, r.height > 0 else { return }
        let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSColor.white.setStroke(); path.lineWidth = 3; path.stroke()
        let tint = NSColor(hex: 0x14171C)
        tint.setStroke(); path.lineWidth = 1.6; path.stroke()
        if w.resizable {
            for x in [r.minX, r.midX, r.maxX] {
                for y in [r.minY, r.midY, r.maxY] where x != r.midX || y != r.midY {
                    let center = CGPoint(x: min(bounds.maxX - 4, max(4, x)), y: min(bounds.maxY - 4, max(4, y)))
                    let handle = NSBezierPath(roundedRect: CGRect(origin: center, size: .zero)
                        .insetBy(dx: x == r.midX ? -8 : -3.2, dy: y == r.midY ? -8 : -3.2), xRadius: 2.3, yRadius: 2.3)
                    NSColor.white.setFill(); handle.fill(); handle.stroke()
                }
            }
        }
        if proposed != nil {
            let s = NSAttributedString(string: "\(Int(frame.width)) × \(Int(frame.height))", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white,
            ])
            let box = CGRect(x: r.midX - s.size().width / 2, y: r.midY - 7, width: s.size().width, height: 14)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: box.insetBy(dx: -8, dy: -4), xRadius: 7, yRadius: 7).fill()
            s.draw(at: box.origin)
        }
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x / scale, y: p.y / scale)
    }

    private func hit(_ p: CGPoint) -> (DesktopWindow, Edges)? {
        let margin = 5 / scale
        for w in desktop.windows {
            let r = w.frame
            guard r.insetBy(dx: -margin, dy: -margin).contains(p) else { continue }
            var edges = Edges()
            if w.resizable {
                if abs(p.x - r.minX) <= margin { edges.insert(.left) }
                if abs(p.x - r.maxX) <= margin { edges.insert(.right) }
                if abs(p.y - r.minY) <= margin { edges.insert(.top) }
                if abs(p.y - r.maxY) <= margin { edges.insert(.bottom) }
            }
            if !edges.isEmpty || r.contains(p) { return (w, edges) }
        }
        return nil
    }

    override func mouseDown(with e: NSEvent) {
        if !enabled {
            if e.clickCount == 2 { state.enter() }
            return
        }
        window?.makeFirstResponder(self)
        state.updateLayout()
        guard let layout = state.layout, !state.model.busy else { return }
        desktop = layout
        let p = point(e)
        guard let (w, edges) = hit(p) else { releaseInput(); state.focused = nil; return }
        if keyboardTarget != w.id { releaseInput() }
        state.focus(w)
        selection = w.id
        keyboardTarget = w.id
        if !edges.isEmpty || p.y - w.frame.minY < 32 {
            gesture = (w, p, edges, e)
        } else {
            pointer = w
            lastPoint = p
            if let target = pressTarget(e, window: w, point: p) {
                press = (target, e, p)
            } else {
                post(e, to: w, at: p)
            }
        }
    }

    override func mouseDragged(with e: NSEvent) {
        guard enabled else { return }
        let p = point(e)
        if let transfer { transfer.update(e); return }
        if let w = pointer {
            if let press {
                guard hypot(press.point.x - p.x, press.point.y - p.y) * scale > 3 else { return }
                post(press.down, to: w, at: press.point)
                self.press = nil
            }
            lastPoint = p
            post(e, to: w, at: p)
            return
        }
        guard let g = gesture else { return }
        let delta = CGPoint(x: p.x - g.start.x, y: p.y - g.start.y)
        guard hypot(delta.x, delta.y) * scale > 3 || proposed != nil else { return }
        if g.edges.isEmpty, !desktop.temporary, !bounds.insetBy(dx: -2, dy: -2).contains(convert(e.locationInWindow, from: nil)) {
            cancelAdjustment()
            let icon = NSRunningApplication(processIdentifier: g.window.pid)?.icon
            transfer = DesktopDrag(WindowDrag(g.window.id, from: id), image: state.model.thumbs[g.window.id], icon: icon)
            transfer?.update(e)
            return
        }
        proposed = geometry.adjust(g.window.frame, delta: delta, edges: g.edges)
        needsDisplay = true
        if e.timestamp - lastUpdate > 1.0 / 30 {
            lastUpdate = e.timestamp
            state.model.recorder.adjustWindow(g.window.id, on: id, to: proposed)
        }
    }

    override func mouseUp(with e: NSEvent) {
        guard enabled else { releaseInput(); return }
        if let transfer { transfer.finish(e); self.transfer = nil; return }
        if let w = pointer {
            pointer = nil
            if let press {
                self.press = nil
                if AX.press(press.element) { return }
                post(press.down, to: w, at: press.point)
            }
            post(e, to: w, at: point(e))
        }
        guard let g = gesture else { return }
        if let frame = proposed {
            state.model.recorder.adjustWindow(g.window.id, on: id, to: frame)
        } else if g.edges.isEmpty {
            if e.clickCount == 2 && g.window.resizable {
                state.arrange(on: id, zoom: g.window.id)
            } else {
                post(g.down, to: g.window, at: g.start)
                post(e, to: g.window, at: point(e))
            }
        }
        gesture = nil
        proposed = nil
        needsDisplay = true
        state.updateLayout()
    }

    private func cancelAdjustment() {
        transfer?.finish()
        transfer = nil
        if let g = gesture, proposed != nil {
            state.model.recorder.adjustWindow(g.window.id, on: id, to: g.window.frame)
        }
        gesture = nil
        proposed = nil
        needsDisplay = true
    }

    /// Safari 等应用处于后台时不接收网页控件的普通首击。对有按下动作的控件在松开时
    /// 发一次语义点击。修饰键、连续点击和拖动仍用原始事件，避免一次点击执行两次。
    private func pressTarget(_ event: NSEvent, window w: DesktopWindow, point: CGPoint) -> AXUIElement? {
        guard event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return nil }
        let app = AXUIElementCreateApplication(w.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(desktop.area.minX + point.x), Float(desktop.area.minY + point.y),
                                             &element) == .success, let target = element else { return nil }
        let role = AX.role(target)
        guard [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXTextFieldRole, kAXPopUpButtonRole, "AXLink",
               "AXMenuItem", "AXTab", "AXSwitch"].contains(role) else { return nil }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(target, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
        return target
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(event) }
    private func updateCursor(_ e: NSEvent) {
        guard enabled, let (w, edges) = hit(point(e)) else { NSCursor.arrow.set(); return }
        if !edges.intersection([.left, .right]).isEmpty { NSCursor.resizeLeftRight.set() }
        else if !edges.isEmpty { NSCursor.resizeUpDown.set() }
        else if point(e).y - w.frame.minY < 32 { NSCursor.openHand.set() }
        else { NSCursor.arrow.set() }
    }

    override func mouseExited(with e: NSEvent) { hover?(nil) }
    override func mouseMoved(with e: NSEvent) {
        updateCursor(e)
        let p = point(e)
        hover?(desktop.windows.first { $0.frame.contains(p) })
        if enabled, let w = hit(point(e))?.0 { post(e, to: w, at: point(e)) }
    }
    override func rightMouseDown(with e: NSEvent) {
        guard enabled, let w = hit(point(e))?.0 else { return }
        window?.makeFirstResponder(self)
        if keyboardTarget != w.id { releaseInput() }
        state.focus(w)
        selection = w.id
        keyboardTarget = w.id
        pointer = w
        rightDown = true
        lastPoint = point(e)
        post(e, to: w, at: lastPoint)
    }
    override func rightMouseUp(with e: NSEvent) {
        if let w = pointer { post(e, to: w, at: point(e)); pointer = nil }
        rightDown = false
    }
    override func scrollWheel(with e: NSEvent) {
        if enabled, let w = hit(point(e))?.0 { post(e, to: w, at: point(e)) }
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 {
            if gesture != nil { cancelAdjustment() } else { releaseInput(); state.viewOnly() }
            return
        }
        guard enabled, let w = selectedWindow, keyboardTarget == w.id else { return }
        keys[e.keyCode] = w
        post(e, to: w)
    }

    override func keyUp(with e: NSEvent) {
        if let w = keys.removeValue(forKey: e.keyCode) { post(e, to: w) }
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, enabled, keyboardTarget != nil, keyboardTarget == selectedWindow?.id,
              e.modifierFlags.contains(.command), ![12, 13, 46, 48].contains(e.keyCode) else { return false }
        keyDown(with: e)
        return true
    }

    override func resignFirstResponder() -> Bool { releaseInput(); return true }

    func releaseInput() {
        keyboardTarget = nil
        cancelAdjustment()
        for (code, w) in keys {
            CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.postToPid(w.pid)
        }
        keys.removeAll()
        if let w = pointer, press == nil,
           let up = CGEvent(mouseEventSource: nil, mouseType: rightDown ? .rightMouseUp : .leftMouseUp,
                            mouseCursorPosition: lastPoint, mouseButton: rightDown ? .right : .left) {
            send(up, to: w, at: lastPoint)
        }
        press = nil
        rightDown = false
        pointer = nil
    }

    private func post(_ event: NSEvent, to w: DesktopWindow, at point: CGPoint? = nil) {
        guard let cg = event.cgEvent?.copy() else { return }
        send(cg, to: w, at: point)
    }

    private func send(_ cg: CGEvent, to w: DesktopWindow, at point: CGPoint?) {
        guard desktop.windows.contains(where: { $0.id == w.id && $0.pid == w.pid }) else { return }
        let origin = desktop.area.origin
        WindowEvent.post(cg, pid: w.pid, id: w.id,
                         frame: w.frame.offsetBy(dx: origin.x, dy: origin.y),
                         at: point.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) })
    }
}
