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

    func present() {
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let target = frame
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
}

final class PassiveHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
}

/// Animate the contents without changing the panel's hit area or taking key focus.
private struct ActivityEntrance: ViewModifier {
    let monitor: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var expanded = false

    func body(content: Content) -> some View {
        content.scaleEffect(expanded || reduced ? 1 : (monitor ? 0.88 : 0.91), anchor:.topTrailing)
            .onAppear {
                withAnimation(.easeOut(duration:monitor ? 0.33 : 0.26)) { expanded = true }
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
    private var starts = TaskStarts()
    private var banner: PassivePanel?
    private var owner: String?
    private var clock: Task<Void,Never>?
    private var demo: Task<Void,Never>?
    private var monitors: [String:PassivePanel] = [:]
    private let sample = "offstage-demo"
    init(model: AppModel) { self.model = model }

    func update(previous: [DesktopOverview], tasks: [DesktopOverview]) {
        let live = Set(tasks.map(\.id))
        let ready = tasks.filter { $0.phase == "running" && !$0.layout.windows.isEmpty }
        let finished = previous.last { !live.contains($0.id) && starts.started($0.id) }
        let new = starts.update(live:live, ready:ready.map(\.id))
        for key in Array(monitors.keys) where key != sample && !live.contains(key) { closeMonitor(key) }
        if let owner, owner != sample, !ready.contains(where: { $0.id == owner }) { dismiss() }
        if let finished { model.lastTask = finished.name }
        for item in ready where new.contains(item.id) {
            if model.showDemo { endExample() }
            model.lastTask = nil
            if model.bannerEnabled { show(item) }
        }
    }

    func tryExample() {
        guard model.tasks.isEmpty else { return }
        demo?.cancel()
        model.showDemo = true
        model.lastTask = nil
        if model.bannerEnabled { show(nil) }
        demo = Task { [weak self] in
            try? await Task.sleep(for:.seconds(25))
            guard !Task.isCancelled, let self else { return }
            self.endExample()
        }
    }

    func endExample() {
        demo?.cancel()
        if owner == sample { dismiss() }
        closeMonitor(sample)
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

    private var screen: NSScreen? {
        let real = NSScreen.screens.filter { !VirtualScreen.owns($0) }
        return real.first(where:{ $0.frame.contains(NSEvent.mouseLocation) }) ?? real.first
    }

    private func show(_ item: DesktopOverview?) {
        guard let screen else { return }
        dismiss()
        let id = item?.id ?? sample
        let name = item?.name ?? L("图片切换测试","Gallery test")
        let app = item.flatMap { $0.application.isEmpty ? nil : $0.application } ??
            (item == nil ? "Safari" : L("测试窗口","Test window"))
        let icon = item?.layout.windows.first.flatMap { NSRunningApplication(processIdentifier:$0.pid)?.icon }
        let display = item.map { model.screenName($0.screen) } ?? L("虚拟屏 1","Display 1")
        let size = CGSize(width:Lang.zh ? 356 : 394, height:68)
        let frame = Self.placement(in:screen.visibleFrame,size:size,pointer:NSEvent.mouseLocation)
        guard screen.visibleFrame.contains(frame) else { return }
        let panel = PassivePanel(frame:frame,title:"Offstage · Agent")
        let notice = AgentNotice(name:name, application:app, icon:icon, display:display, sample:item == nil,
            preview:{ [weak self] in self?.preview(id) }, dismiss:{ [weak self] in self?.dismiss() })
        panel.contentView = PassiveHost(rootView:notice.frame(width:size.width,height:size.height)
            .modifier(ActivityEntrance(monitor:false)))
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
            Task { @MainActor in panel.orderOut(nil) }
        }
    }

    func closeMonitor(_ id: String) {
        monitors.removeValue(forKey:id)?.orderOut(nil)
    }

    func preview(_ id: String? = nil) {
        let key = id ?? sample
        guard let screen, key == sample ? model.showDemo : model.managed(key) != nil else { return }
        if key == owner { dismiss() }
        if let panel = monitors[key] { panel.orderFrontRegardless(); return }
        let visible = screen.visibleFrame
        let area = model.managed(key)?.layout.area.size ?? CGSize(width:16,height:9)
        let ratio = area.width / max(area.height,1)
        let width = min(770,visible.width * 0.7,(visible.height - 140) * ratio)
        let frame = NSRect(x:visible.maxX - width - 32,y:visible.maxY - width / ratio - 115,width:width,height:width / ratio + 76)
        let panel = PassivePanel(frame:frame,title:L("Offstage 只读预览","Offstage read-only preview"),monitor:true)
        let body = ActivityMonitor(id:key,close:{ [weak self] in self?.closeMonitor(key) },
                                   pin:{ [weak panel] pinned in panel?.level = pinned ? .floating : .normal })
            .environmentObject(model).frame(width:frame.width,height:frame.height)
        panel.contentView = PassiveHost(rootView:body.modifier(ActivityEntrance(monitor:true)))
        panel.setFrame(frame,display:false)
        monitors[key] = panel
        panel.present()
    }
}

private struct AgentNotice: View {
    let name: String
    let application: String
    let icon: NSImage?
    let display: String
    let sample: Bool
    let preview: () -> Void
    let dismiss: () -> Void
    private var caption: String {
        if sample { return L("Agent 正在测试图片切换","Agent is testing the gallery") }
        return L("Agent 正在运行 \(name)","Agent running \(name)")
    }

    var body: some View {
        HStack(spacing:7) {
            Button(action:preview) {
                HStack(spacing:10) {
                    Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:42,height:42)
                        .overlay(alignment:.bottomTrailing) {
                            Circle().fill(Theme.dyn(0x28986B,0x6DDDB0)).frame(width:10,height:10)
                                .overlay(Circle().stroke(Theme.dyn(0xF4F8FB,0x253447),lineWidth:2))
                        }
                    VStack(alignment:.leading,spacing:4) {
                        ViewThatFits(in:.horizontal) {
                            Text(caption).fixedSize()
                            HStack(spacing:4) {
                                Text(verbatim:"Agent ·").fixedSize()
                                Text(name).truncationMode(.middle).minimumScaleFactor(0.92)
                            }
                        }
                        .font(.system(size:14,weight:.semibold)).lineLimit(1)
                        .accessibilityLabel(caption)
                        HStack(spacing:5) {
                            if let icon { Image(nsImage:icon).resizable().frame(width:15,height:15) }
                            Text(application).lineLimit(1)
                            Text("·")
                            Text(sample ? L("演示","Demo") : display).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        }.font(.system(size:12)).foregroundStyle(Theme.dyn(0x506174,0xC1CFDF)).minimumScaleFactor(0.87)
                    }
                    Spacer(minLength:0)
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }.help(name + " · " + application + " · " + display).accessibilityIdentifier("notice.body")
            Button(action:preview) {
                Label(L("预览","Preview"),systemImage:"eye").font(.system(size:12.5,weight:.semibold))
                    .foregroundStyle(Theme.dyn(0x355676,0xEDF6FF))
                    .padding(.horizontal,11).frame(height:29)
                    .background(Theme.dyn(0xFFFFFF,0xFFFFFF,0.8,0.12),in:RoundedRectangle(cornerRadius:10))
                    .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(Theme.line))
            }.fixedSize().accessibilityIdentifier("notice.preview")
            Button(action:dismiss) {
                Image(systemName:"xmark").font(.system(size:11.5,weight:.medium)).foregroundStyle(Theme.text2)
                    .frame(width:24,height:24).contentShape(Rectangle())
            }.accessibilityLabel(L("收起提醒，任务继续","Dismiss and keep running"))
                .accessibilityIdentifier("notice.dismiss")
        }
        .buttonStyle(.plain).foregroundStyle(Theme.dyn(0x162436,0xF5F9FD))
        .padding(.leading,13).padding(.trailing,10).frame(maxHeight:.infinity)
        .background(LinearGradient(colors:[Theme.dyn(0xFBFDFF,0x29384A,0.93,0.94),Theme.dyn(0xEFF4F9,0x18222F,0.91,0.94)],startPoint:.topLeading,endPoint:.bottomTrailing))
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius:18))
        .overlay(RoundedRectangle(cornerRadius:18).strokeBorder(.white.opacity(0.35)))
    }
}

struct ActivityDetails: View {
    let task: DesktopOverview
    var compact = false
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack(spacing:5) {
                TimelineView(.periodic(from:.now,by:1)) { tick in
                    Text(clockText(tick.date.timeIntervalSince(task.opened))).monospacedDigit()
                }.fixedSize()
                if !task.application.isEmpty { Text(task.application).lineLimit(1) }
                if !compact { Text(task.detail).lineLimit(1).truncationMode(.middle) }
            }
            if compact { Text(task.detail).lineLimit(1) }
            if let report = task.progress {
                HStack(spacing:6) {
                    Text(L("Agent 上报","Agent report"))
                    ProgressView(value:Double(report.completed),total:Double(report.total)).frame(maxWidth:105)
                    Text(verbatim:"\(report.completed) / \(report.total)").monospacedDigit()
                }.fixedSize(horizontal:false,vertical:true)
            }
        }.font(.system(size:11)).help(task.detail)
    }
}

// NSWindow.performDrag can consume typing in the foreground app for the
// duration of a drag, even when this panel never becomes key. Move only
// this window in response to its own mouse events.
private struct MonitorDragRegion: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { false }
        private var anchor: NSPoint?
        override func mouseDown(with event: NSEvent) {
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

    func updateNSView(_ view: Handle, context: Context) {}
}

struct ActivityMonitor: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    let close: () -> Void
    let pin: (Bool) -> Void
    @State private var pinned = true
    var body: some View {
        let task = m.managed(id)
        VStack(spacing:0) {
            HStack(spacing:9) {
                Button(action:close) { Image(systemName:"xmark").frame(width:22,height:22) }
                    .accessibilityLabel(L("关闭预览","Close preview")).accessibilityIdentifier("notice.monitor.close")
                HStack(spacing: 9) {
                    Text(task?.name ?? L("图片切换测试 · 演示","Gallery test · Demo")).fontWeight(.medium).lineLimit(1)
                    Pill.agent
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .overlay { MonitorDragRegion() }
                if let task {
                    Button(L("接管","Take over")) { close(); m.showOverview(task,control:true) }
                        .foregroundStyle(Theme.cyan).disabled(task.manual || task.layout.windows.isEmpty)
                    Button { close(); m.showOverview(task) } label: {
                        Label(L("总览","Overview"),systemImage:"square.grid.2x2")
                    }.accessibilityIdentifier("notice.overview")
                }
                Button { pinned.toggle(); pin(pinned) } label: {
                    Image(systemName:pinned ? "pin.fill":"pin").frame(width:23,height:23)
                }.accessibilityLabel(L("置顶","Keep on top"))
            }.padding(.horizontal,10).frame(height:36)
            ZStack(alignment:.bottomTrailing) {
                if let task { ManagedPreview(task:task).allowsHitTesting(false) }
                else if m.showDemo {
                    TimelineView(.periodic(from:.now,by:3)) { time in
                        let phase = Int(time.date.timeIntervalSinceReferenceDate / 3) % 3
                        ZStack {
                            LinearGradient(colors:[Theme.mist,Theme.bezel],startPoint:.topLeading,endPoint:.bottomTrailing)
                            VStack(spacing:14) {
                                Image(systemName:["mountain.2","water.waves","sunset"][phase]).font(.system(size:60))
                                Text(L("图片切换演示","Photo navigation demo") + "   \(phase + 1) / 3")
                            }
                        }
                    }
                }
                Label(L("仅预览","View only"),systemImage:"eye").font(.caption)
                    .padding(5).background(.black.opacity(0.55),in:Capsule()).padding(7)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
                .overlay { MonitorDragRegion() }
            HStack {
                if let task {
                    Text(task.stateLabel).foregroundStyle(Theme.cyan)
                    ActivityDetails(task:task)
                } else {
                    Text(L("示例 · 不会操作真实窗口","Demo · No real window is controlled"))
                }
                Spacer()
            }.padding(.horizontal,12).frame(height:40)
                .overlay { MonitorDragRegion() }
        }
        .font(.system(size:12)).buttonStyle(.plain).foregroundStyle(.white)
        .background(Theme.bezel).environment(\.colorScheme,.dark)
        .clipShape(RoundedRectangle(cornerRadius:15))
        .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(Theme.cyan.opacity(0.45)))
    }
}

struct ManagedTaskCard: View {
    @EnvironmentObject var model: AppModel
    let task: DesktopOverview
    let overview: () -> Void
    var body: some View {
        VStack(spacing:6) {
            HStack {
                Text(task.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Pill.agent
                Spacer(minLength:0)
                Text(task.stateLabel).font(.caption).foregroundStyle(task.phase == "running" ? Theme.greenText : Theme.amberText)
            }
            HStack(spacing:10) {
                Button(action:preview) {
                    ZStack {
                        Theme.bezel
                        if model.panelVisible { ManagedPreview(task:task,thumbnail:true) }
                    }.frame(width:80,height:46).clipShape(RoundedRectangle(cornerRadius:6))
                }.buttonStyle(.plain).accessibilityLabel(L("预览","Preview"))
                ActivityDetails(task:task,compact:true).foregroundStyle(Theme.text2)
                Spacer(minLength:0)
            }
            HStack {
                Text(model.screenName(task.screen)).font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
                Spacer()
                Button(action:preview) { Label(L("预览","Preview"),systemImage:"eye") }
                    .accessibilityIdentifier("agent.preview")
                Button(action:overview) { Label(L("总览","Overview"),systemImage:"square.grid.2x2") }
                    .accessibilityIdentifier("agent.overview")
            }.controlSize(.small)
        }.padding(9).background(Theme.card,in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(Theme.line))
    }

    private func preview() {
        afterClosingMenu { model.activity.preview(task.id) }
    }
}
