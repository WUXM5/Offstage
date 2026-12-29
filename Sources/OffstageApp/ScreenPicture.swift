import AppKit
import SwiftUI
import OffstageKit

extension DesktopOverview {
    var stateLabel: String {
        if inFlight && phase == "paused" { return L("暂停中","Pausing") }
        switch phase {
        case "running": return L("Agent 在操作","Agent working")
        case "manual": return L("你在操作","You have control")
        case "closing","retiring": return L("结束中","Ending")
        case "attention": return L("等你处理","Needs you")
        case "waiting": return L("等待下一项测试","Waiting for the next test")
        default: return L("已暂停","Paused")
        }
    }

    var detail: String {
        if manual { return L("退出后保持暂停","Leaving keeps it paused") }
        if inFlight && phase == "paused" { return L("等待当前操作结束","Waiting for the current action") }
        if phase == "closing" { return L("正在归还窗口和屏幕","Returning windows and display") }
        if waiting { return stateLabel }
        if command { return L("命令在运行","Command running") }
        switch reason {
        case "PEER_EXIT": return L("等待应用退出","Waiting for the app to quit")
        case "PAUSED","MANUAL": return L("等待交还","Waiting for handback")
        case "HEARTBEAT_EXPIRED":
            guard let minutesLeft, minutesLeft > 0 else { return L("Agent 没有回应，马上结束","No response. Ending shortly.") }
            return L("Agent 没有回应，\(minutesLeft) 分钟后结束","No response. Ends in \(minutesLeft) min.")
        case "RESTARTED": return L("Offstage 重新打开过，等 Agent 接着做","Offstage was reopened. Waiting for the agent.")
        case "STILL_RUNNING","APP_STILL_OPEN": return L("应用还开着，可能有文稿没存","The app is still open. It may have an unsaved document.")
        case "FOCUS_MISMATCH": return L("窗口焦点已变，请核对目标","Focus changed. Review the target.")
        case "OCCLUDED": return L("目标位置被遮挡","The target is covered.")
        case "RELEASE_UNKNOWN": return L("无法确认按键释放，请检查目标","Check the target for held input.")
        case "ISOLATION_BREACH":
            switch cause {
            case "pointerEnteredDisplay": return L("鼠标进了虚拟屏，已暂停","Paused. The pointer entered the display.")
            case "keyboard": return L("应用抢到了键盘，已暂停","Paused. The app took the keyboard.")
            default: return L("应用跳到了前台，已暂停","Paused. The app came to the front.")
            }
        case let reason?: return DesktopError(reason).localizedDescription
        case nil: break
        }
        switch lastAction {
        case "click","press": return L("已发送点击","Click sent")
        case "drag": return L("已发送拖动","Drag sent")
        case "scroll": return L("已发送滚动","Scroll sent")
        case "move","relative": return L("已移动虚拟指针","Virtual pointer moved")
        case "key","key-down","key-up","text","set-value": return L("已发送输入","Input sent")
        case "begin-action": return inFlight ? L("正在执行页面操作","Page action in progress") : L("页面操作已结束","Page action finished")
        default: return layout.windows.isEmpty ? L("等待目标窗口","Waiting for a window") : L("窗口已就绪","Window ready")
        }
    }

    /// 应用没退干净，得由人去存或关。
    var needsPerson: Bool { phase == "attention" && ["STILL_RUNNING", "APP_STILL_OPEN"].contains(reason) }
    /// 由谁操作
    var light: Light {
        switch phase {
        case "running": .lit
        case "manual": .mine
        case "attention": .warn
        case "waiting": .none
        default: .dim
        }
    }
}

extension AppModel {
    /// 每块屏现在由谁操作
    func light(_ id: String) -> Light {
        if let task = managed(id) { return task.light }
        if id == AgentActivity.sample { return .lit }
        return desktop.canControl(id) ? .mine : .none
    }

    func screenSize(_ id: String) -> CGSize {
        if let task = managed(id) { return task.layout.area.size }
        if let r = recordingOn(id), r.screen == nil { return r.size }
        return recorder.desktopSize(id) ?? CGSize(width: 1512, height: 945)
    }
}

/// 最近一次的画面。换一处显示同一块屏时先垫上，新的采集出画面之前不黑一下。
@MainActor
enum Stills {
    private static var images: [String: CGImage] = [:]
    static func keep(_ image: CGImage?, _ id: String) { if let image { images[id] = image } }
    static func seed(_ layer: CALayer, _ id: String) { if layer.contents == nil, let image = images[id] { layer.contents = image } }
    static func prune(_ live: Set<String>) { images = images.filter { live.contains($0.key) } }
}

/// 一块屏的画面，只看不动。缩略图、菜单栏面板、提醒和小窗都用它。
struct ScreenPicture: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    var thumbnail = false

    var body: some View {
        if id == AgentActivity.sample { DemoPicture() }
        else if let task = m.managed(id) { ManagedPreview(task: task, thumbnail: thumbnail) }
        else { LiveTile(id: id, thumbnail: thumbnail) }
    }
}

/// 一段录制或一块自己的屏。缩略图每秒 5 帧，小窗每秒 30 帧。
struct LiveTile: View {
    let id: String
    var thumbnail = true
    @EnvironmentObject private var m: AppModel
    @State private var preview = Preview()

    var body: some View {
        LayerHost(layer: preview.layer)
            .task {
                preview.fill(thumbnail)
                Stills.seed(preview.layer, id)
                // 画面出不来就留着底色，别的信息照常能用
                guard let source = try? await m.recorder.previewSource(id), !Task.isCancelled else { return }
                let width: Int? = thumbnail ? 320 : nil
                try? await preview.start(source, fps: thumbnail ? 5 : 30, width: width)
                // 画面不动时一帧都不来：先截一张垫着；刚开始录时窗口可能还在就位，两秒后再垫一张
                Stills.keep(await preview.seed(source, width: width), id)
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { Stills.keep(await preview.seed(source, width: width), id) }
            }
            .onDisappear { preview.stop() }
    }
}

private extension OffstageKit.Preview {
    /// 缩略图的框比例固定，画面铺满它
    func fill(_ on: Bool) {
        layer.contentsGravity = on ? .resizeAspectFill : .resizeAspect
        layer.masksToBounds = true
    }
}

struct ManagedPreview: View {
    let task: DesktopOverview
    var state: DesktopState?
    var thumbnail = false

    var body: some View {
        ZStack {
            Theme.bezel
            TaskPicture(task: task, state: state, thumbnail: thumbnail)
                .id(task.id + "/" + task.layout.windows.map { String($0.id) }.joined(separator: "-"))
            if task.waiting, !thumbnail { Label(task.stateLabel, systemImage: "clock").foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 30).background(.black.opacity(0.42), in: Capsule()) }
        }
    }
}

private struct TaskPicture: View {
    let task: DesktopOverview
    let state: DesktopState?
    let thumbnail: Bool
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var preview = Preview()
    @State private var ready = false
    @State private var error: String?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LayerHost(layer: preview.layer).allowsHitTesting(false)
                if let error, !thumbnail {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.white).padding()
                } else if !thumbnail {
                    if task.phase == "running", let point = task.point {
                        let r = DesktopGeometry(task.layout.area.size).image(in: geo.size)
                        let at = CGPoint(x: r.minX + point.x * r.width / task.layout.area.width,
                                         y: r.minY + point.y * r.height / task.layout.area.height)
                        // 指针尖在左上角
                        AgentPointer().position(x: at.x + 8, y: at.y + 10)
                            .animation(still ? nil : .timingCurve(0.3, 0.7, 0.2, 1, duration: 0.35), value: at)
                    }
                    if ready, task.manual, let state { ManualSurface(task: task, state: state).id(task.generation) }
                }
            }.frame(width: geo.size.width, height: geo.size.height)
        }.task {
            do {
                preview.fill(thumbnail)
                Stills.seed(preview.layer, task.id)
                let source = try await model.desktops.monitor(task)
                try Task.checkCancellation()
                preview.onEnd = {
                    ready = false
                    error = L("画面已断开，请重新选择这块屏", "The picture ended. Select this screen again.")
                    state?.viewOnly()
                }
                let width: Int? = thumbnail ? 320 : nil
                try await preview.start(source, fps: thumbnail ? 5 : 30, width: width)
                try Task.checkCancellation()
                Stills.keep(await preview.seed(source, width: width), task.id)
                try Task.checkCancellation()
                ready = true
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription; state?.viewOnly() }
                else { preview.stop() }
            }
        }.onDisappear { preview.onEnd = nil; preview.stop() }
        // 接管时，应用打开的菜单也要看得见
        .task(id: task.manual && ready && !thumbnail) {
            guard task.manual, ready, !thumbnail else { return }
            var shown = Set<Int>()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                let menus = model.desktops.menus(task)
                guard menus != shown, let source = try? await model.desktops.monitor(task, with: menus) else { continue }
                shown = menus
                await preview.update(source)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if task.manual { state?.viewOnly() }
        }
    }
}

// MARK: 演示

/// 演示任务的画面：一个相册网页，Agent 一张张往后点。全是画出来的，不碰真实窗口。
struct DemoPicture: View {
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.6)) { time in
            let beat = Int(time.date.timeIntervalSinceReferenceDate / 1.6)
            GeometryReader { geo in
                let k = max(geo.size.width / 1512, geo.size.height / 945)
                ZStack(alignment: .topLeading) {
                    LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x3B4F6C)), Theme.bezel], startPoint: .topTrailing, endPoint: .bottomLeading)
                    DemoWindow(photo: beat / 2).frame(width: 1080 * k, height: 740 * k)
                        .shadow(color: .black.opacity(0.4), radius: 14 * k, y: 10 * k).offset(x: 216 * k, y: 84 * k)
                    let at = beat.isMultiple(of: 2) ? CGPoint(x: 760, y: 420) : CGPoint(x: 1196, y: 452)
                    AgentPointer(size: max(12, 34 * k)).offset(x: at.x * k, y: at.y * k)
                        .animation(still ? nil : .timingCurve(0.3, 0.7, 0.2, 1, duration: 0.75), value: beat)
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("演示画面：Agent 在相册网页里切换图片", "Demo: an agent changes photos on a gallery page"))
    }
}

/// 1080 × 740 的相册窗口，按给的大小缩放。
struct DemoWindow: View {
    let photo: Int
    private static let skies: [(UInt32, UInt32, UInt32, UInt32)] = [
        (0x5E9CC9, 0xD9E8EE, 0x4C8268, 0x235242), (0xE79A6E, 0xF8DDB0, 0x7C5A72, 0x3D3150), (0x7FA7D6, 0xEAF0F7, 0x8394B4, 0x475A80),
    ]

    var body: some View {
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / 1080, y: size.height / 740)
            func color(_ hex: UInt32) -> GraphicsContext.Shading { .color(Color(nsColor: NSColor(hex: hex))) }
            func box(_ r: CGRect, _ radius: CGFloat) -> Path { Path(roundedRect: r, cornerRadius: radius, style: .continuous) }
            ctx.clip(to: box(CGRect(x: 0, y: 0, width: 1080, height: 740), 14))
            ctx.fill(Path(CGRect(x: 0, y: 0, width: 1080, height: 740)), with: color(0xFFFFFF))
            ctx.fill(Path(CGRect(x: 0, y: 0, width: 1080, height: 44)), with: color(0xDDE2EA))
            for (i, c) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
                ctx.fill(Path(ellipseIn: CGRect(x: 18 + CGFloat(i) * 21, y: 16, width: 13, height: 13)), with: color(UInt32(c)))
            }
            ctx.fill(box(CGRect(x: 96, y: 10, width: 210, height: 44), 9), with: color(0xFFFFFF))
            ctx.draw(Text(verbatim: "Coastline").font(.system(size: 15)).foregroundColor(Theme.ink), at: CGPoint(x: 116, y: 27), anchor: .leading)
            ctx.fill(box(CGRect(x: 96, y: 54, width: 960, height: 28), 14), with: color(0xEEF1F5))
            ctx.draw(Text(verbatim: "coastline.test/photos").font(.system(size: 13)).foregroundColor(Color(nsColor: NSColor(hex: 0x59616E))),
                     at: CGPoint(x: 114, y: 68), anchor: .leading)
            ctx.draw(Text(verbatim: "Coastline").font(.system(size: 27, weight: .bold)).foregroundColor(Theme.ink), at: CGPoint(x: 60, y: 122), anchor: .leading)
            Self.scene(&ctx, CGRect(x: 60, y: 152, width: 960, height: 490), Self.skies[photo % 3], 14)
            ctx.fill(Path(ellipseIn: CGRect(x: 954, y: 373, width: 48, height: 48)), with: color(0xFFFFFF))
            ctx.draw(Text(Image(systemName: "chevron.right")).font(.system(size: 19, weight: .semibold)).foregroundColor(Theme.ink), at: CGPoint(x: 979, y: 397))
            ctx.draw(Text(verbatim: "\(photo % 3 + 1) / 3").font(.system(size: 16)).foregroundColor(Color(nsColor: NSColor(hex: 0x59616E))),
                     at: CGPoint(x: 60, y: 688), anchor: .leading)
            for i in 0..<3 {
                let r = CGRect(x: 818 + CGFloat(i) * 70, y: 667, width: 62, height: 42)
                if i == photo % 3 { ctx.stroke(box(r.insetBy(dx: -2, dy: -2), 8), with: .color(Theme.ink), lineWidth: 2.5) }
                Self.scene(&ctx, r, Self.skies[i], 6)
            }
        }
    }

    private static func scene(_ ctx: inout GraphicsContext, _ r: CGRect, _ c: (UInt32, UInt32, UInt32, UInt32), _ radius: CGFloat) {
        var g = ctx
        g.clip(to: Path(roundedRect: r, cornerRadius: radius, style: .continuous))
        func color(_ hex: UInt32) -> Color { Color(nsColor: NSColor(hex: hex)) }
        func hill(_ points: [(CGFloat, CGFloat)]) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: r.minX, y: r.maxY))
            var last = CGPoint(x: r.minX, y: r.minY + points[0].1 * r.height)
            p.addLine(to: last)
            for (x, y) in points.dropFirst() {
                let next = CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height), mid = (last.x + next.x) / 2
                p.addCurve(to: next, control1: CGPoint(x: mid, y: last.y), control2: CGPoint(x: mid, y: next.y))
                last = next
            }
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.closeSubpath()
            return p
        }
        g.fill(Path(r), with: .linearGradient(Gradient(colors: [color(c.0), color(c.1)]), startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        let sun = r.height * 0.13
        g.fill(Path(ellipseIn: CGRect(x: r.minX + r.width * 0.23, y: r.minY + r.height * 0.13, width: sun, height: sun)), with: .color(.white.opacity(0.92)))
        g.fill(hill([(0, 0.52), (0.25, 0.4), (0.55, 0.56), (0.8, 0.42), (1, 0.5)]), with: .color(color(c.2).opacity(0.72)))
        g.fill(Path(CGRect(x: r.minX, y: r.minY + r.height * 0.72, width: r.width, height: r.height * 0.28)), with: .color(color(c.0).opacity(0.85)))
        g.fill(hill([(0, 0.95), (0.3, 0.9), (0.62, 0.68), (0.85, 0.52), (1, 0.46)]), with: .color(color(c.3)))
    }
}

private struct ManualSurface: NSViewRepresentable {
    let task: DesktopOverview
    let state: DesktopState

    func makeNSView(context:Context) -> ManualView { ManualView(item:task,state:state) }
    func updateNSView(_ view:ManualView,context:Context) { view.item = task }
    static func dismantleNSView(_ view:ManualView,coordinator:()) { view.finish() }
}

private final class ManualView: NSView {
    var item: DesktopOverview
    private let state: DesktopState
    private var drag: Int?
    private var press: (id:Int,point:CGPoint,manner:VirtualInput.Manner)?
    private var menus: MenuTap?
    private var lastPoint = NSPoint.zero
    private lazy var composer = Composer(self,caret:{ [weak self] in NSRect(origin:self?.lastPoint ?? .zero,size:NSSize(width:1,height:16)) },
        send:{ [weak self] text in
            guard let self, let keyboard else { return }
            for piece in text.keystrokes { send(.text(piece),keyboard) }
        })
    override var inputContext: NSTextInputContext? { composer.context }
    /// 点过窗口后，短按 Esc 归应用，长按才结束操作
    private var escape: Task<Void,Never>?
    private var keyboard: Int?
    private var keys = Set<UInt16>()
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(item:DesktopOverview,state:DesktopState) {
        self.item = item
        self.state = state
        super.init(frame:.zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L("受管窗口操作区域","Managed window control area"))
        setAccessibilityIdentifier("offstage.task.canvas")
        menus = MenuTap(self,owns:{ [weak self] pid in self?.item.layout.windows.contains { $0.pid == pid } == true },
                        locate:{ [weak self] p in self?.global(p) })
    }
    required init?(coder:NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,.mouseMoved],owner:self)
        addTrackingArea(area)
        tracking = area
    }

    private func location(_ event:NSEvent) -> (Int,CGPoint)? {
        let local = convert(event.locationInWindow,from:nil)
        guard let point = DesktopGeometry(item.layout.area.size).point(local,in:bounds.size),
              let target = item.layout.windows.first(where: { $0.frame.contains(point) }),
              drag == nil || drag == target.id else { return nil }
        return (target.id,point)
    }

    @discardableResult private func send(_ action:VirtualInput.Action, _ id:Int, _ manner:VirtualInput.Manner = .init()) -> Bool {
        guard state.current == item.id, state.canControl(item.id), window?.isKeyWindow == true else { return false }
        do {
            try state.model.desktops.manualInput(action,window:id,on:item,manner:manner)
            return true
        } catch { state.model.notice = error.localizedDescription; return false }
    }

    private func manner(_ e:NSEvent, count:Int = 1) -> VirtualInput.Manner {
        var out = VirtualInput.Manner()
        out.button = [.rightMouseDown,.rightMouseUp].contains(e.type) ? .right : .left
        out.count = min(3,max(1,count))
        out.modifiers = CGEventFlags(rawValue:UInt64(e.modifierFlags.intersection([.command,.shift,.option,.control]).rawValue))
        return out
    }

    private func global(_ local:CGPoint) -> CGPoint? {
        let area = item.layout.area
        return DesktopGeometry(area.size).point(local,in:bounds.size).map { CGPoint(x:area.minX + $0.x,y:area.minY + $0.y) }
    }

    /// 任务窗口打开的菜单和弹出层是另一扇窗，不在任务登记的窗口里
    private func popup(_ e:NSEvent) -> (Windows.Surface,CGPoint)? {
        guard state.current == item.id, state.canControl(item.id), window?.isKeyWindow == true,
              let at = global(convert(e.locationInWindow,from:nil)) else { return nil }
        guard let found = Windows.at(at), found.layer != 0, item.layout.windows.contains(where: { $0.pid == found.pid }) else { return nil }
        return (found,at)
    }

    override func mouseMoved(with e:NSEvent) {
        if let (menu,at) = popup(e) { menu.take(e.cgEvent,at:at) }
        else if keys.isEmpty, let (id,p) = location(e) { send(.move(p),id) }
    }
    override func mouseDown(with e:NSEvent) {
        guard let (id,p) = location(e) else { release(); return }
        window?.makeFirstResponder(self)
        if keyboard != id { release() }
        guard send(.move(p),id) else { return }
        press = (id,p,manner(e,count:e.clickCount))
        lastPoint = convert(e.locationInWindow,from:nil)
        keyboard = id
        state.focused = id
    }
    /// 松手后按下、松开一起发，原因见 InputView
    private func sendPress() -> Bool {
        guard let press else { return true }
        self.press = nil
        guard send(.move(press.point),press.id), send(.down,press.id,press.manner) else { return false }
        drag = press.id
        return true
    }
    override func mouseDragged(with e:NSEvent) {
        guard let id = drag ?? press?.id, let (now,p) = location(e), now == id else { release(); return }
        if let press, hypot(press.point.x - p.x,press.point.y - p.y) <= 3 { return }
        if sendPress() { send(.move(p),id) }
    }
    override func mouseUp(with e:NSEvent) {
        guard sendPress(), let drag else { return }
        if !send(.up,drag) { release() }
        self.drag = nil
    }
    override func rightMouseDown(with e:NSEvent) {
        guard drag == nil, let (id,p) = location(e) else { return }
        window?.makeFirstResponder(self)
        if keyboard != id { release() }
        guard send(.move(p),id), send(.down,id,manner(e)) else { return }
        send(.up,id)
        keyboard = id
        state.focused = id
    }
    override func scrollWheel(with e:NSEvent) {
        if let (menu,at) = popup(e) { menu.take(e.cgEvent,at:at); return }
        guard let (id,p) = location(e), send(.move(p),id) else { return }
        let dx = Int32(clamping:Int(e.scrollingDeltaX.rounded()))
        let dy = Int32(clamping:Int(e.scrollingDeltaY.rounded()))
        if dx != 0 || dy != 0 { send(.scroll(dx,dy),id) }
    }
    override func keyDown(with e:NSEvent) {
        if !e.modifierFlags.contains(.command), keyboard != nil, composer.take(e) { return }
        if e.keyCode == 53 {
            guard keyboard != nil else { release(); state.viewOnly(); return }
            guard !e.isARepeat else { return }
            escape = Task { [weak self] in
                try? await Task.sleep(for:.milliseconds(800))
                if !Task.isCancelled { self?.release(); self?.state.viewOnly() }
            }
        }
        guard let keyboard, keyboard == state.focused else { return }
        if keys.contains(e.keyCode) { send(.keyUp(e.keyCode),keyboard); keys.remove(e.keyCode) }
        guard send(.keyDown(e.keyCode),keyboard,manner(e)) else { return }
        // 按着 ⌘ 时系统不报松开
        if e.modifierFlags.contains(.command) { send(.keyUp(e.keyCode),keyboard,manner(e)) } else { keys.insert(e.keyCode) }
    }
    override func performKeyEquivalent(with e:NSEvent) -> Bool {
        guard window?.firstResponder === self, keyboard != nil, e.modifierFlags.contains(.command), ![46,48].contains(e.keyCode) else { return false }
        keyDown(with:e)
        return true
    }
    override func keyUp(with e:NSEvent) {
        if e.keyCode == 53 { escape?.cancel() }
        if let keyboard, keys.remove(e.keyCode) != nil { send(.keyUp(e.keyCode),keyboard) }
    }
    override func resignFirstResponder() -> Bool { release(); return true }

    func finish() {
        release()
        menus?.stop()
        menus = nil
    }

    func release() {
        state.model.desktops.releaseManualInput(on:item)
        escape?.cancel()
        composer.cancel()
        press = nil
        drag = nil
        keyboard = nil
        keys.removeAll()
    }
}
