import AppKit
import SwiftUI
import OffstageKit

/// End MenuBarExtra tracking on the next event-loop turn. Simply hiding
/// or closing the host window can leave typing routed to the invisible menu.
@MainActor
func afterClosingMenu(_ action: @escaping @MainActor () -> Void) {
    let panel = NSApp.currentEvent?.window
    DispatchQueue.main.async {
        panel?.cancelOperation(nil)
        action()
    }
}

/// 点菜单栏图标弹出的面板。先是正在运行的画面，再是这台 Mac 的窗口；选中窗口后直接显示录出来的样子。
/// 缺权限时整块换成两项权限。
struct MenuView: View {
    @EnvironmentObject private var m: AppModel
    @State private var height: CGFloat = 0
    @State private var update: String?
    /// 面板关着时不跟着任务变：SwiftUI 不收走看不见的窗口里换下来的画面，任务一个接一个，内存就一直涨
    @State private var ids = AppModel.shared.desktopIDs

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if m.locationRequired {
                HStack {
                    Text(L("先把 Offstage 放进「应用程序」", "Move Offstage to Applications first")).fontWeight(.medium)
                    Spacer()
                    Key(symbol: nil, kind: .text, label: L("看怎么做", "Show me"), text: L("看怎么做", "Show me")) { afterClosingMenu { m.setup.open() } }
                }.padding(14)
            } else if m.axOK && m.screenOK {
                content
            } else {
                Permissions().padding(.vertical, 6)
            }
            footer
        }
        .font(.system(size: 13)).foregroundStyle(Theme.text)
        .frame(width: 340)
        .background(Theme.pop)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(PanelSizer(height: height))
        .task { await refresh() }
        // 菜单栏面板的视图只建一次，每次弹出时要自己刷新
        .onChange(of: m.desktopIDs) { if m.panelVisible { ids = m.desktopIDs } }
        .onChange(of: m.panelVisible) {
            guard m.panelVisible else { return }
            ids = m.desktopIDs
            if !m.selected.isEmpty { m.selected = [] }
            Task { await refresh() }
        }
    }

    @ViewBuilder private var content: some View {
        let picked = !m.selected.isEmpty
        PortNotice()
        DisplayNotice()
        if let notice = m.notice { Failure(text: notice) }
        if let update {
            Line(title: L("\(update) 已下载", "\(update) is ready"), detail: "") {
                Key(symbol: nil, kind: .text, label: L("安装更新…", "Install update…"), text: L("安装更新…", "Install update…"), id: "menu.update") {
                    afterClosingMenu { AppUpdater.shared.checkForUpdates() }
                }
            }
        } else { UpdatedLine() }
        if ids.count == 1 { Solo(id: ids[0]) } else if !ids.isEmpty { Wall(ids: ids) }
        if let spare = m.spare { SpareRow(spare: spare, titled: true, gap: Theme.pop).padding(.leading, 16).padding(.trailing, 10).padding(.top, ids.isEmpty ? 10 : 0).padding(.bottom, 8) }
        if let done = m.finished { Made(item: done) }
        if let name = m.lastTask, m.tasks.isEmpty {
            Line(title: name, detail: L("已结束，结果在 Agent 会话里", "Ended. See your agent session.")) {
                Key(symbol: "xmark", kind: .small, label: L("收起", "Dismiss")) { m.lastTask = nil }
            }
        }
        WindowRows(short: ids.count > 1 || picked, tight: ids.count == 1 && picked)
        if picked { PickedBar() }
        else if m.finished == nil, let last = m.recents.first { Latest(item: last) }
    }

    private var footer: some View {
        HStack {
            Key(symbol: "gearshape", label: L("设置", "Settings"), id: "menu.settings") { afterClosingMenu { m.openSettings() } }
            Spacer()
            Key(symbol: "power", label: L("退出 Offstage", "Quit Offstage"), id: "menu.quit") { afterClosingMenu { NSApp.terminate(nil) } }
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func refresh() async {
        update = AppUpdater.shared.readyVersion
        m.refreshPermissions()
        m.loadRecents()
        m.recorder.readPorts()
        await OldDisplays.shared.refresh()
        await m.refreshTargets()
    }
}

/// 让面板窗口跟着内容变矮。系统自己只会把它变高：内容变矮后窗口不缩，内容悬在中间、上下各多一条空白
/// （2026-12-06 虚拟机 macOS 27.2 实测：列表从 5 行变 3 行后一直多 60 点）。窗口顶边贴着菜单栏，保持不动。
/// 顺带盯着面板开没开：监视卡里的小画面只在开着的时候采集。
struct PanelSizer: NSViewRepresentable {
    let height: CGFloat

    final class Probe: NSView {
        var height: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
                center.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            // SwiftUI can attach the probe after the first key notification.
            DispatchQueue.main.async { [weak self] in
                self?.revealIfNeeded()
                self?.report()
            }
        }

        @objc private func windowChanged(_ event: Notification) {
            if event.name == NSWindow.didBecomeKeyNotification { revealIfNeeded() }
            else { report() }
            // The content may have grown and shrunk again while the panel was closed.
            DispatchQueue.main.async { [weak self] in self?.fit() }
        }

        func fit() {
            guard let window, height > 0 else { return }
            var frame = window.frame
            let wanted = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: frame.width, height: height)).height
            guard abs(frame.height - wanted) > 0.5 else { return }
            frame.origin.y = frame.maxY - wanted
            frame.size.height = wanted
            window.setFrame(frame, display: true)
        }

        // A hidden launch (open -j) can leave the menu key but off screen.
        // Only an explicit presentation of this panel should reveal the app.
        private func revealIfNeeded() {
            guard window?.isKeyWindow == true, NSApp.isHidden else { return }
            NSApp.unhideWithoutActivation()
        }

        private func report() {
            let visible = window?.occlusionState.contains(.visible) == true
            if AppModel.shared.panelVisible != visible { AppModel.shared.panelVisible = visible }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.height = height
        DispatchQueue.main.async { view.fit() }
    }
}

// MARK: 画面

/// 打开主窗口看这块屏
@MainActor private func openStage(_ m: AppModel, _ id: String?) {
    afterClosingMenu { m.openStage(id) }
}

/// 只有一块屏：大画面，常用的键就在旁边。
private struct Solo: View {
    @EnvironmentObject private var m: AppModel
    let id: String

    var body: some View {
        let task = m.managed(id), recording = m.recordingOn(id), size = m.screenSize(id)
        VStack(spacing: 12) {
            Button { openStage(m, id) } label: {
                ZStack {
                    Theme.bezel
                    if m.panelVisible { ScreenPicture(id: id, thumbnail: true).allowsHitTesting(false) }
                }
                .frame(width: 312, height: (312 * size.height / max(1, size.width)).rounded())
                .overlay(alignment: .bottomLeading) {
                    if recording != nil || task?.recording == true { RecordingClock(since: recording?.startedAt).padding(8) }
                }
                .modifier(Framed(light: m.light(id), radius: 8, small: true, gap: Theme.pop)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(L("打开 ", "Open ") + m.screenName(id)).accessibilityIdentifier("agent.overview")
            .overlay(alignment: .topTrailing) { PipKey(id: id) }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.screenName(id)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        if let pid = task?.layout.windows.first?.pid ?? recording?.pids.first { AppIcon(pid: pid, size: 14) }
                        Text(caption).font(.system(size: 12)).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let progress = task?.progress { Steps(progress: progress, step: 9) }
                keys(task, recording)
            }.frame(minHeight: 40)
        }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
    }

    private var caption: String {
        if let task = m.managed(id) { return task.detail }
        if id == AgentActivity.sample { return L("演示", "Demo") }
        if let r = m.recordingOn(id) { return Set(r.pids).count == 1 ? NSRunningApplication(processIdentifier: r.pids[0])?.localizedName ?? "" : L("\(r.pids.count) 个窗口", "\(r.pids.count) windows") }
        let n = m.screens.first { $0.id == id }?.windows.count ?? 0
        return n == 0 ? L("还没有窗口", "No windows yet") : L("\(n) 个窗口", n == 1 ? "1 window" : "\(n) windows")
    }

    @ViewBuilder private func keys(_ task: DesktopOverview?, _ recording: RecordingInfo?) -> some View {
        if let task {
            switch task.phase {
            case "running" where !task.command: Key(symbol: "pause.fill", kind: .round, label: L("暂停", "Pause"), id: "menu.pause") { m.desktop.operate(.pause, on: task) }
            case "paused": Key(symbol: "play.fill", kind: .round, label: L("继续", "Resume"), id: "menu.resume") { m.desktop.operate(.handBack, on: task) }.disabled(task.inFlight)
            default: EmptyView()
            }
        } else if id == AgentActivity.sample {
            Key(symbol: "xmark", kind: .round, label: L("结束演示", "End demo")) { m.activity.endExample() }
        } else { RecordKey(id: id, recording: recording, size: 40) }
    }
}

private struct RecordKey: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    let recording: RecordingInfo?
    let size: CGFloat

    var body: some View {
        if let recording {
            Key(symbol: "stop.fill", kind: .stop, label: recording.screen == nil ? L("停止并放回窗口", "Stop and return the window") : L("停止录制", "Stop recording"), size: size, id: "menu.stop") {
                m.stopRecording(recording.id)
            }.disabled(m.stopping.contains(recording.id))
        } else {
            Key(symbol: "circle.fill", kind: .record, label: L("录制", "Record"), size: size, id: "menu.record") { m.recordScreen(id) }.disabled(m.busy)
        }
    }
}

/// 画面角上：开小窗。不抢前台，正在打的字不受影响。
private struct PipKey: View {
    @EnvironmentObject private var m: AppModel
    let id: String

    var body: some View {
        Key(symbol: "pip", kind: .glass, label: L("开小窗", "Open a small window"), id: "agent.preview") { afterClosingMenu { m.activity.preview(id) } }
            .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 8)).padding(6)
    }
}

/// 好几块屏：两列小画面。
private struct Wall: View {
    @EnvironmentObject private var m: AppModel
    let ids: [String]

    var body: some View {
        let grid = LazyVGrid(columns: [GridItem(.fixed(151), spacing: 10), GridItem(.fixed(151))], spacing: 12) {
            ForEach(ids, id: \.self) { id in WallCard(id: id) }
        }.padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 6)
        if ids.count > 4 { ScrollView { grid }.frame(height: 312) } else { grid }
    }
}

private struct WallCard: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    @State private var hover = false

    var body: some View {
        let recording = m.recordingOn(id)
        ScreenCard(id: id, width: 151, live: m.panelVisible, gap: Theme.pop) { openStage(m, id) }
            .overlay(alignment: .topTrailing) { if hover { PipKey(id: id) } }
            .overlay(alignment: .topTrailing) {
                if recording != nil { RecordKey(id: id, recording: recording, size: 30).padding(.trailing, 7).padding(.top, 57) }
            }
            .onHover { hover = $0 }
    }
}

// MARK: 一条一条的消息

private struct Failure: View {
    @EnvironmentObject private var m: AppModel
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
            Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            Key(symbol: "xmark", kind: .small, label: L("知道了", "Dismiss")) { m.notice = nil }
        }
        .foregroundStyle(Theme.amber).padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 10).background(Theme.amberTint)
    }
}

private struct Line<Keys: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let keys: () -> Keys

    var body: some View {
        HStack(spacing: 8) {
            Text(title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            Text(detail).font(.system(size: 12)).foregroundStyle(Theme.text2).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0).layoutPriority(-1)
            keys().fixedSize()
        }.padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 10)
    }
}

/// 更新后、看过之前一直在。× 算看过。
private struct UpdatedLine: View {
    @EnvironmentObject private var m: AppModel
    @ObservedObject private var log = ChangelogModel.shared

    var body: some View {
        if log.pending != nil {
            Line(title: L("已更新到 \(log.current)", "Updated to \(log.current)"), detail: "") {
                Key(symbol: nil, kind: .text, label: L("有什么变化", "What’s new"), text: L("有什么变化", "What’s new"), id: "menu.changelog") {
                    afterClosingMenu { log.showUpdate(); m.openSettings(.changelog) }
                }
                Key(symbol: "xmark", kind: .small, label: L("收起", "Dismiss")) { log.record() }
            }
        }
    }
}

/// 刚录完的那一段。点 × 或再开一段就收起。
private struct Made: View {
    @EnvironmentObject private var m: AppModel
    let item: FinishedItem

    var body: some View {
        HStack(spacing: 8) {
            Button { NSWorkspace.shared.open(item.url) } label: {
                Poster(url: item.url, play: 17).frame(width: 92, height: 58).clipShape(RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(.plain).accessibilityLabel(L("播放", "Play")).help(L("播放", "Play"))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text(verbatim: "\(clockText(item.seconds)) · \(sizeText(item.bytes))").font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.text2)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4).help("\(item.width) × \(item.height)")
            Key(symbol: "folder", label: L("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Key(symbol: "xmark", kind: .small, label: L("收起", "Dismiss")) { m.dismissFinished() }
        }.padding(14)
    }
}

/// 最近一条录像，和装着所有录像的文件夹。
private struct Latest: View {
    @EnvironmentObject private var m: AppModel
    let item: RecentItem

    var body: some View {
        HStack(spacing: 4) {
            Row(selected: false) { NSWorkspace.shared.open(item.url) } label: {
                Poster(url: item.url, play: 9).frame(width: 34, height: 22).clipShape(RoundedRectangle(cornerRadius: 4))
                Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if item.seconds > 0 { Text(clockText(item.seconds)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.text3).fixedSize() }
            }.help(item.url.lastPathComponent).accessibilityLabel(L("播放 ", "Play ") + item.name)
            Key(symbol: "folder", label: L("打开视频文件夹", "Open the videos folder"), id: "menu.folder") { m.openOutputFolder() }
        }
        .padding(.horizontal, 8).padding(.vertical, 6).overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }
}

// MARK: 这台 Mac

private struct Row<Label: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) { label() }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).frame(height: 34)
                .background(selected ? Theme.fill2 : hover ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}

private struct WindowRows: View {
    @EnvironmentObject private var m: AppModel
    /// 上面已经有好几块画面，或者下面要放预览：列表让一让
    let short: Bool
    let tight: Bool

    var body: some View {
        let limit = tight ? 3 : short ? 5 : 7
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("这台 Mac", "This Mac")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text2)
                Spacer()
                Key(symbol: "macwindow.on.rectangle", kind: .small, label: L("平铺查看全部窗口", "See all windows"), id: "menu.windows") { openStage(m, nil) }
            }.padding(.leading, 8).padding(.trailing, 2).frame(height: 30)
            if m.targets.isEmpty {
                Text(L("没有可以录的窗口", "No windows to record")).foregroundStyle(Theme.text2).padding(8)
            }
            // 行数少时不套滚动区域：滚动区域的高度一变，面板窗口不会跟着缩（2026-12-06 虚拟机里见过上下各多出一条空白）
            let rows = VStack(spacing: 0) { ForEach(m.targets) { row($0) } }
            if m.targets.count > limit { ScrollView { rows }.frame(height: CGFloat(limit) * 34) } else { rows }
        }
        .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 8)
        .overlay(alignment: .top) { if !m.desktopIDs.isEmpty || m.finished != nil || m.lastTask != nil { Theme.line.frame(height: 1) } }
    }

    private func row(_ item: TargetItem) -> some View {
        let mark = m.mark(item.id)
        return Row(selected: mark != nil) { m.pick(item.id) } label: {
            AppIcon(pid: item.pid, size: 20)
            Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            if item.title != item.app { Text(item.app).font(.system(size: 12)).foregroundStyle(Theme.text3).lineLimit(1).fixedSize() }
            Spacer(minLength: 0)
            TargetHint(item: item)
            if let mark { Tick(mark: mark) }
        }
        .accessibilityLabel(item.app + " " + item.title).accessibilityAddTraits(mark != nil ? .isSelected : []).accessibilityIdentifier("row." + item.id)
    }
}

/// 选中之后：录出来的样子、画面大小、移到幕后、录制。
private struct PickedBar: View {
    @EnvironmentObject private var m: AppModel

    var body: some View {
        let (w, h) = m.resolvedSize, items = m.selectedItems
        VStack(spacing: 0) {
            Peek(width: 312).padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 8) {
                Button { afterClosingMenu { m.openSettings(.record) } } label: {
                    Text(verbatim: "\(w) × \(h) · \(m.fps) fps").font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.text2)
                        .frame(height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help(L("改画面大小和帧率", "Change size and frame rate"))
                Spacer(minLength: 0)
                Key(symbol: "macwindow.on.rectangle", kind: .round, label: L("移到幕后", "Move offstage"), size: 34, id: "menu.move") { afterClosingMenu { m.desktop.moveOffstage() } }
                    .disabled(m.busy || items.contains { $0.window == nil })
                Key(symbol: "circle.fill", kind: .redMain, label: L("录制", "Record"), text: items.count > 1 ? L("并排录制", "Record together") : L("录制", "Record"), size: 34, id: "menu.start") {
                    m.startSelected()
                }.disabled(m.busy)
            }.padding(.leading, 15).padding(.trailing, 12).padding(.vertical, 10)
        }.overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }
}
