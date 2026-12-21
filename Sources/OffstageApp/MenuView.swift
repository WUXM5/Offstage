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

/// 点菜单栏图标弹出的面板。从上到下：更新提示 → 监视区（在录的、常驻的虚拟屏，带实时小画面）→ 刚录完的成片
/// → Agent 空间 → 应用窗口 → 录制栏（多选时换成并排预览）→ 最近录制 → 脚栏。缺权限时中间整块换成授权引导。
struct MenuView: View {
    @EnvironmentObject var m: AppModel
    @State private var height: CGFloat = 0

    var body: some View {
        // 在录的那块常驻屏由录制卡代表，不再另列一张待机卡
        let standby = m.screens.filter { $0.recording == nil }
        let cards = m.recordings.count + standby.count + m.tasks.count
        VStack(alignment: .leading, spacing: 0) {
            ChangelogHint()
            if m.locationRequired {
                Button(L("将 Offstage 放入「应用程序」","Move Offstage to Applications")) { afterClosingMenu { m.setup.open(.location) } }.padding()
            } else if m.axOK && m.screenOK {
                MonitorDeck(standby: standby, preview: preview)
                if let done = m.finished { DoneZone(item: done) }
                TargetSections(maxRows: cards == 0 && m.finished == nil ? 9 : cards >= 3 ? 4 : 6)
                if m.selected.count > 1 { StageDock() } else { ActionBar(openSettings: settings) }
                if let notice = m.notice { NoticeBar(text: notice) }
                RecentSection(folded: cards >= 2, earlier: m.finished != nil)
            } else {
                PermissionGate()
            }
            footer
        }
        .frame(width: 344)
        .background(Theme.panel)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(PanelSizer(height: height))
        .task { await refresh() }
        // 菜单栏面板的视图只建一次，每次弹出时要自己刷新
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await refresh() }
        }
    }

    private var footer: some View {
        HStack(spacing: 2) {
            Button { m.openOutputFolder() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder").font(.system(size: 11))
                    Text(L("视频文件夹", "Videos Folder")).font(.system(size: 11.5))
                }
                .foregroundStyle(Theme.text2)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!(m.axOK && m.screenOK))
            .opacity(m.axOK && m.screenOK ? 1 : 0.45)
            Spacer(minLength: 0)
            Button(L("快速设置","Quick setup")) {
                afterClosingMenu { m.setup.open(.permissions) }
            }.buttonStyle(.plain).font(.system(size:11.5)).foregroundStyle(Theme.text2)
                .accessibilityIdentifier("setup.open")
            IconButton(symbol: "gearshape", kind: .bare, help: L("设置", "Settings"), action: settings)
            IconButton(symbol: "power", kind: .bare, help: L("退出 Offstage", "Quit Offstage")) { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func refresh() async {
        m.refreshPermissions()
        m.loadRecents()
        await m.refreshTargets()
    }

    private func settings() {
        afterClosingMenu { m.present(.settings) }
    }

    private func preview(_ id: String) {
        afterClosingMenu { m.present(.preview(id)) }
    }
}

/// 让面板窗口跟着内容变矮。系统自己只会把它变高：内容变矮后窗口不缩，内容悬在中间、上下各多一条空白
/// （2026-12-06 虚拟机 macOS 27.2 实测：列表从 5 行变 3 行后一直多 60 点）。窗口顶边贴着菜单栏，保持不动。
/// 顺带盯着面板开没开：监视卡里的小画面只在开着的时候采集。
struct PanelSizer: NSViewRepresentable {
    let height: CGFloat

    final class Probe: NSView {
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
        let height = height
        DispatchQueue.main.async {
            guard let window = view.window, height > 0 else { return }
            var frame = window.frame
            let wanted = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: frame.width, height: height)).height
            guard abs(frame.height - wanted) > 0.5 else { return }
            frame.origin.y = frame.maxY - wanted
            frame.size.height = wanted
            window.setFrame(frame, display: true)
        }
    }
}

// MARK: 监视区

/// 待机时也能直接进入桌面或创建新屏。
struct MonitorDeck: View {
    @EnvironmentObject var m: AppModel
    let standby: [ScreenInfo]
    let preview: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    openDesktop(create: false)
                } label: {
                    Label(L("虚拟屏总览", "Display Overview"), systemImage: "square.grid.2x2")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.tealInk)
                }.buttonStyle(.plain)
                Spacer()
                Button {
                    openDesktop(create: true)
                } label: {
                    Label(L("新建虚拟屏", "New Display"), systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.tealFill))
                }.buttonStyle(.plain).disabled(m.busy)
            }
            if m.recordings.count + standby.count + m.tasks.count * 2 > 3 {
                ScrollView { VStack(spacing: 6) { cards } }.frame(height: 192)
            } else {
                cards
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(LinearGradient(colors: [Theme.teal.opacity(0.10), Theme.teal.opacity(0.03)], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private func openDesktop(create: Bool) {
        afterClosingMenu {
            m.desktop.open(create: create)
            m.present(.desktop)
        }
    }

    @ViewBuilder private var cards: some View {
        if m.showDemo {
            HStack {
                Text(L("图片切换测试 · 演示","Gallery test · Demo"))
                Spacer()
                Button(L("预览","Preview")) { afterClosingMenu { m.activity.preview() } }
                Button(L("结束","End")) { m.activity.endExample() }
            }.controlSize(.small).padding(.vertical,4)
        }
        if let name = m.lastTask, m.tasks.isEmpty {
            HStack {
                VStack(alignment:.leading,spacing:3) {
                    Text(name + L(" · 已结束"," · Ended")).fontWeight(.medium).lineLimit(1)
                    Text(L("测试结果请在 Agent 会话中确认","Check the test result in the agent conversation."))
                        .font(.caption).foregroundStyle(Theme.text2)
                }
                Spacer()
                IconButton(symbol:"xmark",kind:.bare,help:L("收起","Dismiss")) { m.lastTask = nil }
            }.padding(7).background(Theme.card,in:RoundedRectangle(cornerRadius:9))
        }
        ForEach(m.tasks) { task in
            ManagedTaskCard(task:task) {
                afterClosingMenu { m.showOverview(task) }
            }
        }
        ForEach(m.recordings) { info in
            RecordingCard(info: info, large: m.recordings.count == 1 && standby.isEmpty) { preview(info.screen ?? info.id) }
        }
        ForEach(standby) { s in StandbyCard(screen: s) { preview(s.id) } }
    }
}

/// 深色屏框里的实时小画面；点一下开监视窗。
struct MiniScreen: View {
    let id: String
    var large = false
    let led: Color
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            LiveTile(id: id)
                .allowsHitTesting(false)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.bezel))
                .overlay(alignment: .topLeading) {
                    Circle().fill(led).frame(width: 6, height: 6).padding(5)
                }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 14, height: 14)
                        .background(RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.5)))
                        .padding(4)
                }
                .frame(width: large ? 96 : 86, height: large ? 54 : 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("打开监视窗", "Open the monitor window"))
        .accessibilityLabel(L("打开监视窗", "Open the monitor window"))
    }
}

/// 一段录制或一块虚拟屏的实时画面，很小很慢（每秒 5 帧），只在面板开着时采集。
struct LiveTile: View {
    var inOverview = false
    let id: String
    @EnvironmentObject var m: AppModel
    @State private var preview = Preview()

    var body: some View {
        LayerHost(layer: preview.layer)
            .task(id: inOverview || m.panelVisible) {
                guard inOverview || m.panelVisible else { return preview.stop() }
                // 画面出不来就留着黑屏：卡片上别的信息照常能用
                guard let source = try? await m.recorder.previewSource(id) else { return }
                guard !Task.isCancelled else { return }
                try? await preview.start(source, fps: 5, width: 240)
                // 画面不动时一帧都不来：先截一张垫着；刚开始录时窗口可能还在就位，两秒后再垫一张
                await preview.seed(source, width: 240)
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { await preview.seed(source, width: 240) }
            }
            .onDisappear { preview.stop() }
    }
}

struct RecordingCard: View {
    @EnvironmentObject var m: AppModel
    let info: RecordingInfo
    let large: Bool
    let preview: () -> Void

    var body: some View {
        let agent = m.byAgent.contains(info.id)
        HStack(spacing: 8) {
            MiniScreen(id: info.id, large: large, led: Theme.red, open: preview)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    RecordingIcon(info: info).frame(width: 14, height: 14)
                    Text(info.screen.map(m.screenName) ?? info.target).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    if agent { Pill.agent.help(L("agent 发起的录制", "Started by an agent")) }
                }
                HStack(spacing: 4) {
                    Circle().fill(Theme.red).frame(width: 6, height: 6)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(clockText(ctx.date.timeIntervalSince(info.startedAt))).fontWeight(.semibold).foregroundStyle(Theme.redText)
                    }
                    Text(verbatim: "· \(Int(info.size.width))×\(Int(info.size.height))").foregroundStyle(Theme.text2)
                }
                .font(.system(size: 11))
                .monospacedDigit()
                if large {
                    Text(sub).font(.system(size: 10.5)).foregroundStyle(Theme.text3).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                IconButton(symbol: "pip", help: L("打开监视窗", "Open the monitor window"), action: preview)
                IconButton(symbol: "stop.fill", kind: .stop,
                           help: info.screen == nil ? L("停止并放回窗口", "Stop and put the window back") : L("停止录制", "Stop recording")) {
                    m.stopRecording(info.id)
                }
                .disabled(m.stopping.contains(info.id))
                .opacity(m.stopping.contains(info.id) ? 0.5 : 1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(Theme.card)
        .overlay(alignment: .leading) { if agent { Theme.teal.frame(width: 3) } }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.red.opacity(0.28), lineWidth: 1))
    }

    private var sub: String {
        let what: String
        if info.screen != nil {
            what = L("常驻虚拟屏", "Standing screen")
        } else if info.pids.count > 1 {
            what = L("\(info.pids.count) 窗并排", "\(info.pids.count) windows")
        } else {
            what = info.pids.first.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? ""
        }
        return [what, "\(info.fps)fps"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// 一块常驻的虚拟屏（agent 用 offstage screen create 建的），没在录：能看画面、直接录、移除。
struct StandbyCard: View {
    @EnvironmentObject var m: AppModel
    let screen: ScreenInfo
    let preview: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            MiniScreen(id: screen.id, led: Theme.cyan, open: preview)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(m.screenName(screen.id))
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Pill(text: L("待机", "Standby"), fg: Theme.tealDeep, bg: Theme.tealTint, height: 15)
                }
                HStack(spacing: 4) {
                    Text(screen.size.replacingOccurrences(of: "x", with: "×"))
                    if !screen.windows.isEmpty {
                        Text("·")
                        HStack(spacing: 2) {
                            ForEach(screen.windows.prefix(4), id: \.self) { id in
                                if let image = AppModel.icon(window: id) { Image(nsImage: image).resizable().frame(width: 12, height: 12) }
                            }
                        }
                        Text(L("\(screen.windows.count) 窗", screen.windows.count == 1 ? "1 window" : "\(screen.windows.count) windows"))
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(Theme.text2)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                IconButton(symbol: "circle.fill", kind: .record, help: L("录制此虚拟屏", "Record this screen")) { m.recordScreen(screen.id) }
                    .disabled(m.busy)
                IconButton(symbol: "eject.fill", kind: .eject, help: L("移除虚拟屏并放回窗口", "Remove the screen and put its windows back")) {
                    afterClosingMenu {
                        m.desktop.open(id: screen.id)
                        m.desktop.prompt = .remove(screen.id)
                        m.present(.desktop)
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.teal.opacity(0.3), lineWidth: 1))
    }
}

// MARK: 成片

/// 刚录完的那一段：封面、大小，直接播放或在访达里找到。点 × 或再开一段就收起，进「最近录制」。
struct DoneZone: View {
    @EnvironmentObject var m: AppModel
    let item: FinishedItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                SecHead(title: item.restored ? L("录制已完成 · 窗口已归位", item.windows == 1 ? "Recorded · Window Put Back" : "Recorded · Windows Put Back") : L("录制已完成", "Recorded"),
                        color: Theme.greenText)
                Button { m.dismissFinished() } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text3)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("收起", "Dismiss"))
            }
            HStack(spacing: 9) {
                Button { NSWorkspace.shared.open(item.url) } label: {
                    Poster(url: item.url, play: 22)
                        .frame(width: 90, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(alignment: .bottomTrailing) {
                            Text(clockText(item.seconds)).font(.system(size: 9.5, weight: .medium)).monospacedDigit().foregroundStyle(.white)
                                .padding(.horizontal, 3).frame(height: 13)
                                .background(RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.6))).padding(3)
                        }
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.green)
                        Text(item.url.lastPathComponent).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        Text(verbatim: "\(sizeText(item.bytes)) · \(item.width)×\(item.height) · \(ago(ctx.date))")
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.text2).lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Button { NSWorkspace.shared.open(item.url) } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "play.fill").font(.system(size: 7.5))
                                Text(L("播放", "Play"))
                            }
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                            .padding(.horizontal, 9).frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.tealFill))
                        }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                            Text(L("在访达中显示", "Show in Finder"))
                                .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
                                .padding(.horizontal, 9).frame(height: 22)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill))
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.green.opacity(0.34), lineWidth: 1))
        }
        .padding(.horizontal, 10)
        .padding(.top, 7)
        .padding(.bottom, 8)
        .background(Theme.green.opacity(0.06))
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private func ago(_ now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(item.date) / 60)
        return minutes < 1 ? L("刚刚", "just now") : L("\(minutes) 分钟前", "\(minutes) min ago")
    }
}

// MARK: 选对象

/// 一个可以选的对象：点整行只选它；点行首的环（或按着 ⌘ 点行）加进多选，再点拿出来。
struct Pick<Content: View>: View {
    @EnvironmentObject var m: AppModel
    let item: TargetItem
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            Button { m.select(item.id, extend: true) } label: {
                CheckRing(mark: m.mark(item.id)).frame(width: 27).frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("点环多选：几个窗口并排在一块虚拟屏上一起录", "Click rings to pick several windows and record them side by side on one virtual screen"))
            .accessibilityLabel(L("多选 ", "Add ") + label)
            Button { m.select(item.id, extend: NSApp.currentEvent?.modifierFlags.contains(.command) == true) } label: {
                content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }
}

/// Agent 任务空间（两列虚线卡）和应用窗口（带小图的行）。
struct TargetSections: View {
    @EnvironmentObject var m: AppModel
    /// 窗口多于这个行数就在里面滚动
    let maxRows: Int

    var body: some View {
        let spaces = m.targets.filter { if case .space = $0.kind { true } else { false } }
        let windows = m.targets.filter { if case .window = $0.kind { true } else { false } }
        if m.targets.isEmpty {
            Label(L("没找到可以录的窗口", "No windows to record"), systemImage: "rectangle.dashed")
                .font(.system(size: 12))
                .foregroundStyle(Theme.text2)
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
        }
        if !spaces.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                SecHead(title: L("Agent 任务空间", "Agent Spaces"), meta: "\(spaces.count)")
                ForEach(Array(stride(from: 0, to: spaces.count, by: 2)), id: \.self) { i in
                    HStack(spacing: 6) {
                        SpaceCard(item: spaces[i])
                        if i + 1 < spaces.count {
                            SpaceCard(item: spaces[i + 1])
                        } else if spaces.count > 1 {
                            Color.clear.frame(maxWidth: .infinity).frame(height: 1)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 7)
            .padding(.bottom, 4)
        }
        if !windows.isEmpty {
            let picked = m.selected.filter { $0.hasPrefix("window:") }.count
            VStack(alignment: .leading, spacing: 4) {
                SecHead(title: L("应用窗口", "Windows"),
                        meta: m.selected.count > 1 ? L("已选 \(picked) / \(windows.count)", "\(picked) of \(windows.count) selected") : "\(windows.count)")
                // 行数少时不套滚动区域：滚动区域的高度一变，面板窗口不会跟着缩（2026-12-06 虚拟机里见过上下各多出一条空白）
                let rows = VStack(spacing: 1) {
                    ForEach(windows) { t in
                        if case .window(let w) = t.kind { WindowRow(item: t, w: w) }
                    }
                }
                if windows.count > maxRows {
                    ScrollView { rows }.frame(height: CGFloat(maxRows) * 31 - 1)
                } else {
                    rows
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 5)
            .padding(.bottom, 4)
        }
    }
}

struct SpaceCard: View {
    @EnvironmentObject var m: AppModel
    let item: TargetItem

    var body: some View {
        let on = m.selected.contains(item.id)
        Pick(item: item, label: L("Agent 空间 ", "Agent space ") + item.title) {
            HStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    if let image = Ego.app()?.icon {
                        Image(nsImage: image).resizable().frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "sparkles").font(.system(size: 12)).foregroundStyle(Theme.teal).frame(width: 18, height: 18)
                    }
                    Text("✦").font(.system(size: 6.5, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 10, height: 10).background(Circle().fill(Theme.teal)).offset(x: 3, y: 3)
                }
                Text(item.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if item.ghost {
                    Image(systemName: "rectangle.dashed").font(.system(size: 11)).foregroundStyle(Theme.teal.opacity(0.75))
                        .help(L("现在没有窗口，开始录制时自动开窗", "No window yet: it opens in one when recording starts"))
                }
            }
            .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Theme.teal.opacity(0.10) : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Theme.teal.opacity(on ? 0.6 : 0.36), style: StrokeStyle(lineWidth: 1, dash: on ? [] : [3, 2.5])))
    }
}

struct WindowRow: View {
    @EnvironmentObject var m: AppModel
    let item: TargetItem
    let w: WindowInfo

    var body: some View {
        let on = m.selected.contains(item.id)
        Pick(item: item, label: w.app + " " + item.title) {
            HStack(spacing: 8) {
                WindowThumb(id: w.id, pid: w.pid).frame(width: 32, height: 22)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(item.title).font(.system(size: 13)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    if !w.title.isEmpty, w.title != w.app {
                        Text(w.app).font(.system(size: 11)).foregroundStyle(Theme.text3).lineLimit(1).fixedSize()
                    }
                }
                .opacity(w.minimized ? 0.6 : 1)
                Spacer(minLength: 0)
                if w.minimized {
                    Pill(text: L("最小化", "Minimized"), fg: Theme.amberText, bg: Theme.amberTint)
                } else if w.otherDesktop {
                    Pill(text: L("其他桌面", "Other Desktop"), fg: Theme.text2, bg: Theme.fill)
                }
            }
            .padding(.trailing, 6)
        }
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 6).fill(on ? Theme.teal.opacity(0.09) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Theme.teal.opacity(0.28) : .clear, lineWidth: 1))
    }
}

/// 窗口的小图，右下角压着应用图标。还没截到（或系统不给截）时是一块灰底。
struct WindowThumb: View {
    @EnvironmentObject var m: AppModel
    let id: Int
    let pid: Int32
    var badge: CGFloat = 13

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.fill
                if let image = m.thumbs[id] {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top).clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3.5))
            .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(Theme.line, lineWidth: 0.5))
            .overlay(alignment: .bottomTrailing) {
                if badge > 0, let icon = NSRunningApplication(processIdentifier: pid)?.icon {
                    Image(nsImage: icon).resizable().frame(width: badge, height: badge).offset(x: 3, y: 2)
                }
            }
        }
    }
}

// MARK: 录制栏

/// 选了两个以上：照并排录的摆法画一块小屏，编号就是从左到右的次序。
struct StageDock: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        let items = m.selectedItems
        let (w, h) = m.resolvedSize
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("虚拟屏并排预览", "Side by Side on One Virtual Screen")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.tealDeep)
                Text(verbatim: "\(w)×\(h)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Theme.text3)
                Spacer(minLength: 0)
                Button(L("清空", "Clear")) { m.selected = [] }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.tealInk)
            }
            GeometryReader { geo in
                let cells = Recorder.tile(items.count, in: CGSize(width: geo.size.width - 6, height: geo.size.height - 6))
                ZStack(alignment: .topLeading) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, t in
                        pane(i + 1, t)
                            .frame(width: cells[i].width - 2, height: cells[i].height - 2)
                            .offset(x: cells[i].minX + 4, y: cells[i].minY + 4)
                    }
                }
            }
            .frame(height: 62)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.bezel))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.teal, lineWidth: 1.5))
            HStack {
                Chip(text: L("\(items.count) 窗合成 1 段 · \(m.fps)fps", "\(items.count) windows, 1 video · \(m.fps)fps"))
                Spacer(minLength: 0)
                RecordButton(title: L("并排录制 (\(items.count))", "Record Together (\(items.count))"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.teal.opacity(0.06))
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    @ViewBuilder
    private func pane(_ n: Int, _ t: TargetItem) -> some View {
        ZStack(alignment: .topLeading) {
            switch t.kind {
            case .window(let w):
                WindowThumb(id: w.id, pid: w.pid, badge: 0)
            case .space:
                RoundedRectangle(cornerRadius: 3.5).fill(.white.opacity(0.08))
                    .overlay { Text("✦").font(.system(size: 14)).foregroundStyle(Theme.cyan) }
            }
            HStack(spacing: 2) {
                Text(verbatim: "\(n)").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 11, height: 11).background(Circle().fill(Theme.tealFill))
                if case .window(let w) = t.kind, let icon = NSRunningApplication(processIdentifier: w.pid)?.icon {
                    Image(nsImage: icon).resizable().frame(width: 10, height: 10)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.55)))
            .padding(2)
        }
    }
}

/// 只选了一个或还没选：左边是会用的画面大小和帧率（点了去设置里改），右边是录制键。
struct ActionBar: View {
    @EnvironmentObject var m: AppModel
    let openSettings: () -> Void

    var body: some View {
        let (w, h) = m.resolvedSize
        HStack {
            Button(action: openSettings) {
                Chip(text: m.recordings.isEmpty ? "\(w)×\(h) · \(m.fps)fps" : L("再开一路 · \(h)p", "One more · \(h)p"))
            }
            .buttonStyle(.plain)
            .help(L("在设置里改画面大小和帧率", "Change the size and frame rate in Settings"))
            Spacer(minLength: 0)
            RecordButton(title: L("录制", "Record"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }
}

struct RecordButton: View {
    @EnvironmentObject var m: AppModel
    let title: String

    var body: some View {
        let ready = !m.selected.isEmpty && !m.busy
        Button { m.startSelected() } label: {
            HStack(spacing: 5) {
                Circle().frame(width: 7, height: 7)
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(ready ? Color.white : Theme.text3)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(ready ? Theme.red : Theme.fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .accessibilityLabel(title)
    }
}

/// 出错时的一条：说清哪里不对，点 × 收起。
struct NoticeBar: View {
    @EnvironmentObject var m: AppModel
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.amber).padding(.top, 1)
            Text(text).font(.system(size: 11.5)).foregroundStyle(Theme.amberText).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { m.notice = nil } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.amberText).frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("收起", "Dismiss"))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.amberTint))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

// MARK: 最近录制

struct RecentSection: View {
    @EnvironmentObject var m: AppModel
    /// 上面卡片多的时候先折成一行
    let folded: Bool
    /// 最新那段在成片卡里，这里是更早的
    let earlier: Bool
    @State private var open = false

    var body: some View {
        if !m.recents.isEmpty {
            let title = earlier ? L("更早录制", "Earlier") : L("最近录制", "Recent")
            VStack(alignment: .leading, spacing: 3) {
                if folded {
                    Button { open.toggle() } label: {
                        HStack {
                            Text(title + " · " + L("\(m.recents.count) 段视频", m.recents.count == 1 ? "1 video" : "\(m.recents.count) videos"))
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2)
                            Spacer(minLength: 0)
                            Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text3)
                        }
                        .frame(height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    SecHead(title: title)
                }
                if !folded || open {
                    ForEach(m.recents) { r in row(r) }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 5)
            .padding(.bottom, 5)
            .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        }
    }

    private func row(_ r: RecentItem) -> some View {
        HStack(spacing: 8) {
            Button { NSWorkspace.shared.open(r.url) } label: {
                HStack(spacing: 8) {
                    Poster(url: r.url, play: 11).frame(width: 28, height: 18).clipShape(RoundedRectangle(cornerRadius: 3))
                    Text(r.name).font(.system(size: 12)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    if r.bytes > 0 {
                        Text("\(clockText(r.seconds)) · \(sizeText(r.bytes))").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Theme.text3)
                            .lineLimit(1).fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(r.url.lastPathComponent)
            .accessibilityLabel(L("播放 ", "Play ") + r.name)
            Button { NSWorkspace.shared.activateFileViewerSelecting([r.url]) } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.text2).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("在访达中显示", "Show in Finder"))
        }
        .frame(height: 27)
        .padding(.leading, 2)
    }
}

// MARK: 授权引导

/// 两项权限没开全时，面板中间只有这一块：各是干什么用的、去哪开。每秒看一次，开好了自己换回正常面板。
struct PermissionGate: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        let done = (m.screenOK ? 1 : 0) + (m.axOK ? 1 : 0)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(done == 0 ? L("需要开启两项系统权限", "Two Permissions Needed") : L("还差一项系统权限", "One More Permission Needed"))
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(L("用于后台虚拟屏录制与窗口自动归位", "To record on a hidden virtual screen and put windows back"))
                        .font(.system(size: 11)).foregroundStyle(Theme.text2)
                }
            }
            VStack(spacing: 6) {
                card("display", L("屏幕录制", "Screen Recording"), L("捕获虚拟屏画面与窗口缩略图", "Captures the virtual screen and window thumbnails"),
                     ok: m.screenOK, primary: true) { m.requestScreen() }
                card("rectangle.on.rectangle", L("辅助功能", "Accessibility"), L("录制前后把窗口移入虚拟屏并放回", "Moves windows onto the virtual screen and back"),
                     ok: m.axOK, primary: m.screenOK) { m.requestAccessibility() }
            }
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { i in
                        Capsule().fill(i < done ? Theme.green : Theme.fill).frame(width: 22, height: 3)
                    }
                }
                // 稿上写的是「授权后自动就绪」；屏幕录制实际要重开 Offstage 才生效
                Text(L("\(done) / 2 已开启 · 屏幕录制开启后要重开 Offstage", "\(done) of 2 on · reopen Offstage after turning on Screen Recording"))
                    .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Theme.text3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                m.refreshPermissions()
            }
        }
    }

    private func card(_ symbol: String, _ name: String, _ desc: String, ok: Bool, primary: Bool, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(ok ? Theme.green : Theme.amber)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(ok ? Theme.green.opacity(0.12) : Theme.amberTint))
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                Text(desc).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if ok {
                Label(L("已开启", "On"), systemImage: "checkmark").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.greenText)
            } else {
                Button(action: action) {
                    Text(L("前往授权", "Open Settings"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(primary ? Color.white : Theme.text)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(primary ? Theme.tealFill : Theme.fill))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("前往授权 ", "Open Settings for ") + name)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }
}
