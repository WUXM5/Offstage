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

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.finish() }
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
    /// 按着的鼠标键归哪扇窗。可能是菜单、对话框等没登记的窗口
    private var pointer: Windows.Surface?
    /// 按下了还没发出去。应用收到按下后会去查真鼠标的键，发现已经松开就当作取消（ego lite 的空间卡片，2026-12-24 实测），
    /// 所以点一下是松手后按下、松开一起发，拖动和长按才先发按下
    private var press: (down: NSEvent, point: CGPoint)?
    private var longPress: Task<Void, Never>?
    private var lastPoint = CGPoint.zero
    private var rightDown = false
    private var lastMove: TimeInterval = 0
    private var keys: [UInt16: pid_t] = [:]
    private var modifiers: (code: UInt16, pid: pid_t)?
    /// 点过窗口后，短按 Esc 归应用，长按才结束操作
    private var escape: Task<Void, Never>?
    private lazy var composer = Composer(self, caret: { [weak self] in self?.caret ?? .zero }, send: { [weak self] in self?.insert($0) })
    override var inputContext: NSTextInputContext? { enabled ? composer.context : nil }
    /// 只有在画面中明确点过的窗口能收按键。已关闭的窗口不能把后续输入交给下一扇窗。
    private var keyboardTarget: Int?
    private var menus: MenuTap?
    /// 应用还没准备好时排队的输入
    private var waiting: [(window: DesktopWindow, send: () -> Bool)] = []
    private var gesture: (window: DesktopWindow, start: CGPoint, edges: Edges, down: NSEvent)?
    private var proposed: CGRect?
    private var lastUpdate: TimeInterval = 0
    private var geometry: DesktopGeometry { DesktopGeometry(desktop.area.size) }
    private var scale: CGFloat { bounds.width / desktop.area.width }
    private var enabled: Bool { control && state.canControl(id) && state.prompt == nil }
    /// 正在操作，而且用户没有转去别的窗口
    private var active: Bool { enabled && window?.isKeyWindow == true }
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
        if self.control && !control { finish() }
        if control, menus == nil {
            menus = MenuTap(self, owns: { [weak self] pid in self?.desktop.windows.contains { $0.pid == pid } == true },
                            locate: { [weak self] p in self.map { $0.global(CGPoint(x: p.x / $0.scale, y: p.y / $0.scale)) } })
        }
        if desktop != layout || self.control != control || selection != selected { needsDisplay = true }
        desktop = layout
        selection = selected
        self.control = control
    }

    /// 不再操作
    func finish() {
        releaseInput()
        menus?.stop()
        menus = nil
        state.model.desktops.letGo()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(leave), name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    /// 用户转去别的窗口：按着的键都松开，应用恢复原样。回来接着操作时会重新准备
    @objc private func leave() {
        releaseKeys()
        state.model.desktops.letGo()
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
        let p = point(e), found = surface(p)
        if let (w, edges) = hit(p), !edges.isEmpty || (found?.id == w.id && p.y - w.frame.minY < 32) {
            select(w)
            gesture = (w, p, edges, e)
            return
        }
        guard let found else { releaseInput(); state.focused = nil; return }
        if let w = owner(found) { select(w, raise: w.id == found.id) }
        pointer = found
        lastPoint = p
        press = (e, p)
        longPress = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.sendPress() }
        }
    }

    private func select(_ w: DesktopWindow, raise: Bool = true) {
        if keyboardTarget != w.id { releaseInput() }
        if raise { state.focus(w) } else { state.focused = w.id }
        selection = w.id
        keyboardTarget = w.id
    }

    private func sendPress() {
        longPress?.cancel()
        longPress = nil
        guard let press, let pointer else { return }
        self.press = nil
        post(press.down, to: pointer, at: press.point)
    }

    override func mouseDragged(with e: NSEvent) {
        guard enabled else { return }
        let p = point(e)
        if let transfer { transfer.update(e); return }
        if let pointer {
            if let press, hypot(press.point.x - p.x, press.point.y - p.y) * scale <= 3 { return }
            sendPress()
            lastPoint = p
            post(e, to: pointer, at: p)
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
        if let pointer {
            sendPress()
            self.pointer = nil
            post(e, to: pointer, at: point(e))
        }
        guard let g = gesture else { return }
        if let frame = proposed {
            state.model.recorder.adjustWindow(g.window.id, on: id, to: frame)
        } else if g.edges.isEmpty {
            if e.clickCount == 2 && g.window.resizable {
                state.arrange(on: id, zoom: g.window.id)
            } else if let found = surface(g.start) {
                post(g.down, to: found, at: g.start)
                post(e, to: found, at: point(e))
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
        guard enabled, waiting.isEmpty, e.timestamp - lastMove > 1.0 / 60, let found = surface(p) else { return }
        lastMove = e.timestamp
        found.take(e.cgEvent, at: global(p))
    }
    override func rightMouseDown(with e: NSEvent) {
        let p = point(e)
        guard enabled, let found = surface(p) else { return }
        window?.makeFirstResponder(self)
        if let w = owner(found) { select(w, raise: w.id == found.id) }
        pointer = found
        rightDown = true
        lastPoint = p
        post(e, to: found, at: p)
    }
    override func rightMouseUp(with e: NSEvent) {
        if let pointer { post(e, to: pointer, at: point(e)) }
        pointer = nil
        rightDown = false
    }
    override func scrollWheel(with e: NSEvent) {
        let p = point(e)
        if enabled, let found = surface(p) { found.take(e.cgEvent, at: global(p)) }
    }

    override func keyDown(with e: NSEvent) {
        if !e.modifierFlags.contains(.command), enabled, keyboardTarget != nil, composer.take(e) { return }
        if e.keyCode == 53 {
            if gesture != nil { cancelAdjustment(); return }
            guard keyboardTarget != nil else { state.viewOnly(); return }
            guard !e.isARepeat else { return }
            escape = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                if !Task.isCancelled { self?.releaseInput(); self?.state.viewOnly() }
            }
        }
        type(e)
    }

    override func keyUp(with e: NSEvent) {
        if e.keyCode == 53 { escape?.cancel() }
        if keys[e.keyCode] != nil { type(e) }
    }

    override func flagsChanged(with e: NSEvent) { type(e) }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        // ⌘M 收进程序坞后画面里就没有它了
        guard window?.firstResponder === self, enabled, keyboardTarget != nil, keyboardTarget == selectedWindow?.id,
              e.modifierFlags.contains(.command), ![46, 48].contains(e.keyCode) else { return false }
        keyDown(with: e)
        return true
    }

    private func type(_ e: NSEvent) {
        guard enabled, let w = selectedWindow, keyboardTarget == w.id, let cg = e.cgEvent?.copy() else { return }
        // 事件上写的是 Offstage 自己的窗口，应用找不到它，就当松开 ⌥ 这类事没发生（ego lite 按住 ⌥ 连按 S 换空间）
        cg.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(w.id))
        if e.type != .keyDown {
            // 松开和修饰键只跟着前面的输入走，不为它们重新准备。不然松开 ⌘Tab 的 ⌘ 时，又把用户要去的应用拦在后台
            guard state.model.desktops.holds(w.pid, window: w.id) else { return }
            if e.type == .keyUp { keys[e.keyCode] = nil }
            else { modifiers = e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty ? nil : (e.keyCode, w.pid) }
            deliver(w) { WindowEvent.key(cg, pid: w.pid); return true }
            return
        }
        // 按着 ⌘ 时系统不报松开，跟着按下一起补上
        let up = e.modifierFlags.contains(.command) ? CGEvent(keyboardEventSource: nil, virtualKey: e.keyCode, keyDown: false) : nil
        up?.flags = cg.flags
        if up == nil { keys[e.keyCode] = w.pid }
        let area = desktop.area
        deliver(w) { [weak self] in
            guard let id = Windows.typing(w.pid, in: area) else { return false }
            self?.follow(id)
            cg.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(id))
            WindowEvent.key(cg, pid: w.pid)
            if let up { WindowEvent.key(up, pid: w.pid) }
            return true
        }
    }

    private func insert(_ text: String) {
        guard enabled, let w = selectedWindow, keyboardTarget == w.id else { return }
        let area = desktop.area
        deliver(w) {
            guard Windows.typing(w.pid, in: area) != nil else { return false }
            for piece in text.keystrokes {
                let units = Array(piece.utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    WindowEvent.key(e, pid: w.pid)
                }
            }
            return true
        }
    }

    /// 应用报了光标就贴着光标，没报就贴着上次点的地方
    private var caret: NSRect {
        let at = selectedWindow.flatMap { Windows.caret($0.pid) }.flatMap { desktop.area.contains($0.origin) ? $0 : nil }
        let p = at.map { CGPoint(x: $0.minX - desktop.area.minX, y: $0.minY - desktop.area.minY) } ?? lastPoint
        return NSRect(x: p.x * scale, y: p.y * scale, width: 1, height: (at?.height ?? 16) * scale)
    }

    /// 应用自己换了当前窗口（比如 ⌘N 新开一扇），选中的窗口跟着换
    private func follow(_ id: Int) {
        guard id != keyboardTarget, keyboardTarget != nil, desktop.windows.contains(where: { $0.id == id }) else { return }
        state.focused = id
        selection = id
        keyboardTarget = id
        needsDisplay = true
    }

    /// 先让应用留在后台，并把这扇窗当成当前窗口，再发输入。准备期间来的输入按次序排在后面。
    private func deliver(_ w: DesktopWindow, _ send: @escaping () -> Bool) {
        let desktops = state.model.desktops
        if waiting.isEmpty, desktops.holds(w.pid, window: w.id), send() { return }
        waiting.append((w, send))
        guard waiting.count == 1 else { return }
        Task { [weak self] in
            while let self, let next = waiting.first {
                if active, !desktops.holds(next.window.pid, window: next.window.id) || !next.send() {
                    await desktops.hold(next.window.pid, window: next.window.id)
                    if active { _ = next.send() }
                }
                waiting.removeFirst()
            }
        }
    }

    override func resignFirstResponder() -> Bool { releaseInput(); return true }

    func releaseInput() {
        keyboardTarget = nil
        cancelAdjustment()
        releaseKeys()
    }

    private func releaseKeys() {
        for (code, pid) in keys {
            if let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) { WindowEvent.key(e, pid: pid) }
        }
        keys.removeAll()
        if let modifiers, let e = CGEvent(keyboardEventSource: nil, virtualKey: modifiers.code, keyDown: false) {
            e.type = .flagsChanged
            e.flags = []
            e.postToPid(modifiers.pid)
        }
        modifiers = nil
        composer.cancel()
        escape?.cancel()
        longPress?.cancel()
        if let pointer, press == nil,
           let up = CGEvent(mouseEventSource: nil, mouseType: rightDown ? .rightMouseUp : .leftMouseUp,
                            mouseCursorPosition: lastPoint, mouseButton: rightDown ? .right : .left) {
            pointer.take(up, at: global(lastPoint))
        }
        press = nil
        rightDown = false
        pointer = nil
    }

    private func global(_ p: CGPoint) -> CGPoint { CGPoint(x: desktop.area.minX + p.x, y: desktop.area.minY + p.y) }

    /// 真鼠标点在这里会落到哪扇窗。系统弹的询问框、打开文件的面板也在内，桌面不算
    private func surface(_ p: CGPoint) -> Windows.Surface? {
        guard let found = Windows.at(global(p)), found.layer >= 0, found.pid != getpid() else { return nil }
        return found
    }

    /// 菜单、对话框归到同一个应用登记过的窗口名下
    private func owner(_ s: Windows.Surface) -> DesktopWindow? {
        let same = desktop.windows.filter { $0.pid == s.pid }
        return same.first { $0.id == s.id } ?? same.first { $0.id == keyboardTarget } ?? same.first
    }

    private func post(_ event: NSEvent, to s: Windows.Surface, at p: CGPoint) {
        let at = global(p)
        guard let w = owner(s) else { return s.take(event.cgEvent, at: at) }
        // 菜单开着时别动应用的当前窗口，一动菜单就关了
        if s.layer != 0, waiting.isEmpty { return s.take(event.cgEvent, at: at) }
        deliver(w) { s.take(event.cgEvent, at: at); return true }
    }

}

@MainActor
extension Windows.Surface {
    /// 把事件交给这扇窗。它在这期间可能移动过，也可能关了
    func take(_ event: CGEvent?, at p: CGPoint) {
        guard let event = event?.copy(), let now = Windows.surface(id), now.pid == pid else { return }
        WindowEvent.post(event, pid: pid, id: id, frame: now.frame, at: p)
    }
}
