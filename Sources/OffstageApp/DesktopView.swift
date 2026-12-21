import AppKit
import SwiftUI
import OffstageKit

/// 只观察总览所在的窗口。应用前台状态无法区分总览、菜单和独立监视窗。
private struct OverviewVisibility: NSViewRepresentable {
    let state: DesktopState
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.state = state }

    final class Probe: NSView {
        weak var state: DesktopState?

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
    }
}

struct DesktopView: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filter = ""
    @State private var previewLayout = false

    var body: some View {
        HStack(spacing: 0) {
            if !state.expanded {
                sidebar.frame(width: 224)
                    .background(.thinMaterial)
                Divider()
            }
            VStack(spacing: 0) {
                if !state.expanded { strip; Divider() }
                if let task = state.current.flatMap(m.managed) {
                    if state.exposed || task.manual {
                        ManagedDesktopView(state:state, task:task)
                    }
                } else if let id = state.current, let layout = state.layout {
                    toolbar(id, layout)
                    GeometryReader { geo in
                        let frame = DesktopGeometry(layout.area.size).image(in: geo.size)
                        if state.exposed || state.canControl(id) {
                            DesktopCanvas(state: state, id: id, layout: layout, control: state.canControl(id))
                                .id(id)
                                .frame(width: frame.width, height: frame.height)
                                .overlay {
                                    if previewLayout, state.canControl(id), !m.busy, state.prompt == nil,
                                       let plan = layout.arrangement, plan.showsPreview {
                                        placementPreview(plan, scale: frame.width / layout.area.width)
                                    }
                                }
                                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        }
                    }.padding(.horizontal, 14)
                    footer(id, layout)
                } else {
                    macGrid
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .foregroundStyle(Theme.text)
        .frame(minWidth: 820, minHeight: 515)
        .ignoresSafeArea(.container, edges: .top)
        .background(OverviewVisibility(state: state))
        .overlay(alignment: .bottom) {
            if let notice = m.notice {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text(notice).lineLimit(3).frame(maxWidth: 440)
                    IconButton(symbol: "xmark", kind: .bare, help: L("关闭", "Dismiss")) { m.notice = nil }
                }
                .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).shadow(radius: 5)
                .padding(.bottom, 42)
            }
        }
        .sheet(item: $state.prompt) { action in DesktopSheet(state: state, action: action) }
        .onExitCommand { if state.controlling { state.viewOnly() } else { state.expanded = false } }
        .onAppear { state.appear() }
        .onDisappear { state.disappear() }
        .onChange(of: m.byAgent) { state.sync() }
        .onChange(of: state.current) { filter = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in state.reload() }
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

    private var shouldPoll: Bool {
        state.exposed && (!m.screens.isEmpty || state.current != nil)
    }

    private var filtered: [WindowInfo] {
        let busy = m.unavailableWindows
        return state.local.filter { w in
            !busy.contains(w.id) && (filter.isEmpty || w.title.localizedCaseInsensitiveContains(filter)
                || w.app.localizedCaseInsensitiveContains(filter))
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 24, height: 24)
                Text(verbatim: "Offstage").font(.system(size: 14, weight: .semibold))
            }.padding(.horizontal, 16).frame(height: 51).contentShape(Rectangle()).gesture(WindowDragGesture())
            header(L("本机窗口", "Mac windows"), filtered.count)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                let placeholder = L("搜索应用或窗口", "Search apps or windows")
                TextField(placeholder, text: $filter, prompt: Text(placeholder).foregroundColor(Theme.text2))
                    .textFieldStyle(.plain).font(.system(size: 12))
                if !filter.isEmpty {
                    IconButton(symbol: "xmark.circle.fill", kind: .bare, help: L("清空", "Clear")) { filter = "" }
                }
            }
            .foregroundStyle(Theme.text2).padding(.horizontal, 8).frame(height: 29)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12).padding(.bottom, 6)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filtered) { w in localItem(w, large: false) }
                    if filtered.isEmpty {
                        Text(L("没有可用的窗口", "No matching windows")).foregroundStyle(Theme.text2).padding(10)
                    }
                }.padding(.horizontal, 7)
            }
            .modifier(WindowDrop { item, _ in state.move(item, to: nil) })
            if let layout = state.layout, let id = state.current {
                Divider()
                header(L("屏内窗口", "On this display"), layout.windows.count)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(layout.windows) { w in
                            HStack(spacing: 5) {
                                Button {
                                    state.focus(w)
                                } label: {
                                    HStack {
                                        icon(w.pid, 22)
                                        Text(w.title).font(.system(size: 12, weight: .medium))
                                            .lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 1)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if !layout.temporary {
                                    IconButton(symbol: "arrow.uturn.backward", kind: .bare, help: L("移回本机", "Return to Mac")) {
                                        state.move(WindowDrag(w.id, from: id), to: nil)
                                    }
                                }
                            }.padding(.horizontal, 7).frame(height: 34)
                                .background(state.focused == w.id ? Theme.tealTint : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .disabled(!state.canControl(id) || m.busy)
                        }
                        if layout.windows.isEmpty { Text(L("还没有窗口", "No windows yet")).foregroundStyle(Theme.text2) }
                    }
                }.frame(height: CGFloat(min(4, max(1, layout.windows.count))) * 36).padding(.horizontal, 9).padding(.bottom, 8)
            }
            Divider()
            HStack {
                newButton
                Spacer()
                IconButton(symbol: "arrow.clockwise", kind: .bare, help: L("刷新本机窗口", "Refresh windows")) { state.reload() }
            }.padding(.horizontal, 14).frame(height: 42)
        }
    }

    private func header(_ name: String, _ count: Int) -> some View {
        HStack {
            Text(name).fontWeight(.semibold)
            Spacer()
            Text(verbatim: String(count)).monospacedDigit()
        }.font(.system(size: 12)).foregroundStyle(Theme.text2).padding(.horizontal, 15).padding(.vertical, 8)
    }

    private func icon(_ pid: pid_t, _ size: CGFloat) -> some View {
        Image(nsImage: NSRunningApplication(processIdentifier: pid)?.icon ?? NSImage())
            .resizable().frame(width: size, height: size)
    }

    private func thumbnail(_ w: WindowInfo, large: Bool) -> some View {
        ZStack {
            Theme.fill
            if let img = state.thumbs[w.id] {
                Image(nsImage: img).resizable().scaledToFit()
            } else {
                icon(w.pid, large ? 46 : 26)
            }
        }.clipShape(RoundedRectangle(cornerRadius: large ? 7 : 4))
    }

    private func localItem(_ w: WindowInfo, large: Bool) -> some View {
        Button {
            state.insert(WindowDrag(w.id))
        } label: {
            let name = w.title.isEmpty ? w.app : w.title
            if large {
                VStack(spacing: 6) {
                    thumbnail(w, large: true).frame(height: 110).shadow(radius: 3)
                    HStack(spacing: 5) {
                        icon(w.pid, 21)
                        Text(name).lineLimit(1).truncationMode(.middle).foregroundStyle(.white)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Theme.bezel.opacity(0.75), in: Capsule())
                }
            } else {
                HStack(spacing: 9) {
                    thumbnail(w, large: false).frame(width: 54, height: 35)
                        .overlay(alignment: .bottomTrailing) { icon(w.pid, 21).offset(x: 4, y: 4) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        Text(w.app).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "circle.grid.2x3.fill").font(.system(size: 9)).foregroundStyle(Theme.text3)
                }.padding(.horizontal, 8).frame(height: 53).contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .help(L("拖到虚拟屏，或点一下移入", "Drag to a display or click to move"))
        .accessibilityLabel(L("移入 ", "Move ") + w.app + " " + w.title)
        .overlay(WindowDragSource(item: WindowDrag(w.id), icon: NSRunningApplication(processIdentifier: w.pid)?.icon) {
            state.insert(WindowDrag(w.id))
        })
    }

    private var macGrid: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("这台 Mac", "This Mac"), systemImage: "laptopcomputer").fontWeight(.semibold)
                Spacer()
                newButton
            }.frame(height: 48)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 255), spacing: 26)], spacing: 22) {
                    ForEach(filtered) { w in
                        localItem(w, large:true)
                            .overlay(alignment:.topTrailing) {
                                Button { state.closeWindow(w) } label: {
                                    Image(systemName:"xmark").font(.system(size:10,weight:.bold))
                                        .foregroundStyle(Color(nsColor:NSColor(hex:0x263140)))
                                        .frame(width:20,height:20).background(.white.opacity(0.95),in:Circle())
                                        .shadow(color:.black.opacity(0.24),radius:2,y:1)
                                        .frame(width:28,height:28).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(state.closing.contains(w.id) || m.busy)
                                .help(L("关闭窗口","Close window"))
                                .accessibilityLabel(L("关闭窗口 ","Close window ") + (w.title.isEmpty ? w.app : w.title))
                                .accessibilityIdentifier("local.close.\(w.id)")
                                .offset(x:8,y:-8)
                            }
                            .transition(.opacity)
                    }
                }.padding(22)
                .animation(reduceMotion ? .linear(duration:0.13) : .easeOut(duration:0.24),value:filtered.map(\.id))
            }
            .background(LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x637EAA)), Color(nsColor: NSColor(hex: 0x304966))],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(L("将窗口拖到上方的虚拟屏或加号", "Drag a window to a display or the plus above"))
                .font(.system(size: 12)).foregroundStyle(Theme.text2).frame(height: 38)
        }.padding(.horizontal, 14)
    }

    private var newButton: some View {
        Button {
            state.prompt = .create(nil)
        } label: {
            Label(L("新建虚拟屏", "New Display"), systemImage: "plus")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.tealInk)
        }.buttonStyle(.plain).disabled(m.busy)
    }

    private var strip: some View {
        GeometryReader { geo in
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 19) {
                        tile(nil)
                        Divider().frame(height: 68)
                        ForEach(m.desktopIDs, id: \.self) { id in tile(id).id(id) }
                        Button {
                            state.prompt = .create(nil)
                        } label: {
                            VStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.text3, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    .frame(width: 102, height: 58).overlay(Image(systemName: "plus").font(.system(size: 19)))
                                Text(L("新建虚拟屏", "New Display")).font(.system(size: 11.5))
                            }.foregroundStyle(Theme.text2).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(m.busy)
                        .modifier(WindowDrop { item, _ in state.prompt = .create(item) })
                    }.padding(.horizontal, 20).frame(minWidth: geo.size.width, minHeight: geo.size.height)
                }
                .onChange(of: state.current, initial: true) {
                    if let id = state.current { reader.scrollTo(id, anchor: .center) }
                }
            }
        }.frame(height: 110).background(Theme.fill)
    }

    private func tile(_ id: String?) -> some View {
        let on = id == state.current
        let recording = id.flatMap(m.recordingOn)
        let agent = id.flatMap(state.agent) != nil
        return Button {
            state.select(id)
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Theme.bezel
                    if let id, state.exposed {
                        if let task = m.managed(id) {
                            ManagedPreview(task: task, thumbnail:true).allowsHitTesting(false)
                        } else { LiveTile(inOverview: true, id: id).allowsHitTesting(false) }
                    } else if id == nil {
                        HStack(spacing: -5) {
                            if filtered.isEmpty { Image(systemName: "laptopcomputer").foregroundStyle(.white) }
                            ForEach(filtered.prefix(3)) { w in icon(w.pid, 30) }
                        }
                    }
                }.frame(width: 102, height: 58)
                    .overlay(alignment: .topTrailing) {
                        if let recording { RecordingClock(info: recording).padding(3) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay { if on { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.teal, lineWidth: 2).padding(-4) } }
                HStack(spacing: 3) {
                    if id == nil { Image(systemName: "laptopcomputer") }
                    Text(id.map(m.screenName) ?? L("这台 Mac", "This Mac")).lineLimit(1).truncationMode(.middle)
                    if agent { Text(verbatim: "✦ Agent").foregroundStyle(Theme.tealInk).font(.system(size: 10)) }
                }.frame(width: 107).font(.system(size: 11.5, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? Theme.tealInk : Theme.text2)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(WindowDrop { item, _ in
            if let id, !m.screens.contains(where: { $0.id == id }) { return }
            state.move(item, to: id)
        })
    }


    private func toolbar(_ id: String, _ layout: DesktopLayout) -> some View {
        let control = state.canControl(id)
        let size = layout.area.size
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "display")
                Text(m.screenName(id)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                if state.agent(on: id) != nil { Pill.agent }
                else if m.recordingOn(id) == nil { Pill(text: L("待机", "Idle"), fg: Theme.tealDeep, bg: Theme.tealTint) }
                Text(verbatim: "\(Int(size.width)) × \(Int(size.height))").font(.system(size: 11)).foregroundStyle(Theme.text2)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                mode(L("预览", "View"), "eye", !control) { state.viewOnly() }
                mode(L("操作", "Control"), "cursorarrow", control) { state.enter() }
            }.padding(3).background(Theme.fill, in: RoundedRectangle(cornerRadius: 9))
            HStack(spacing: 6) {
                ScreenRecordButton(id: id)
                if !layout.temporary {
                    Menu {
                        Button(L("重命名", "Rename")) { state.prompt = .rename(id) }
                        Button(L("全部移回本机", "Return All to Mac")) {
                            state.run { try await m.recorder.restoreWindows(on: id) }
                        }.disabled(!control || m.busy || layout.windows.isEmpty)
                        Divider()
                        Button(L("移除虚拟屏…", "Remove Display…")) { state.prompt = .remove(id) }
                            .disabled(m.recordingOn(id) != nil || m.busy)
                    } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(L("屏幕选项", "Display options"))
                }
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.padding(.horizontal, 15).padding(.leading, state.expanded ? 76 : 0).frame(height: 50)
    }

    private func mode(_ text: String, _ symbol: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: symbol)
                .font(.system(size: 12, weight: .medium)).frame(minWidth: 58).padding(.horizontal, 5).frame(height: 24)
                .foregroundStyle(on ? Color.white : Theme.text2)
                .background(on ? Theme.tealFill : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain)
    }

    private func placementPreview(_ plan: DesktopArrangement, scale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(plan.targets) { target in
                let app = NSRunningApplication(processIdentifier: target.pid)
                RoundedRectangle(cornerRadius: 9)
                    .fill(Theme.teal.opacity(0.21))
                    .strokeBorder(.white.opacity(0.94), lineWidth: 1.5)
                    .overlay {
                        HStack(spacing: 6) {
                            icon(target.pid, 23)
                            Text(app?.localizedName ?? target.title)
                                .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        }
                        .padding(.vertical, 6).padding(.leading, 7).padding(.trailing, 11)
                        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                        .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
                    }
                    .padding(.vertical, 7)
                    .padding(.leading, target.frame.minX == 0 ? 7 : 3)
                    .padding(.trailing, target.id == plan.targets.last?.id ? 7 : 3)
                    .frame(width: target.frame.width * scale, height: target.frame.height * scale)
                    .offset(x: target.frame.minX * scale, y: target.frame.minY * scale)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func hint(_ layout: DesktopLayout, control: Bool) -> String {
        if !control { return L("仅预览 · 双击画面进入操作", "View only · Double-click to control") }
        if layout.windows.contains(where: { !$0.resizable }) {
            return layout.windows.count == 1
                ? L("窗口大小固定，仅可移动", "Fixed size · Drag the title bar to move")
                : L("平铺时，固定大小的窗口只移动", "Tiling keeps fixed-size windows at their original size")
        }
        return L("拖动标题栏移动，拖动边角缩放", "Drag a title bar to move, or an edge to resize")
    }

    private func footer(_ id: String, _ layout: DesktopLayout) -> some View {
        let control = state.canControl(id)
        return HStack(spacing: 9) {
            Label(hint(layout, control: control), systemImage: control ? "cursorarrow" : "eye")
                .lineLimit(1)
            if control {
                Text(verbatim: "esc").font(.system(size: 10)).padding(.horizontal, 4)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 4))
            }
            Spacer()
            if control, let plan = layout.arrangement {
                ArrangementButton(plan: plan, preview: $previewLayout) {
                    state.arrange(on: id, matching: plan)
                }.id(id).disabled(m.busy)
                Divider().frame(height: 15)
            }
            IconButton(symbol: "pip", kind: .bare, help: L("缩到监视窗", "Show monitor")) {
                state.viewOnly()
                openWindow(id: "preview", value: id)
                dismissWindow(id: "desktop")
            }
            IconButton(symbol: state.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       kind: .bare, help: state.expanded ? L("还原预览大小", "Restore preview size") : L("放大预览", "Enlarge preview")) {
                state.expanded.toggle()
            }
        }.font(.system(size: 11.5)).foregroundStyle(Theme.text2).padding(.horizontal, 16).frame(height: 40)
    }
}

private struct ArrangementButton: View {
    let plan: DesktopArrangement
    @Binding var preview: Bool
    let perform: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    private var label: (String, String) {
        switch plan.action {
        case .fill: (L("铺满", "Fill"), "rectangle.inset.filled")
        case .split: (L("左右分屏", "Split"), "rectangle.split.2x1")
        case .tile: (L("平铺", "Tile"), "rectangle.split.2x2")
        case .restore: (L("还原", "Restore"), "arrow.uturn.backward")
        }
    }

    var body: some View {
        let accent = plan.enabled && (plan.action != .restore || hovered)
        let text = label
        Button {
            hovered = false
            preview = false
            perform()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: text.1).font(.system(size: 13, weight: .medium))
                Text(text.0).fontWeight(.medium)
            }
            .frame(width: 84, height: 26)
            .foregroundStyle(accent ? Theme.tealInk : Theme.text2)
            .background(accent ? Theme.tealInk.opacity(hovered ? 0.15 : 0.09) : Theme.fill,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text.0)
        .disabled(!plan.enabled)
        .onHover { hovered = $0 }
        .task(id: hovered && enabled && plan.showsPreview) {
            preview = false
            guard hovered, enabled, plan.showsPreview else { return }
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            withAnimation(.easeOut(duration: 0.14)) { preview = true }
        }
        .onDisappear { preview = false }
    }
}

private struct RecordingClock: View {
    let info: RecordingInfo
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(spacing: 3) {
                Circle().fill(Theme.red).frame(width: 6, height: 6)
                Text(clockText(ctx.date.timeIntervalSince(info.startedAt))).monospacedDigit()
            }.padding(.horizontal, 5).padding(.vertical, 2).foregroundStyle(.white)
                .font(.system(size: 10, weight: .medium)).background(.black.opacity(0.72), in: Capsule())
        }
    }
}

struct ScreenRecordButton: View {
    @EnvironmentObject private var m: AppModel
    let id: String
    var compact = false
    var body: some View {
        let recording = m.recordingOn(id)
        HStack(spacing: 6) {
            if let recording, !compact { RecordingClock(info: recording) }
            Button {
                if let recording { m.stopRecording(recording.id) }
                else { m.recordScreen(id) }
            } label: {
                HStack(spacing: 5) {
                    if recording == nil {
                        Circle().fill(Theme.red).frame(width: 9, height: 9)
                        Text(L("录制", "Record"))
                    } else {
                        RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 8)
                        Text(L("停止", "Stop"))
                    }
                }.font(.system(size: compact ? 11 : 12, weight: .semibold))
                    .padding(.horizontal, 10).frame(height: compact ? 22 : 27)
                    .foregroundStyle(recording != nil || compact ? .white : Theme.text)
                    .background(recording == nil ? Theme.fill : Theme.red, in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(.plain).disabled(m.busy || recording.map { m.stopping.contains($0.id) } == true)
        }
    }
}

private struct DesktopSheet: View {
    @ObservedObject var state: DesktopState
    @EnvironmentObject private var m: AppModel
    let action: DesktopPrompt
    @State private var name = ""
    @State private var size = "laptop"

    private var heading: String {
        switch action {
        case .create: L("新建虚拟屏", "New Display")
        case .rename: L("重命名虚拟屏", "Rename Display")
        case .remove(let id): L("移除「\(m.screenName(id))」？", "Remove “\(m.screenName(id))”?")
        case .choose: L("移入哪块虚拟屏？", "Choose a display")
        case .agent: L("进入 Agent 正在用的屏幕？", "Control the Agent display?")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
                Text(heading).font(.system(size: 16, weight: .semibold))
            }
            switch action {
            case .create, .rename:
                TextField(L("名称（可选）", "Name (optional)"), text: $name).textFieldStyle(.roundedBorder)
                    .onAppear { if case .rename(let id) = action { name = m.screenNames[id] ?? "" } }
                if case .create = action {
                    HStack(spacing: 7) {
                        ForEach(AppModel.sizes, id: \.self) { s in
                            let label = s == "laptop" ? L("笔记本屏幕", "Laptop") : String(s.split(separator: "x").last!) + "p"
                            Button {
                                size = s
                            } label: {
                                VStack(spacing: 5) {
                                    Image(systemName: s == "laptop" ? "laptopcomputer" : "display").font(.system(size: 20))
                                    Text(label).font(.system(size: 12, weight: .semibold))
                                    Text(verbatim: (s == "laptop" ? AppModel.laptopSize ?? "1920x1080" : s).replacingOccurrences(of: "x", with: " × "))
                                        .font(.system(size: 10)).monospacedDigit()
                                }
                                .frame(maxWidth: .infinity).frame(height: 83)
                                .foregroundStyle(size == s ? Theme.tealDeep : Theme.text2)
                                .background(size == s ? Theme.tealTint : Theme.card, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(size == s ? Theme.teal : Theme.line))
                            }.buttonStyle(.plain)
                        }
                    }
                    Text(L("创建后保持待机，点「录制」才会开始录。", "Recording starts only when you click Record."))
                        .foregroundStyle(Theme.text2)
                }
            case .remove:
                Text(L("窗口将回到本机原位，已录制的视频会保留。", "Windows will return to your Mac. Saved recordings will be kept."))
            case .agent:
                Text(L("Agent 会继续运行。你的操作会传给同一块屏幕，也会被录下。", "The Agent will keep running. Your input goes to the same display and is recorded."))
            case .choose(let item):
                ForEach(m.screens) { screen in
                    Button(m.screenName(screen.id)) {
                        state.prompt = nil
                        state.move(item, to: screen.id)
                    }
                }
                Button(L("新建虚拟屏", "New Display")) { state.prompt = .create(item) }
            }
            HStack {
                Spacer()
                Button(L("取消", "Cancel")) { state.prompt = nil }.keyboardShortcut(.cancelAction)
                Group {
                    switch action {
                    case .create(let item):
                        Button(L("创建虚拟屏", "Create Display")) {
                            state.prompt = nil
                            state.create(size: size, name: name, with: item)
                        }
                    case .rename(let id):
                        Button(L("完成", "Done")) { state.rename(id, name); state.prompt = nil }
                    case .remove(let id):
                        Button(L("移除", "Remove"), role: .destructive) { state.prompt = nil; m.removeScreen(id) }
                            .disabled(m.recordingOn(id) != nil)
                    case .agent(let id, let session, let item, let point):
                        Button(L("进入操作", "Control")) {
                            state.prompt = nil
                            state.approve(id, session: session, item: item, point: point)
                        }
                    case .choose: EmptyView()
                    }
                }.keyboardShortcut(.defaultAction).disabled(m.busy)
            }
        }.padding(22).frame(width: 425).fixedSize(horizontal: false, vertical: true)
    }
}
