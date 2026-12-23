import AppKit
import SwiftUI
import OffstageKit

/// 设置窗口：录制、Agent、通用三页。
struct SettingsView: View {
    @EnvironmentObject private var m: AppModel
    @ObservedObject private var log = ChangelogModel.shared
    @State private var agentNote: String?
    @State private var readyVersion: String?

    var body: some View {
        Group {
            switch m.settingsPage {
            case .record: record
            case .agent: agent
            case .general: general
            case .changelog: ChangelogPage { m.settingsPage = .general }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 22)
        .frame(width: 580).fixedSize(horizontal: false, vertical: true)
        // 标签放在标题栏那一条里。窗口按内容定高时会另加标题栏的高度，放进内容里就多算一遍
        .overlay(alignment: .top) { tabs.offset(y: -52) }
        .font(.system(size: 13)).foregroundStyle(Theme.text)
        .background { Theme.bg.ignoresSafeArea() }
        .background(TallTitleBar())
        .task { if Installer.cliInstalled { m.cliConnected = await Installer.connected() } }
        .onAppear {
            m.refreshPermissions()
            m.refreshAgentStatus()
            readyVersion = AppUpdater.shared.readyVersion
            AppUpdater.shared.personHere()
            // 更新后第一次打开设置，先看这一版改了什么
            if log.pending != nil { log.showUpdate(); m.settingsPage = .changelog }
        }
        .onChange(of: m.settingsPage) { agentNote = nil }
        .onDisappear { if m.settingsPage == .changelog { log.record() } }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            tab(L("录制", "Recording"), .record)
            tab("Agent", .agent)
            tab(L("通用", "General"), .general)
        }
        .frame(maxWidth: .infinity).frame(height: 52)
        .contentShape(Rectangle()).gesture(WindowDragGesture())
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }

    private func tab(_ name: String, _ page: AppModel.SettingsPage) -> some View {
        let on = m.settingsPage == page || page == .general && m.settingsPage == .changelog
        return Button { m.settingsPage = page } label: {
            Text(name).fontWeight(on ? .semibold : .medium).foregroundStyle(on ? Theme.text : Theme.text2)
                .padding(.horizontal, 14).frame(height: 28).background(on ? Theme.fill2 : .clear, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: 三页

    private var record: some View {
        VStack(spacing: 16) {
            SettingGroup {
                SettingRow(L("存到", "Save to")) {
                    Text((m.outputDir as NSString).abbreviatingWithTildeInPath).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
                    Key(symbol: nil, kind: .text, label: L("更改…", "Change…"), text: L("更改…", "Change…"), action: chooseFolder)
                }
            }
            SettingGroup {
                SettingRow(L("画面大小", "Size")) {
                    Segments(value: $m.size, options: AppModel.sizes.map { ($0, $0 == "laptop" ? L("笔记本", "Laptop") : String($0.split(separator: "x").last!) + "p") }).help(laptopHelp)
                }
                SettingRow(L("帧率", "Frame rate")) { Segments(value: $m.fps, options: [(30, "30"), (60, "60")]) }
                SettingRow(L("清晰度", "Sharpness")) { Segments(value: $m.scale, options: [(1, "1×"), (2, "2×")]) }
                SettingRow(L("格式", "Format"), m.hevc ? L("文件更小", "Smaller files") : L("哪里都能放", "Plays anywhere"), last: true) {
                    Segments(value: $m.hevc, options: [(false, "H.264"), (true, "HEVC")])
                }
            }
            SettingGroup {
                SettingRow(L("录进指针", "Include the pointer")) { Switch(L("录进指针", "Include the pointer"), $m.cursor) }
                SettingRow(L("录进应用声音", "Include app sound"), last: true) { Switch(L("录进应用声音", "Include app sound"), $m.audio) }
            }
        }
    }

    private var agent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingGroup {
                if m.cliInstalled, m.cliConnected == false {
                    SettingRow(L("命令行没有回应", "The command line isn’t responding"), L("退出所有 Offstage，再从「应用程序」打开一次", "Quit every copy of Offstage, then open it from Applications")) {
                        Key(symbol: nil, kind: .main, label: L("重新检查", "Check again"), text: L("重新检查", "Check again"), size: 28, id: "settings.retry") {
                            Task { m.cliConnected = await Installer.connected() }
                        }
                    }
                } else {
                    SettingRow(L("命令行", "Command line"), "~/.local/bin/offstage") {
                        Key(symbol: nil, kind: .text, label: L("复制给其他 Agent 的说明", "Copy instructions for another agent"), text: L("复制说明", "Copy instructions"), action: copySkill)
                        if m.cliInstalled { Good() } else {
                            Key(symbol: nil, kind: .main, label: L("安装", "Install"), text: L("安装", "Install"), size: 28, id: "settings.tools") {
                                run { try Installer.installCLI() }
                                Task { m.cliConnected = await Installer.connected() }
                            }
                        }
                    }
                }
                ForEach(Installer.targets) { t in
                    let state = m.skillStates[t.id] ?? .noAgent
                    SettingRow(t.name, state == .noAgent ? L("这台 Mac 上没找到", "Not found on this Mac") : "", last: t.id == Installer.targets.last?.id) {
                        Switch(t.name, Binding(get: { state == .installed }, set: { on in run { if on { try Installer.install(t) } else { try Installer.remove(t) } } }))
                            .disabled(state == .noAgent).help(t.label)
                    }
                }
            }
            if let agentNote { Text(agentNote).font(.system(size: 12)).foregroundStyle(Theme.text2).padding(.horizontal, 14).fixedSize(horizontal: false, vertical: true) }
            SettingGroup {
                SettingRow(L("任务开始时提醒", "Tell me when a task starts")) {
                    Key(symbol: nil, kind: .text, label: L("试一下", "Try it"), text: L("试一下", "Try it"), id: "settings.demo") { m.activity.tryExample() }.disabled(!m.tasks.isEmpty)
                    Switch(L("任务开始时提醒", "Tell me when a task starts"), $m.bannerEnabled)
                }
                SettingRow(L("任务结束后，屏留着", "Keep displays after a task"), L("下个任务直接用，屏幕少闪一次", "The next task reuses them, so your screens flicker less"), last: true) {
                    Segments(value: $m.keepDisplays, options: [("0", L("不留", "Off")), ("10", L("10 分钟", "10 min")), ("always", L("一直", "Always"))])
                }
            }
        }
    }

    private var general: some View {
        VStack(spacing: 16) {
            SettingGroup { Permissions() }
            SettingGroup {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Offstage " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")).fontWeight(.medium).help(AppUpdater.version)
                        Text(updateLine).font(.system(size: 12)).foregroundStyle(Theme.text2)
                    }
                    Spacer()
                    Key(symbol: nil, kind: .text, label: L("更新记录", "Release notes"), text: L("更新记录", "Release notes"), id: "settings.changelog") { log.showAll(); m.settingsPage = .changelog }
                    if AppUpdater.enabled {
                        Key(symbol: nil, kind: .text, label: L("检查更新", "Check now"), text: L("检查更新", "Check now")) { AppUpdater.shared.checkForUpdates() }
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

    private var laptopHelp: String {
        AppModel.laptopSize == nil ? L("这台 Mac 没有笔记本屏幕，选它按 1920 × 1080 录", "This Mac has no laptop screen; that choice records at 1920 × 1080")
            : L("笔记本屏幕：", "Laptop screen: ") + AppModel.sizeLabel("laptop")
    }

    private var updateLine: String {
        if let readyVersion { return L("新版本 \(readyVersion) 已下载", "Version \(readyVersion) is ready") }
        return AppUpdater.enabled ? L("自动更新已开", "Updates automatically") : L("自测构建，不自动更新", "Local build, no automatic updates")
    }

    // MARK: 操作

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: m.outputDir)
        if panel.runModal() == .OK, let url = panel.url { m.outputDir = url.path }
    }

    /// 装或撤命令行、说明；出错把原因写在卡片下面
    private func run(_ action: () throws -> Void) {
        do {
            try action()
            agentNote = nil
        } catch { agentNote = error.localizedDescription }
        m.refreshAgentStatus()
    }

    private func copySkill() {
        guard let text = Installer.skillText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        agentNote = L("已复制，贴给别的 Agent 就能用", "Copied. Paste it to any other agent.")
    }
}

// MARK: 零件

/// 一组设置的底
struct SettingGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0, content: content).background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 0.5))
    }
}

struct SettingRow<Content: View>: View {
    let name: String
    let detail: String
    let last: Bool
    let content: () -> Content

    init(_ name: String, _ detail: String = "", last: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.name = name
        self.detail = detail
        self.last = last
        self.content = content
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).fontWeight(.medium)
                if !detail.isEmpty { Text(detail).font(.system(size: 12)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true) }
            }.layoutPriority(1)
            Spacer(minLength: 8)
            content()
        }
        .padding(.horizontal, 14).padding(.vertical, 7).frame(minHeight: 46)
        .overlay(alignment: .bottom) { if !last { Theme.line.frame(height: 1) } }
    }
}

struct Good: View {
    var body: some View {
        Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26).background(Theme.fill, in: Circle())
            .accessibilityLabel(L("已就绪", "Ready"))
    }
}

struct Switch: View {
    let label: String
    @Binding var on: Bool
    init(_ label: String, _ on: Binding<Bool>) {
        self.label = label
        _on = on
    }

    var body: some View {
        Toggle(label, isOn: $on).toggleStyle(.switch).labelsHidden().tint(Theme.dyn(0x14171C, 0x5C96FF)).controlSize(.small)
    }
}

/// 两项系统权限。设置、菜单栏面板和首次使用用同一份；没开全时每秒看一次。
struct Permissions: View {
    @EnvironmentObject private var m: AppModel
    var last = true

    var body: some View { Rows(setup: m.setup, last: last) }

    private struct Rows: View {
        @ObservedObject var setup: SetupController
        @EnvironmentObject private var m: AppModel
        let last: Bool

        var body: some View {
            VStack(spacing: 0) {
                // 屏幕录制打开后，系统要等 Offstage 重开才认
                SettingRow(L("屏幕录制", "Screen Recording"), setup.restartNeeded ? L("打开后要重开一次 Offstage", "Reopen Offstage after turning it on") : L("看画面、录制", "To watch and record")) {
                    if setup.restartNeeded {
                        Key(symbol: nil, kind: .main, label: L("重新打开 Offstage", "Reopen Offstage"), text: L("重新打开", "Reopen"), size: 28, id: "setup.reopen") { setup.reopen(Bundle.main.bundleURL) }
                    } else if m.screenOK { Good() } else {
                        Key(symbol: nil, kind: .text, label: L("打开屏幕录制", "Turn on Screen Recording"), text: L("打开", "Turn on"), id: "setup.screen") { setup.requestScreen() }
                    }
                }
                SettingRow(L("辅助功能", "Accessibility"), L("移动窗口、发送操作", "To move windows and send input"), last: last) {
                    if m.axOK { Good() } else {
                        Key(symbol: nil, kind: .text, label: L("打开辅助功能", "Turn on Accessibility"), text: L("打开", "Turn on"), id: "setup.accessibility") { m.requestAccessibility() }
                    }
                }
            }
            .task {
                while !Task.isCancelled, !(m.axOK && m.screenOK) {
                    try? await Task.sleep(for: .seconds(1))
                    setup.refresh()
                }
            }
        }
    }
}

/// 分段选择：灰底槽里一块白色的是选中的。
struct Segments<T: Hashable>: View {
    @Binding var value: T
    let options: [(T, String)]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { option in
                let on = option.0 == value
                Button { value = option.0 } label: {
                    Text(option.1).fontWeight(on ? .semibold : .regular).monospacedDigit().foregroundStyle(on ? Theme.text : Theme.text2)
                        .padding(.horizontal, 13).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Theme.knob : .clear).shadow(color: .black.opacity(on ? 0.18 : 0), radius: 1.5, y: 1))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
        }.padding(2).background(Theme.fill, in: RoundedRectangle(cornerRadius: 9)).fixedSize()
    }
}
