import AppKit
import SwiftUI
import OffstageKit

/// 主窗口。左边是所有的屏，右边是选中那块的画面，底下一条控制条。
struct StageView: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel

    var body: some View {
        HStack(spacing: 0) {
            if !state.expanded { Rail(state: state).frame(width: 196).zIndex(1) }
            Group {
                if let id = state.current { Viewer(state: state, id: id).id(id) } else { MacView(state: state) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 13)).foregroundStyle(Theme.text)
        .frame(minWidth: 900, minHeight: 600)
        .background(Theme.bg)
        .ignoresSafeArea(.container, edges: .top)
        .background(StageWindow(state: state, wide: state.expanded, ratio: ratio))
        .background(TallTitleBar())
        // 在控制条上面，不盖住按键
        .overlay(alignment: .bottom) { Toast().padding(.bottom, 100).padding(.leading, state.expanded ? 0 : 196) }
        .modifier(Prompts(state: state))
        .onAppear { state.appear() }
        .onDisappear { state.disappear() }
        .onChange(of: m.byAgent) { state.sync() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in state.reload() }
        .background {
            Group {
                // 操作时 ⌘R 归应用
                Button("") { state.reload() }.keyboardShortcut("r").disabled(state.controlling)
                // 焦点在哪都管用：先退出操作，再清掉选中，再还原画面
                Button("") {
                    if state.controlling { state.viewOnly() }
                    else if !m.selected.isEmpty { m.selected = [] }
                    else { state.expanded = false }
                }.keyboardShortcut(.cancelAction)
            }.opacity(0).accessibilityHidden(true)
        }
        .task(id: shouldPoll) {
            guard shouldPoll else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled, !m.busy {
                    m.recorder.discoverDesktopWindows()
                    state.updateLayout()
                }
            }
        }
    }

    private var ratio: CGFloat {
        let size = state.current.map(m.screenSize) ?? CGSize(width: 16, height: 10)
        return size.width / max(1, size.height)
    }

    private var shouldPoll: Bool {
        state.exposed && (!m.screens.isEmpty || state.current != nil)
    }
}

/// 只看主窗口自己：被遮住时停掉预览；放大画面时把窗口撑大，还原时缩回去。
private struct StageWindow: NSViewRepresentable {
    let state: DesktopState
    let wide: Bool
    let ratio: CGFloat

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.state = state
        view.fit(wide, ratio)
    }

    final class Probe: NSView {
        weak var state: DesktopState?
        private var wide = false
        private var normal: NSRect?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notes = NotificationCenter.default
            notes.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            guard let window else { return }
            notes.addObserver(self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            changed()
        }

        @objc private func changed() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                state?.setExposed(window.occlusionState.contains(.visible))
            }
        }

        func fit(_ wide: Bool, _ ratio: CGFloat) {
            guard wide != self.wide else { return }
            self.wide = wide
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, !window.styleMask.contains(.fullScreen), let room = window.screen?.visibleFrame else { return }
                var next = window.frame
                if wide {
                    normal = next
                    // 画面撑到屏幕放得下的最大，四周只留标题栏和控制条
                    let width = max(next.width, min(room.width - 24, (room.height - 16 - 148) * ratio + 72))
                    let height = max(next.height, min(room.height - 16, 148 + (width - 72) / ratio))
                    next = NSRect(x: next.midX - width / 2, y: next.maxY - height, width: width, height: height)
                    next.origin.x = min(max(room.minX, next.minX), room.maxX - width)
                    next.origin.y = min(max(room.minY, next.minY), room.maxY - height)
                } else if let normal { next = normal }
                window.setFrame(next, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
    }
}

private struct Toast: View {
    @EnvironmentObject private var m: AppModel

    var body: some View {
        Group {
            if let notice = m.notice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    Text(notice).fixedSize(horizontal: notice.count < 40, vertical: true).frame(maxWidth: notice.count < 40 ? nil : 440, alignment: .leading)
                    Key(symbol: "xmark", kind: .small, label: L("知道了", "Dismiss")) { m.notice = nil }
                }
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
                .shadow(color: .black.opacity(0.24), radius: 12, y: 5)
            } else if let toast = m.toast {
                HStack(spacing: 6) {
                    Text(toast).lineLimit(1).truncationMode(.middle)
                    if let file = m.toastFile {
                        Key(symbol: "folder", kind: .glass, label: L("在访达中显示", "Show in Finder"), id: "toast.folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    }
                }
                    .foregroundStyle(.white).padding(.leading, 16).padding(.trailing, m.toastFile == nil ? 16 : 5).frame(height: 36).frame(maxWidth: 560).fixedSize()
                    .background(Theme.ink, in: Capsule()).overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.28), radius: 12, y: 5)
            }
        }
        .transition(.opacity).animation(.easeOut(duration: 0.16), value: m.toast).animation(.easeOut(duration: 0.16), value: m.notice)
    }
}

/// 要人确认的几件事
private struct Prompts: ViewModifier {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    @State private var name = ""

    private var title: String {
        switch state.prompt {
        case .rename: L("重命名", "Rename")
        case .remove(let id): L("移除「\(m.screenName(id))」？", "Remove “\(m.screenName(id))”?")
        case .agent: L("进入 Agent 正在录的屏？", "Enter the screen your agent is recording?")
        case nil: ""
        }
    }

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { state.prompt != nil }, set: { if !$0 { state.prompt = nil } }), presenting: state.prompt) { prompt in
            switch prompt {
            case .rename(let id):
                TextField(L("名称", "Name"), text: $name).onAppear { name = m.screenNames[id] ?? "" }
                Button(L("完成", "Done")) { state.rename(id, name) }
            case .remove(let id):
                Button(L("移除", "Remove")) { m.removeScreen(id) }.disabled(m.recordingOn(id) != nil)
            case .agent(let id, let session, let item, let point):
                Button(L("进入", "Enter")) { state.approve(id, session: session, item: item, point: point) }
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: { prompt in
            switch prompt {
            case .rename: EmptyView()
            case .remove(let id):
                let n = m.screens.first { $0.id == id }?.windows.count ?? 0
                Text(n == 0 ? L("录好的视频会保留。", "Saved recordings are kept.")
                     : L("\(n) 个窗口会回到原来的位置。", n == 1 ? "Its window returns to where it was." : "\(n) windows return to where they were."))
            case .agent: Text(L("Agent 不会停下，你的操作也会录进去。", "The agent keeps working, and your actions will be recorded."))
            }
        }
    }
}

// MARK: 左边

private struct Rail: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    @State private var over = false

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 52).contentShape(Rectangle()).gesture(WindowDragGesture())
            ScrollViewReader { reader in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        MacCard(selected: state.current == nil) { state.select(nil) }
                            .modifier(WindowDrop(radius: 6) { item, _ in state.move(item, to: nil) })
                        Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, -4)
                        ForEach(m.desktopIDs, id: \.self) { id in
                            ScreenCard(id: id, width: 148, live: state.exposed, selected: state.current == id, gap: Theme.rail) { state.select(id) }
                                .modifier(WindowDrop(radius: 6, enabled: m.screens.contains { $0.id == id }) { item, _ in state.move(item, to: id) })
                                .id(id)
                        }
                    }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 14)
                }
                .onChange(of: state.current, initial: true) { if let id = state.current { reader.scrollTo(id) } }
            }
            if m.strained { Strained().clipShape(RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 14).padding(.top, 6) }
            if let spare = m.spare { SpareRow(spare: spare, gap: Theme.rail).padding(.leading, 24).padding(.trailing, 20).padding(.top, 6) }
            Menu {
                ForEach(AppModel.screenSizes, id: \.self) { size in
                    Button { state.create(size: size) } label: {
                        Text(verbatim: AppModel.sizeLabel(size) + (size == "laptop" ? L("　笔记本屏幕", "  Laptop") : ""))
                    }
                }
            } label: {
                Image(systemName: "plus").font(.system(size: 15, weight: .medium)).foregroundStyle(over ? Theme.text : Theme.text2)
                    .frame(width: 148, height: over ? 92 : 40)
                    .background(over ? Theme.card : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(over ? Theme.text : Theme.text3, style: StrokeStyle(lineWidth: over ? 2 : 1.5, dash: over ? [] : [5, 4])))
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(m.busy)
            .help(L("新建虚拟屏", "New virtual screen")).accessibilityLabel(L("新建虚拟屏", "New virtual screen")).accessibilityIdentifier("stage.new")
            .background(DropLocation(accept: { item, _ in state.create(with: [item]) }, active: $over))
            .animation(.easeOut(duration: 0.14), value: over)
            .padding(.top, 10).padding(.bottom, 22)
        }
        .background(Theme.rail)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
    }
}

/// 屏的卡片：侧栏和菜单栏面板用同一张。
struct ScreenCard: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    let width: CGFloat
    let live: Bool
    var selected = false
    var gap = Theme.bg
    let action: () -> Void

    var body: some View {
        let task = m.managed(id), recording = m.recordingOn(id)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    Theme.bezel
                    if live { ScreenPicture(id: id, thumbnail: true).allowsHitTesting(false) }
                }
                .frame(width: width, height: (width / 1.6).rounded())
                .overlay(alignment: .bottomLeading) {
                    if recording != nil || task?.recording == true { RecordingClock(since: recording?.startedAt, compact: true).padding(6) }
                }
                .modifier(Framed(light: m.light(id), radius: 6, small: true, gap: gap))
                HStack(spacing: 6) {
                    Text(m.screenName(id)).font(.system(size: 12, weight: selected ? .semibold : .medium)).foregroundStyle(selected ? Theme.text : Theme.text2)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let mark { mark }
                }.frame(width: width, height: 18)
            }
            .background { if selected { RoundedRectangle(cornerRadius: 13).fill(Theme.fill2).padding(.horizontal, -13).padding(.top, -10).padding(.bottom, -6) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(m.screenName(id)).accessibilityValue(task?.stateLabel ?? "")
        .accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier("screen." + id)
    }

    private var mark: AnyView? {
        func dot(_ symbol: String, _ ink: Color, _ ground: Color, _ label: String) -> AnyView {
            AnyView(Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(ink)
                .frame(width: 18, height: 18).background(ground, in: Circle()).help(label).accessibilityLabel(label))
        }
        let task = m.managed(id)
        switch m.light(id) {
        case .lit: return dot("cursorarrow", .white, Color(nsColor: NSColor(hex: 0x5C96FF)), task?.command == true ? L("命令在运行", "Command running") : L("Agent 在操作", "Agent working"))
        case .mine: return dot("cursorarrow", Theme.onMain, Theme.main, L("你在操作", "You have control"))
        case .warn: return dot("exclamationmark", Theme.ink, Theme.amberFill, L("等你处理", "Needs you"))
        case .dim: return dot("pause.fill", Theme.text, Theme.fill2, task?.stateLabel ?? "")
        default: return task.flatMap { $0.waiting ? dot("clock", Theme.text2, Theme.fill2, $0.stateLabel) : nil }
        }
    }
}

/// 接的屏太多，系统给屏配颜色跟不上（见 DisplayLoad）。侧栏和菜单栏面板用同一行。
struct Strained: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
            Text(L("系统处理不过来，先别再接虚拟屏。", "macOS cannot keep up. Add no more displays for now."))
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12)).foregroundStyle(Theme.amber).padding(.leading, 12).padding(.trailing, 10).padding(.vertical, 9).background(Theme.amberTint)
        .help(L("再接可能让整个桌面重启。在终端运行 offstage screen clean 可以清掉旧屏的记录，让系统轻松些。", "More could restart the whole desktop. Run offstage screen clean in Terminal to clear old displays and give macOS less to do.")).accessibilityIdentifier("displays.strained")
    }
}

/// 任务结束后留着的空屏：一摞小黑屏，还剩多久撤掉。侧栏和菜单栏面板用同一行。
struct SpareRow: View {
    @EnvironmentObject private var m: AppModel
    let spare: SpareDisplays
    var titled = false
    let gap: Color

    private var when: String {
        guard let minutes = spare.minutes else { return "" }
        // The sidebar is too narrow for the longer English line.
        if !titled { return minutes == 0 ? L("马上撤掉", "Removing…") : L("\(minutes) 分钟后撤掉", "\(minutes) min left") }
        return minutes == 0 ? L("马上撤掉", "Removed shortly") : L("\(minutes) 分钟后撤掉", "Removed in \(minutes) min")
    }

    var body: some View {
        let shown = min(spare.count, 3)
        HStack(spacing: 9) {
            ZStack(alignment: .bottomLeading) {
                ForEach((0..<shown).reversed(), id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(LinearGradient(colors: [Theme.dyn(0x4A5F80, 0x7D96BC), Theme.dyn(0x1A2536, 0x42546F)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 22, height: 14).padding(1.5).background(gap, in: RoundedRectangle(cornerRadius: 4.5))
                        .offset(x: CGFloat(i) * 4, y: CGFloat(i) * 3)
                }
            }
            .frame(width: 25 + CGFloat(shown - 1) * 4, height: 17 + CGFloat(shown - 1) * 3, alignment: .topLeading).padding(-1.5)
            if titled { Text(spare.count == 1 ? L("空屏", "Spare display") : L("空屏", "Spare displays")).fontWeight(.semibold) }
            Text(when).font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.text2).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Key(symbol: "xmark", kind: .small, label: L("现在撤掉", "Remove now"), id: "spare.remove") { m.removeSpares() }.disabled(m.busy)
        }
        .frame(minHeight: 24)
        .help(L("\(spare.count) 块空屏，下个任务直接用", spare.count == 1 ? "1 spare display. The next task reuses it." : "\(spare.count) spare displays. The next task reuses them."))
        .accessibilityElement(children: .contain).accessibilityIdentifier("spare")
    }
}

/// 侧栏第一张：这台 Mac 上开着的窗口，叠几张小图。
private struct MacCard: View {
    @EnvironmentObject private var m: AppModel
    let selected: Bool
    let action: () -> Void
    private static let spots: [CGPoint] = [CGPoint(x: 0.6, y: 0.42), CGPoint(x: 0.3, y: 0.34), CGPoint(x: 0.7, y: 0.68), CGPoint(x: 0.34, y: 0.7)]

    var body: some View {
        let shown = Array(m.targets.compactMap(\.window).filter { !$0.minimized && m.thumbs[$0.id] != nil }.prefix(4))
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    LinearGradient(colors: [Theme.dyn(0xDFE5EE, 0x2B3A52), Theme.dyn(0xA9BDD6, 0x1B2638)], startPoint: .topTrailing, endPoint: .bottomLeading)
                    ForEach(Array(shown.enumerated()).reversed(), id: \.element.id) { i, w in
                        WindowShot(id: w.id, pid: w.pid).frame(width: 78, height: 50).position(x: 148 * Self.spots[i].x, y: 92 * Self.spots[i].y)
                    }
                }
                .frame(width: 148, height: 92).modifier(Framed(light: .none, radius: 6, small: true)).allowsHitTesting(false)
                Text(L("这台 Mac", "This Mac")).font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.text : Theme.text2).frame(width: 148, height: 18, alignment: .leading)
            }
            .background { if selected { RoundedRectangle(cornerRadius: 13).fill(Theme.fill2).padding(.horizontal, -13).padding(.top, -10).padding(.bottom, -6) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier("screen.mac")
    }
}

// MARK: 右边：一块屏

private struct PictureProbe: NSViewRepresentable {
    let state: DesktopState
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { state.picture = view }
}

private struct Viewer: View {
    @ObservedObject var state: DesktopState
    let id: String
    @EnvironmentObject private var m: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var arranging = false
    @State private var adding = false
    @State private var backing = false
    @State private var ghost: [DesktopWindow]?

    private var task: DesktopOverview? { m.managed(id) }
    private var sample: Bool { id == AgentActivity.sample }
    private var control: Bool { state.canControl(id) }
    private var recording: RecordingInfo? { m.recordingOn(id) }

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: 52)
            GeometryReader { geo in
                let size = m.screenSize(id), frame = DesktopGeometry(size).image(in: geo.size)
                picture(frame.size)
                    .frame(width: frame.width, height: frame.height)
                    .overlay(alignment: .bottomLeading) {
                        if recording != nil || task?.recording == true { RecordingClock(since: recording?.startedAt).padding(8).allowsHitTesting(false) }
                    }
                    .modifier(Framed(light: m.light(id), radius: 4 + 12 * frame.width / 1512))
                    .background(PictureProbe(state: state))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }.padding(.horizontal, 36)
            deck.padding(.horizontal, 36).frame(height: 96)
        }
    }

    @ViewBuilder private func picture(_ size: CGSize) -> some View {
        if sample { DemoPicture() }
        else if let task {
            if state.exposed || task.manual { ManagedPreview(task: task, state: state) } else { Theme.bezel }
        } else if let layout = state.layout, state.exposed || control {
            DesktopCanvas(state: state, id: id, layout: layout, control: control)
                .overlay { if let ghost { placement(ghost, scale: size.width / layout.area.width) } }
        } else { Theme.bezel }
    }

    // 顶上：名字，谁在用，多久了
    private var header: some View {
        HStack(spacing: 12) {
            if state.expanded { Color.clear.frame(width: 44, height: 1) }
            let size = m.screenSize(id)
            Text(m.screenName(id)).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .help("\(Int(size.width)) × \(Int(size.height))").accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                if let task {
                    if let pid = task.layout.windows.first?.pid { AppIcon(pid: pid, size: 16) }
                    Text(task.application).lineLimit(1)
                    if !task.waiting {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            Text(clockText(tick.date.timeIntervalSince(task.opened))).monospacedDigit().foregroundStyle(Theme.text3)
                        }
                    }
                } else if let recording, m.byAgent.contains(recording.id) {
                    if let pid = recording.pids.first { AppIcon(pid: pid, size: 16) }
                    Text(L("Agent 在录", "Recorded by an agent"))
                } else if sample { Text(L("演示", "Demo")) }
            }.foregroundStyle(Theme.text2)
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Key(symbol: "pip", label: L("缩成小窗", "Shrink to a small window"), id: "stage.pip") {
                    m.activity.shrink(id)
                    state.viewOnly()
                    dismissWindow(id: "desktop")
                }
                Key(symbol: state.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    label: state.expanded ? L("还原", "Restore") : L("放大画面", "Enlarge"), id: "stage.wide") { state.expanded.toggle() }
            }
        }
        .padding(.leading, 36).padding(.trailing, 18).frame(maxHeight: .infinity)
        .contentShape(Rectangle()).gesture(WindowDragGesture())
    }

    // 底下：左边说明在做什么，中间是键，右边收尾
    private var deck: some View {
        HStack(spacing: 16) {
            now.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if let task { if !task.waiting, !task.command { agentKeys(task) } } else if !sample { ownKeys }
            }.fixedSize()
            tail.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder private var now: some View {
        HStack(spacing: 12) {
            if let task, task.phase == "attention" {
                Text(task.detail).fontWeight(.semibold).foregroundStyle(Theme.amber).lineLimit(2)
            } else if control {
                HStack(spacing: 6) {
                    Text(L("长按", "Hold")).fixedSize()
                    Text(verbatim: "esc").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 6).frame(height: 18).background(Theme.fill2, in: RoundedRectangle(cornerRadius: 5))
                    Text(L("退出", "to leave")).fixedSize()
                }
                windows
            } else if let task, !task.waiting {
                Text(task.detail).lineLimit(2)
                if let progress = task.progress { Steps(progress: progress) }
            } else if sample { Text(L("不会操作真实窗口", "No real window is controlled")).lineLimit(2) }
        }
        .foregroundStyle(Theme.text2).accessibilityElement(children: .contain).accessibilityIdentifier("stage.now")
    }

    /// 画面里有好几扇窗时，被盖住的从这里点到前面来
    @ViewBuilder private var windows: some View {
        if let layout = task?.layout ?? state.layout, layout.windows.count > 1 {
            HStack(spacing: 4) {
                ForEach(layout.windows.sorted { $0.id < $1.id }.prefix(6)) { w in
                    Button { state.focus(w) } label: {
                        AppIcon(pid: w.pid, size: 18).padding(3).background(state.focused == w.id ? Theme.fill2 : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).help(w.title).accessibilityLabel(w.title).accessibilityAddTraits(state.focused == w.id ? .isSelected : [])
                }
            }.disabled(m.busy)
        }
    }

    @ViewBuilder private func agentKeys(_ task: DesktopOverview) -> some View {
        let empty = task.layout.windows.isEmpty
        switch task.phase {
        case "running":
            Key(symbol: "pause.fill", kind: .round, label: L("暂停", "Pause"), id: "offstage.task.pause") { state.operate(.pause, on: task) }
            takeOver(task).disabled(empty)
            record(task)
        case "paused":
            Key(symbol: "play.fill", kind: .round, label: L("继续", "Resume"), id: "offstage.task.handBack") { state.operate(.handBack, on: task) }.disabled(task.inFlight)
            takeOver(task).disabled(empty)
            record(task)
        case "manual":
            Key(symbol: "pause.fill", kind: .round, label: L("退出，保持暂停", "Leave and keep paused"), id: "offstage.task.leave") { state.operate(.leave, on: task) }
            Key(symbol: "arrow.uturn.forward", kind: .main, label: L("交还 Agent", "Hand back"), text: L("交还 Agent", "Hand back"), id: "offstage.task.handBack") {
                state.operate(.handBack, on: task)
            }.disabled(task.inFlight)
            record(task)
        case "attention":
            if task.needsPerson {
                Key(symbol: "macwindow", kind: .main, label: L("去处理：把窗口移到这台 Mac", "Handle it: bring the window to this Mac"), text: L("去处理", "Handle it"), id: "offstage.task.bringHere") {
                    state.operate(.bringHere, on: task)
                }.disabled(empty)
            }
        default: ProgressView().controlSize(.small)
        }
    }

    private func takeOver(_ task: DesktopOverview) -> some View {
        Key(symbol: "cursorarrow", kind: .main, label: L("接管", "Take over"), text: L("接管", "Take over"), id: "offstage.task.takeOver") { state.operate(.takeOver, on: task) }
    }

    private func record(_ task: DesktopOverview) -> some View {
        Key(symbol: task.recording ? "stop.fill" : "circle.fill", kind: task.recording ? .stop : .record,
            label: task.recording ? L("停止录制", "Stop recording") : L("录制", "Record"), id: "offstage.task.record") {
            state.operate(task.recording ? .finishMovie : .record, on: task)
        }.disabled(task.inFlight || !task.canStop || (!task.recording && (task.phase != "running" || task.subscribed || state.focused == nil)))
    }

    @ViewBuilder private var ownKeys: some View {
        let layout = state.layout, standing = layout?.temporary == false
        if standing, let layout {
            Key(symbol: "rectangle.split.2x1", kind: .round, label: L("排列窗口", "Arrange windows"), on: arranging, id: "stage.layout") { arranging.toggle() }
                .disabled(layout.windows.isEmpty || m.busy)
                .popover(isPresented: $arranging, arrowEdge: .top) { arrangements(layout) }
        }
        Key(symbol: control ? "checkmark" : "cursorarrow", kind: .main, label: control ? L("完成", "Done") : L("操作", "Control"),
            text: control ? L("完成", "Done") : L("操作", "Control"), id: "stage.control") {
            if control { state.viewOnly() } else { state.enter() }
        }.disabled(layout == nil)
        if standing {
            Key(symbol: "plus", kind: .round, label: L("移入窗口", "Bring in a window"), on: adding, id: "stage.add") { adding.toggle() }
                .disabled(m.busy).popover(isPresented: $adding, arrowEdge: .top) { tray }
        }
        if let recording {
            Key(symbol: "stop.fill", kind: .stop, label: recording.screen == nil ? L("停止并放回窗口", "Stop and return the window") : L("停止录制", "Stop recording"), id: "stage.record") {
                m.stopRecording(recording.id)
            }.disabled(m.stopping.contains(recording.id))
        } else {
            Key(symbol: "circle.fill", kind: .record, label: L("录制", "Record"), id: "stage.record") { m.recordScreen(id) }.disabled(m.busy)
        }
    }

    /// 铺满管选中的那扇；左右、平铺管全部；还原回到排列之前。
    private func arrangements(_ layout: DesktopLayout) -> some View {
        let plan = layout.arrangement
        let window = layout.windows.first { $0.id == state.focused } ?? layout.windows.first
        let full = window.map { $0.frame.origin == .zero && abs($0.frame.width - layout.area.width) < 2 } ?? false
        let several = layout.windows.count > 1
        let group = several && (plan?.action == .split || plan?.action == .tile)
        let fill = window.map { w -> [DesktopWindow] in
            var target = w
            target.move(to: CGRect(origin: .zero, size: layout.area.size))
            return [target]
        }
        let after = plan?.showsPreview == true ? plan?.targets : nil
        return HStack(spacing: 2) {
            choice("rectangle.inset.filled", L("铺满", "Fill"), window?.resizable == true && !full, fill) { state.arrange(on: id, zoom: window?.id) }
            choice("rectangle.split.2x1", L("左右", "Split"), group && layout.windows.count == 2, after) { state.arrange(on: id, matching: plan) }
            choice("rectangle.split.2x2", L("平铺", "Tile"), group, after) { state.arrange(on: id, matching: plan) }
            choice("arrow.uturn.backward", L("还原", "Restore"), plan?.action == .restore || full, nil) {
                if plan?.action == .restore { state.arrange(on: id, matching: plan) } else { state.arrange(on: id, zoom: window?.id) }
            }
        }.padding(6).font(.system(size: 13)).foregroundStyle(Theme.text)
    }

    private func choice(_ symbol: String, _ label: String, _ enabled: Bool, _ after: [DesktopWindow]?, _ action: @escaping () -> Void) -> some View {
        PopChoice(symbol: symbol, label: label) {
            ghost = nil
            arranging = false
            action()
        } hover: { inside in
            withAnimation(.easeOut(duration: 0.14)) { ghost = inside && enabled ? after : nil }
        }.disabled(!enabled)
    }

    /// 停在「铺满」「左右」上时，画面里先画出会落在哪
    private func placement(_ targets: [DesktopWindow], scale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(targets) { target in
                RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.18)).strokeBorder(.white.opacity(0.94), lineWidth: 1.5)
                    .overlay { AppIcon(pid: target.pid, size: 34) }
                    .padding(6).frame(width: target.frame.width * scale, height: target.frame.height * scale)
                    .offset(x: target.frame.minX * scale, y: target.frame.minY * scale)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).allowsHitTesting(false).accessibilityHidden(true)
    }

    private var tray: some View {
        let windows = m.targets.compactMap(\.window).filter { !m.unavailableWindows.contains($0.id) }
        return ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(120), spacing: 4), count: 3), spacing: 4) {
                ForEach(windows) { w in
                    PopRow {
                        adding = false
                        state.move(WindowDrag(w.id), to: id)
                    } label: {
                        VStack(spacing: 7) {
                            WindowShot(id: w.id, pid: w.pid).frame(width: 104, height: 78)
                            HStack(spacing: 5) {
                                AppIcon(pid: w.pid, size: 14)
                                Text(w.title.isEmpty ? w.app : w.title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            }
                        }.padding(.vertical, 6).frame(width: 116)
                    }.accessibilityLabel(w.app + " " + w.title)
                }
            }.padding(10)
            if windows.isEmpty { Text(L("没有可以移入的窗口", "No windows to bring in")).foregroundStyle(Theme.text2).padding(20) }
        }
        .frame(width: 388).frame(maxHeight: 350).fixedSize(horizontal: false, vertical: true).foregroundStyle(Theme.text)
    }

    @ViewBuilder private var tail: some View {
        if let task {
            Key(symbol: nil, kind: .quiet, label: L("结束任务", "End task"), text: task.phase == "attention" ? L("重新清理", "Clean up again") : L("结束", "End"), id: "offstage.task.stop") {
                state.operate(.stop, on: task)
            }.disabled(!task.canStop)
        } else if sample {
            Key(symbol: nil, kind: .quiet, label: L("结束演示", "End demo"), text: L("结束", "End")) { m.activity.endExample() }
        } else if state.layout?.temporary == false {
            Menu {
                Button(L("重命名…", "Rename…")) { state.prompt = .rename(id) }
                Button(L("背景…", "Background…")) { backing = true }.disabled(m.busy)
                Button(L("全部放回这台 Mac", "Return all to this Mac")) { state.run { try await m.recorder.restoreWindows(on: id) } }
                    .disabled(m.busy || state.layout?.windows.isEmpty != false || state.agent(on: id) != nil && !control)
                Divider()
                Button(L("移除…", "Remove…")) { state.prompt = .remove(id) }.disabled(m.recordingOn(id) != nil || m.busy)
            } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text2).frame(width: 28, height: 28).contentShape(Rectangle()) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help(L("更多", "More")).accessibilityLabel(L("更多", "More")).accessibilityIdentifier("stage.more")
                .popover(isPresented: $backing, arrowEdge: .top) {
                    BackdropPicker(current: m.screens.first { $0.id == id }?.background, choose: setBackdrop, chooseImage: chooseBackdrop).disabled(m.busy)
                }
        }
    }

    private func setBackdrop(_ backdrop: Backdrop?) {
        state.run { _ = try await m.recorder.setBackdrop(backdrop, on: id) }
    }

    private func chooseBackdrop() {
        backing = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.run {
            _ = try await m.recorder.setBackdrop(Backdrop.parse(url.path), on: id)
            backing = true
        }
    }
}

private struct PopChoice: View {
    let symbol: String
    let label: String
    let action: () -> Void
    let hover: (Bool) -> Void

    var body: some View {
        PopRow(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 18)).frame(height: 22)
                Text(label).font(.system(size: 12)).foregroundStyle(Theme.text2)
            }.frame(width: 62, height: 58)
        }.onHover(perform: hover).accessibilityLabel(label)
    }
}

/// 弹出菜单里的一格，指针在上面时有底色
private struct PopRow<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var inside = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) { label().background(inside && enabled ? Theme.fill2 : .clear, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle()) }
            .buttonStyle(.plain).opacity(enabled ? 1 : 0.4).onHover { inside = $0 }
    }
}

// MARK: 右边：这台 Mac

/// 所有开着的窗口平铺。点一下选中，拖到左边的屏或加号上移走。
private struct MacView: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var query = ""

    private var shown: [TargetItem] {
        let busy = m.unavailableWindows
        return m.targets.filter { t in
            if let w = t.window, busy.contains(w.id) { return false }
            return query.isEmpty || t.title.localizedCaseInsensitiveContains(query) || t.app.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(L("这台 Mac", "This Mac")).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12))
                    TextField(L("搜索窗口", "Search windows"), text: $query).textFieldStyle(.plain).foregroundStyle(Theme.text)
                    if !query.isEmpty { Key(symbol: "xmark", kind: .small, label: L("清空", "Clear")) { query = "" } }
                }
                .foregroundStyle(Theme.text2).padding(.leading, 9).padding(.trailing, 3).frame(width: 200, height: 28)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(.leading, 36).padding(.trailing, 18).frame(height: 52)
            .contentShape(Rectangle()).gesture(WindowDragGesture())
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 250), spacing: 24)], spacing: 22) {
                    ForEach(shown) { item in WindowTile(state: state, item: item).transition(.opacity) }
                }
                .padding(.horizontal, 36).padding(.vertical, 18)
                .animation(still ? nil : .easeOut(duration: 0.24), value: shown.map(\.id))
                if shown.isEmpty {
                    Text(query.isEmpty ? L("没有开着的窗口", "No open windows") : L("没有匹配的窗口", "No matching windows")).foregroundStyle(Theme.text2).padding(.top, 60)
                }
            }
            .modifier(WindowDrop(radius: 10) { item, _ in state.move(item, to: nil) })
            deck.padding(.horizontal, 36).frame(height: 96)
        }
    }

    private var deck: some View {
        HStack(spacing: 16) {
            Group { if !m.selected.isEmpty { Peek(width: 106) } }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if !m.selected.isEmpty {
                    let items = m.selectedItems
                    Key(symbol: "macwindow.on.rectangle", kind: .main, label: L("移到幕后", "Move offstage"), text: L("移到幕后", "Move offstage"), id: "mac.move") { state.moveOffstage() }
                        .disabled(m.busy || items.contains { $0.window == nil })
                    Key(symbol: "circle.fill", kind: .record, label: items.count > 1 ? L("并排录制", "Record side by side") : L("录制", "Record"), id: "mac.record") { m.startSelected() }
                        .disabled(m.busy)
                }
            }.fixedSize()
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }
}

private struct WindowTile: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    let item: TargetItem
    @State private var hover = false

    var body: some View {
        let mark = m.mark(item.id)
        VStack(spacing: 10) {
            Button { m.pick(item.id) } label: {
                Group {
                    if let w = item.window { WindowShot(id: w.id, pid: w.pid) } else { SpaceShot(ghost: item.ghost) }
                }
                .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity).frame(height: 136)
                .background(mark != nil ? Theme.fill2 : hover ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 12))
                .overlay { if mark != nil { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.text, lineWidth: 2) } }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.app + " " + item.title).accessibilityAddTraits(mark != nil ? .isSelected : [])
            .overlay {
                if let w = item.window {
                    WindowDragSource(item: WindowDrag(w.id), image: m.thumbs[w.id], icon: NSRunningApplication(processIdentifier: w.pid)?.icon) { m.pick(item.id) }
                }
            }
            .overlay(alignment: .topLeading) { if let mark { Tick(mark: mark).offset(x: -7, y: -7) } }
            .overlay(alignment: .topTrailing) {
                if let w = item.window {
                    Button { state.closeWindow(w) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.onMain)
                            .frame(width: 22, height: 22).background(Theme.main, in: Circle()).padding(4).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(state.closing.contains(w.id) || m.busy).opacity(hover ? 1 : 0.001)
                    .help(L("关闭窗口", "Close window")).accessibilityLabel(L("关闭窗口 ", "Close window ") + item.title).accessibilityIdentifier("local.close.\(w.id)")
                }
            }
            HStack(spacing: 7) {
                AppIcon(pid: item.pid, size: 17)
                Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                notes
            }.frame(height: 18)
        }
        .onHover { hover = $0 }
    }

    @ViewBuilder private var notes: some View { TargetHint(item: item) }
}

/// 最小化、在别的桌面、空间还没开窗：各一个小图标
struct TargetHint: View {
    let item: TargetItem

    var body: some View {
        if let w = item.window {
            if w.minimized { Hint(symbol: "arrow.down.right.and.arrow.up.left", label: L("已最小化", "Minimized")) }
            else if w.otherDesktop { Hint(symbol: "rectangle.on.rectangle", label: L("在其他桌面", "On another desktop")) }
        } else if item.ghost {
            Hint(symbol: "rectangle.dashed", label: L("ego lite 任务空间，录制时自动打开", "An ego lite space. It opens when recording starts."))
        }
    }
}

private struct SpaceShot: View {
    let ghost: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7).fill(Theme.fill)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.text3, style: StrokeStyle(lineWidth: 1, dash: ghost ? [4, 3] : [])))
            .overlay { AppIcon(pid: Ego.app()?.processIdentifier ?? 0, size: 40) }.frame(width: 160, height: 104)
    }
}

/// 选中的窗口录出来大概什么样。并排的次序就是点选的次序。
struct Peek: View {
    @EnvironmentObject private var m: AppModel
    let width: CGFloat

    var body: some View {
        let items = m.selectedItems, (w, h) = m.resolvedSize
        let size = CGSize(width: width, height: (width * CGFloat(h) / CGFloat(w)).rounded())
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x3B4F6C)), Theme.bezel], startPoint: .topTrailing, endPoint: .bottomLeading)
            let cells = items.isEmpty ? [] : Recorder.tile(items.count, in: size)
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                Group {
                    if let w = item.window { WindowShot(id: w.id, pid: w.pid) } else { AppIcon(pid: item.pid, size: min(40, width / 5)) }
                }
                .padding(width / 60).frame(width: cells[i].width, height: cells[i].height).offset(x: cells[i].minX, y: cells[i].minY)
            }
        }
        .frame(width: size.width, height: size.height).modifier(Framed(light: .none, radius: 4 + width / 50, small: true))
        .allowsHitTesting(false).accessibilityElement(children: .ignore).accessibilityLabel(L("录出来的样子", "How the recording will look"))
    }
}
