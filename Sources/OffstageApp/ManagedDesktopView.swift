import AppKit
import SwiftUI
import OffstageKit

extension DesktopOverview {
    var stateLabel: String {
        if inFlight && phase == "paused" { return L("暂停中","Pausing") }
        switch phase {
        case "running": return L("自动操作","Automated")
        case "manual": return L("你在操作","You have control")
        case "closing","retiring": return L("结束中","Ending")
        case "attention": return L("待处理","Needs attention")
        default: return L("已暂停","Paused")
        }
    }

    var detail: String {
        if manual { return L("退出后保持暂停","Leaving keeps it paused") }
        if inFlight && phase == "paused" { return L("等待当前操作结束","Waiting for the current action") }
        if phase == "closing" { return L("正在归还窗口和屏幕","Returning windows and display") }
        switch reason {
        case "PEER_EXIT": return L("等待应用退出","Waiting for the app to quit")
        case "PAUSED","MANUAL": return L("等待交还","Waiting for handback")
        case "HEARTBEAT_EXPIRED": return L("Agent 已断开，等待清理","Agent disconnected. Awaiting cleanup.")
        case "STILL_RUNNING","APP_STILL_OPEN": return L("先关闭测试实例，再重试清理","Close the test instance before retrying cleanup.")
        case "FOCUS_MISMATCH": return L("窗口焦点已变，请核对目标","Focus changed. Review the target.")
        case "OCCLUDED": return L("目标位置被遮挡","The target is covered.")
        case "RELEASE_UNKNOWN": return L("无法确认按键释放，请检查目标","Check the target for held input.")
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
}

struct ManagedDesktopView: View {
    @ObservedObject var state: DesktopState
    let task: DesktopOverview
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        let size = task.layout.area.size
        VStack(spacing:0) {
            HStack(spacing:6) {
                Image(systemName:"display")
                Text(task.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Pill.agent
                Text(verbatim:"\(Int(size.width)) × \(Int(size.height))").font(.system(size:11)).foregroundStyle(Theme.text2)
                Spacer()
                Button {
                    state.operate(task.recording ? .finishMovie : .record,on:task)
                } label: {
                    HStack(spacing:6) {
                        Image(systemName:task.recording ? "stop.fill":"circle.fill").font(.system(size:9)).foregroundStyle(Theme.red)
                        Text(task.recording ? L("停止录制","Stop recording") : L("录制","Record"))
                    }.font(.system(size:12,weight:.medium)).padding(.horizontal,10).frame(height:27)
                        .background(Theme.fill,in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain)
                    .disabled(task.inFlight || !task.canStop || (!task.recording && (task.phase != "running" || task.subscribed || state.focused == nil)))
                    .help(L("录制所选授权窗口，包含任务光标","Record the selected approved window with its task cursor"))
            }.padding(.horizontal,15).padding(.leading,state.expanded ? 76 : 0).frame(height:50)
            GeometryReader { geo in
                let frame = DesktopGeometry(size).image(in:geo.size)
                ManagedPreview(task:task,state:state)
                    .frame(width:frame.width,height:frame.height)
                    .clipShape(RoundedRectangle(cornerRadius:11))
                    .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(task.manual ? Theme.teal : Theme.line).allowsHitTesting(false))
                    .position(x:geo.size.width/2,y:geo.size.height/2)
            }.padding(.horizontal,14)
            HStack(spacing:7) {
                Circle().fill(task.phase == "running" ? Theme.teal : task.manual ? .blue : .orange).frame(width:8,height:8)
                VStack(alignment:.leading,spacing:2) {
                    Text(task.name + " · " + task.stateLabel).font(.system(size:12,weight:.semibold)).lineLimit(1)
                    Text([task.application,task.detail].filter { !$0.isEmpty }.joined(separator:" · "))
                        .font(.system(size:11)).foregroundStyle(Theme.text2).lineLimit(1).help(task.detail)
                }
                Spacer(minLength:1)
                if task.phase == "running" { action(L("暂停","Pause"),.pause) }
                if ["running","manual","paused"].contains(task.phase) {
                    if task.manual { action(L("退出操作","Leave control"),.leave) }
                    else { action(L("接管","Take over"),.takeOver,emphasis:true).disabled(task.layout.windows.isEmpty) }
                    if task.phase != "running" {
                        action(L("交还 Agent","Hand back"),.handBack,emphasis:true).disabled(task.inFlight)
                    }
                }
                action(task.phase == "attention" ? L("重试清理","Retry cleanup") : L("结束任务","End task"),.stop,danger:true)
                    .disabled(!task.canStop)
            }
            .padding(.horizontal,12).frame(height:47)
            .background(Theme.fill,in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(Theme.line))
            .padding(.horizontal,14).padding(.top,9)
            HStack(spacing:9) {
                Label(task.manual ? L("按 Esc 退出操作，Agent 保持暂停","Esc leaves control and keeps the agent paused") :
                        L("仅预览 · 断言截图不含光标","View only · Clean captures omit the cursor"),
                      systemImage:task.manual ? "cursorarrow" : "eye").lineLimit(1)
                Spacer()
                IconButton(symbol:"pip",kind:.bare,help:L("缩到监视窗","Show monitor")) {
                    state.viewOnly()
                    openWindow(id:"preview",value:task.id)
                    dismissWindow(id:"desktop")
                }
                IconButton(symbol:state.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           kind:.bare,help:state.expanded ? L("还原预览大小","Restore preview size") : L("放大预览","Enlarge preview")) {
                    state.expanded.toggle()
                }
            }.font(.system(size:11.5)).foregroundStyle(Theme.text2).padding(.horizontal,16).frame(height:36)
        }
    }
    private func action(_ label: String, _ op: DesktopService.OperatorAction, emphasis: Bool = false, danger: Bool = false) -> some View {
        Button { state.operate(op,on:task) } label: {
            Text(label).font(.system(size:12,weight:.medium)).foregroundStyle(danger ? Theme.red : emphasis ? Theme.tealInk : Theme.text)
                .padding(.horizontal,8).frame(height:27).background(emphasis ? Theme.tealTint : .clear,in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain).fixedSize()
            .accessibilityIdentifier("offstage.task." + String(describing:op))
    }
}

struct ManagedPreview: View {
    let task: DesktopOverview
    var state: DesktopState?
    var thumbnail = false
    var body: some View {
        ZStack {
            Theme.bezel
            if task.layout.windows.isEmpty {
                if !thumbnail { Label(L("等待目标窗口","Waiting for a window"),systemImage:"macwindow").foregroundStyle(.white) }
            } else {
                TaskPicture(task:task,state:state,thumbnail:thumbnail)
                    .id(task.id + "/" + task.layout.windows.map { String($0.id) }.joined(separator:"-"))
            }
        }
    }
}

private struct TaskPicture: View {
    let task: DesktopOverview
    let state: DesktopState?
    let thumbnail: Bool
    @EnvironmentObject private var model: AppModel
    @State private var preview = Preview()
    @State private var ready = false
    @State private var error: String?
    var body: some View {
        GeometryReader { geo in
            ZStack {
                LayerHost(layer:preview.layer).allowsHitTesting(false)
                if let error, !thumbnail {
                    Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.white).padding()
                } else if ready {
                    if !thumbnail, !task.manual, let point = task.point {
                        let r = DesktopGeometry(task.layout.area.size).image(in:geo.size)
                        Image(systemName:"cursorarrow").font(.system(size:19, weight:.bold)).foregroundStyle(Theme.cyan)
                            .shadow(color:.black,radius:1).allowsHitTesting(false)
                            .position(x:r.minX + point.x*r.width/task.layout.area.width + 6,
                                      y:r.minY + point.y*r.height/task.layout.area.height + 9)
                    }
                    if task.manual, let state {
                        ManualSurface(task:task,state:state).id(task.generation)
                    }
                } else if !thumbnail { ProgressView().controlSize(.small) }
            }.frame(width:geo.size.width,height:geo.size.height)
        }.task {
            do {
                let source = try await model.desktops.monitor(task)
                try Task.checkCancellation()
                preview.onEnd = {
                    ready = false
                    error = L("预览已断开，请重新选择任务","Preview ended. Select the task again.")
                    state?.viewOnly()
                }
                let width: Int? = thumbnail ? 240 : nil
                try await preview.start(source,fps:thumbnail ? 5 : 30,width:width)
                try Task.checkCancellation()
                await preview.seed(source,width:width)
                try Task.checkCancellation()
                ready = true
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription; state?.viewOnly() }
                else { preview.stop() }
            }
        }.onDisappear { preview.onEnd = nil; preview.stop() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in
            if task.manual { state?.viewOnly() }
        }
    }
}

private struct ManualSurface: NSViewRepresentable {
    let task: DesktopOverview
    let state: DesktopState

    func makeNSView(context:Context) -> ManualView { ManualView(item:task,state:state) }
    func updateNSView(_ view:ManualView,context:Context) { view.item = task }
    static func dismantleNSView(_ view:ManualView,coordinator:()) { view.release() }
}

private final class ManualView: NSView {
    var item: DesktopOverview
    private let state: DesktopState
    private var drag: Int?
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

    @discardableResult private func send(_ action:VirtualInput.Action, _ id:Int) -> Bool {
        guard state.current == item.id, state.canControl(item.id), window?.isKeyWindow == true else { return false }
        do {
            try state.model.desktops.manualInput(action,window:id,on:item)
            return true
        } catch { state.model.notice = error.localizedDescription; return false }
    }

    override func mouseMoved(with e:NSEvent) {
        if keys.isEmpty, let (id,p) = location(e) { send(.move(p),id) }
    }
    override func mouseDown(with e:NSEvent) {
        guard let (id,p) = location(e) else { release(); return }
        window?.makeFirstResponder(self)
        if keyboard != id { release() }
        guard send(.move(p),id), send(.down,id) else { return }
        drag = id
        keyboard = id
        state.focused = id
    }
    override func mouseDragged(with e:NSEvent) {
        guard let drag, let (id,p) = location(e), drag == id else { release(); return }
        send(.move(p),id)
    }
    override func mouseUp(with e:NSEvent) {
        guard let drag else { return }
        if !send(.up,drag) { release() }
        self.drag = nil
    }
    override func scrollWheel(with e:NSEvent) {
        guard let (id,p) = location(e), send(.move(p),id) else { return }
        let dx = Int32(clamping:Int(e.scrollingDeltaX.rounded()))
        let dy = Int32(clamping:Int(e.scrollingDeltaY.rounded()))
        if dx != 0 || dy != 0 { send(.scroll(dx,dy),id) }
    }
    override func keyDown(with e:NSEvent) {
        if e.keyCode == 53 { release(); state.viewOnly(); return }
        guard let keyboard, keyboard == state.focused, !e.isARepeat,
              e.modifierFlags.intersection([.command,.control,.option]).isEmpty else { return }
        if e.modifierFlags.contains(.shift), let text = e.characters, !text.isEmpty {
            send(.text(text),keyboard)
        } else if send(.keyDown(e.keyCode),keyboard) { keys.insert(e.keyCode) }
    }
    override func keyUp(with e:NSEvent) {
        if let keyboard, keys.remove(e.keyCode) != nil { send(.keyUp(e.keyCode),keyboard) }
    }
    override func resignFirstResponder() -> Bool { release(); return true }

    func release() {
        state.model.desktops.releaseManualInput(on:item)
        drag = nil
        keyboard = nil
        keys.removeAll()
    }
}
