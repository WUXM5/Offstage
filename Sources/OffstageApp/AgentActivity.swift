import AppKit
import SwiftUI
import OffstageKit

/// Only a verified, bound session starts work. Rebinding and handing back the
/// same session must not show another notification.
struct TaskStarts {
    private var seen = Set<String>()
    func started(_ id: String) -> Bool { seen.contains(id) }
    mutating func update(live: Set<String>, ready: [String]) -> [String] {
        seen.formIntersection(live)
        return ready.filter { live.contains($0) && seen.insert($0).inserted }
    }
}

@MainActor
final class PassivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect, title: String, monitor: Bool = false) {
        super.init(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        isMovable = monitor
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = monitor ? .floating : .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        animationBehavior = .none
        acceptsMouseMovedEvents = true
    }

    /// A panel that is only ordered out stays, and its content goes on following the model. Each command that starts then costs
    /// WindowServer a port, as `showLater` says.
    func discard() {
        contentView = nil
        close()
    }

    /// from：从屏幕上这个位置长出来，画面看着是连续放大的。
    func present(from start: NSRect? = nil) {
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let target = frame
        if let start, motion {
            setFrame(start, display: true)
            orderFrontRegardless()
            fly(to: target)
            return
        }
        alphaValue = 0
        if motion { setFrameOrigin(NSPoint(x:target.minX,y:target.minY + 9)) }
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { animation in
            animation.duration = motion ? 0.21 : 0.12
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            if motion { animator().setFrame(target, display:true) }
        }
    }

    func fly(to target: NSRect, then done: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { animation in
            animation.duration = 0.34
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            animator().setFrame(target, display: true)
        } completionHandler: {
            Task { @MainActor in done?() }
        }
    }
}

final class PassiveHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
}

/// Animate the contents without changing the panel's hit area or taking key focus.
private struct ActivityEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var expanded = false

    func body(content: Content) -> some View {
        content.scaleEffect(expanded || reduced ? 1 : 0.91, anchor:.topTrailing)
            .onAppear {
                withAnimation(.easeOut(duration:0.26)) { expanded = true }
            }
    }
}

struct NoticeLifetime {
    var remaining: TimeInterval = 6
    var last: TimeInterval
    mutating func expired(at now: TimeInterval, hovering: Bool) -> Bool {
        if !hovering { remaining -= max(0, now - last) }
        last = now
        return remaining <= 0
    }
}

@MainActor
final class AgentActivity {
    unowned let model: AppModel
    /// 演示任务的编号，和真任务一样能进小窗和主窗口
    nonisolated static let sample = "offstage-demo"
    private var starts = TaskStarts()
    private var banner: PassivePanel?
    private var owner: String?
    private var clock: Task<Void,Never>?
    private var demo: Task<Void,Never>?
    private var monitors: [String:PassivePanel] = [:]
    init(model: AppModel) { self.model = model }

    func update(previous: [DesktopOverview], tasks: [DesktopOverview]) {
        let live = Set(tasks.map(\.id))
        let ready = tasks.filter { $0.phase == "running" && ($0.command || !$0.layout.windows.isEmpty) }
        let finished = previous.last { !live.contains($0.id) && starts.started($0.id) }
        let new = starts.update(live:live, ready:ready.map(\.id))
        for task in previous where !live.contains(task.id) { closeMonitor(task.id) }
        if let owner, owner != Self.sample, !ready.contains(where: { $0.id == owner }) { dismiss() }
        if let finished {
            model.lastTask = finished.name
            model.say(finished.name + L(" 已结束，结果在 Agent 会话里", " ended. See the result in your agent session."))
        }
        for item in ready where new.contains(item.id) {
            if model.showDemo { endExample() }
            model.lastTask = nil
            if item.command { showLater(item.id) } else if model.bannerEnabled { show(item) }
        }
    }

    /// A panel that is made while a program starts costs WindowServer a port for good (26.6.2), and a command starts its first one
    /// right away. Nobody can read about one that is over in a moment either.
    private func showLater(_ id: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let model = self?.model, model.bannerEnabled, let task = model.desktops.overview.first(where: { $0.id == id && $0.phase == "running" }) else { return }
            self?.show(task)
        }
    }

    /// 自己的屏移除了、录完了，对应的小窗跟着关
    func prune(_ live: [String]) {
        for key in Array(monitors.keys) where !live.contains(key) { closeMonitor(key) }
    }

    func tryExample() {
        guard model.tasks.isEmpty else { return }
        demo?.cancel()
        model.showDemo = true
        model.lastTask = nil
        show(nil)
        demo = Task { [weak self] in
            var rest = 25
            while rest > 0 {
                try? await Task.sleep(for:.seconds(1))
                guard !Task.isCancelled, let self else { return }
                // 正看着的时候不收走
                let watching = self.monitors[Self.sample] != nil || (self.model.desktop.visible && self.model.desktop.current == Self.sample)
                if !watching { rest -= 1 }
            }
            self?.endExample()
        }
    }

    func endExample() {
        demo?.cancel()
        if owner == Self.sample { dismiss() }
        closeMonitor(Self.sample)
        model.showDemo = false
    }

    static func placement(in visible: CGRect, size: CGSize, pointer: CGPoint) -> CGRect {
        var frame = CGRect(x:visible.maxX - size.width - 16, y:visible.maxY - size.height - 14,
                           width:size.width,height:size.height)
        // Never put a new click target underneath a stationary user's pointer.
        if frame.insetBy(dx:-14,dy:-14).contains(pointer) {
            frame.origin.y -= size.height + 26
        }
        return frame
    }

    /// 小窗从右下角往上摞，摞不下就往左挪一列。
    static func corner(in visible: CGRect, size: CGSize, others: [CGRect]) -> CGRect {
        var frame = CGRect(x: visible.maxX - size.width - 36, y: visible.minY + 36, width: size.width, height: size.height)
        for _ in 0..<12 {
            guard let hit = others.first(where: { $0.insetBy(dx: -8, dy: -8).intersects(frame) }) else { break }
            frame.origin.y = hit.maxY + 16
            if frame.maxY > visible.maxY {
                frame.origin = CGPoint(x: max(visible.minX + 16, frame.minX - size.width - 16), y: visible.minY + 36)
            }
        }
        return frame
    }

    private var screen: NSScreen? {
        let real = NSScreen.screens.filter { !VirtualScreen.owns($0) }
        return real.first(where:{ $0.frame.contains(NSEvent.mouseLocation) }) ?? real.first
    }

    private func show(_ item: DesktopOverview?) {
        guard let screen else { return }
        dismiss()
        let id = item?.id ?? Self.sample
        let window = item?.layout.windows.first
        let app = item.flatMap { $0.application.isEmpty ? nil : $0.application } ?? (item == nil ? L("演示", "Demo") : L("测试窗口","Test window"))
        let notice = AgentNotice(id:id, name:model.screenName(id), application:app, pid:window?.pid,
            preview:{ [weak self] in self?.preview(id) }, dismiss:{ [weak self] in self?.dismiss() }).environmentObject(model)
        let size = NSHostingView(rootView:notice).fittingSize
        let frame = Self.placement(in:screen.visibleFrame,size:size,pointer:NSEvent.mouseLocation)
        guard screen.visibleFrame.contains(frame) else { return }
        let panel = PassivePanel(frame:frame,title:"Offstage · Agent")
        panel.contentView = PassiveHost(rootView:notice.frame(width:size.width,height:size.height).modifier(ActivityEntrance()))
        panel.setFrame(frame,display:false)
        owner = id
        banner = panel
        panel.present()
        clock = Task { [weak self,weak panel] in
            var timer = NoticeLifetime(last:ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled {
                try? await Task.sleep(for:.milliseconds(100))
                guard !Task.isCancelled, let panel, self?.banner === panel else { return }
                if timer.expired(at:ProcessInfo.processInfo.systemUptime,hovering:panel.frame.contains(NSEvent.mouseLocation)) {
                    self?.dismiss()
                    return
                }
            }
        }
    }

    func dismiss() {
        clock?.cancel()
        clock = nil
        owner = nil
        guard let panel = banner else { return }
        banner = nil
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { motion in
            motion.duration = 0.14
            panel.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in panel.discard() }
        }
    }

    func closeMonitor(_ id: String) {
        monitors.removeValue(forKey:id)?.discard()
    }

    /// 打开小窗。不抢前台，正在打的字不受影响。from 是画面现在在屏幕上的位置。
    func preview(_ id: String, from start: NSRect? = nil) {
        guard let screen, model.desktopIDs.contains(id) else { return }
        var start = start
        if id == owner {
            if let banner {
                start = NSRect(x:banner.frame.minX + AgentNotice.inset.width, y:banner.frame.midY - AgentNotice.picture.height / 2,
                               width:AgentNotice.picture.width, height:AgentNotice.picture.height)
            }
            dismiss()
        }
        if let panel = monitors[id] { panel.orderFrontRegardless(); return }
        let visible = screen.visibleFrame, size = model.screenSize(id)
        let ratio = size.width / max(size.height,1)
        let width = min(440, visible.width * 0.5, visible.height * 0.6 * ratio)
        let frame = Self.corner(in:visible, size:CGSize(width:width,height:(width / ratio).rounded()), others:monitors.values.map(\.frame))
        let panel = PassivePanel(frame:frame,title:L("Offstage 小窗","Offstage small window"),monitor:true)
        let body = SmallWindow(id:id, ratio:ratio, close:{ [weak self] in self?.closeMonitor(id) },
                               pin:{ [weak panel] pinned in panel?.level = pinned ? .floating : .normal },
                               expand:{ [weak self] control in self?.expand(id, control:control) }).environmentObject(model)
        let host = PassiveHost(rootView:body)
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame,display:false)
        monitors[id] = panel
        panel.present(from:start)
    }

    /// 小窗放大成主窗口：主窗口在底下打开，小窗飞到它的画面上再收掉。
    func expand(_ id: String, control: Bool) {
        let panel = monitors.removeValue(forKey:id)
        model.openStage(id, control:control)
        guard let panel, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { panel?.discard(); return }
        panel.ignoresMouseEvents = true
        Task {
            for _ in 0..<30 {
                try? await Task.sleep(for:.milliseconds(16))
                if let target = model.desktop.pictureOnScreen {
                    panel.fly(to:target) { panel.discard() }
                    return
                }
            }
            panel.discard()
        }
    }

    /// 主窗口缩成小窗
    func shrink(_ id: String) {
        preview(id, from:model.desktop.pictureOnScreen)
    }
}

/// 任务开始时右上角的提醒：实时画面、任务名、应用。点它看小窗。
private struct AgentNotice: View {
    static let picture = CGSize(width:92,height:58)
    static let inset = CGSize(width:14,height:12)
    let id: String
    let name: String
    let application: String
    let pid: pid_t?
    let preview: () -> Void
    let dismiss: () -> Void
    @EnvironmentObject private var m: AppModel

    var body: some View {
        HStack(spacing:6) {
            Button(action:preview) {
                HStack(spacing:14) {
                    ScreenPicture(id:id,thumbnail:true).frame(width:Self.picture.width,height:Self.picture.height)
                        .modifier(Framed(light:m.light(id),radius:5,small:true))
                    VStack(alignment:.leading,spacing:3) {
                        Text(name).font(.system(size:13,weight:.semibold)).lineLimit(1).truncationMode(.middle)
                        HStack(spacing:5) {
                            if let pid { AppIcon(pid:pid,size:14) }
                            Text(application).font(.system(size:12)).foregroundStyle(Theme.text2).lineLimit(1)
                        }
                    }.frame(minWidth:120,maxWidth:230,alignment:.leading).fixedSize(horizontal:true,vertical:false).padding(.trailing,10)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(L("看画面：","Watch ") + name).accessibilityIdentifier("notice.body")
            Key(symbol:"xmark",kind:.small,label:L("收起，任务继续","Dismiss. The task continues."),id:"notice.dismiss",action:dismiss)
        }
        .foregroundStyle(Theme.text)
        .padding(.leading,Self.inset.width).padding(.trailing,10).padding(.vertical,Self.inset.height)
        .background(Theme.pop).background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius:16,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:16,style:.continuous).strokeBorder(Theme.dyn(0x000000,0xFFFFFF,0.08,0.24),lineWidth:0.5))
    }
}
