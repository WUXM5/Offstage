import AppKit
import SwiftUI
import OffstageKit

/// 设置窗口：一页放完，不用滚。三组卡片（录制、给 AI Agent 用、系统权限），底下一条是版本和更新。
struct SettingsView: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var agentNote: String?
    @State private var readyVersion: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                group(L("录制", "Recording")) {
                    row(L("保存到", "Save to")) {
                        pathPill((m.outputDir as NSString).abbreviatingWithTildeInPath)
                        Button(L("更改…", "Change…")) { chooseFolder() }
                    }
                    hair
                    row(L("画面大小", "Size")) {
                        Segments(value: $m.size, options: AppModel.sizes.map {
                            ($0, $0 == "laptop" ? L("笔记本屏幕", "Laptop") : $0.replacingOccurrences(of: "x", with: "×"))
                        })
                        .help(laptopHelp)
                    }
                    hair
                    row(L("帧率与像素", "Frame Rate & Pixels")) {
                        Segments(value: $m.fps, options: [(30, "30 fps"), (60, "60 fps")])
                        Segments(value: $m.scale, options: [(1, L("1× 轻量", "1× Light")), (2, L("2× 清晰", "2× Sharp"))]).padding(.leading, 2)
                    }
                    hair
                    row(L("编码格式", "Codec")) {
                        Segments(value: $m.hevc, options: [(false, L("H.264 通用", "H.264 Compatible")), (true, L("HEVC 省空间", "HEVC Smaller"))])
                    }
                    hair
                    row(L("录入内容", "Include")) {
                        Toggle(L("系统指针", "Pointer"), isOn: $m.cursor)
                        Toggle(L("应用声音", "App Sound"), isOn: $m.audio).padding(.leading, 10)
                    }
                }

                group(L("给 AI Agent 用", "For AI Agents")) {
                    row(L("命令行与 Skill","Command line and skills")) {
                        if let connected = m.cliConnected {
                            dot(connected,connected ? L("已连接","Connected") : L("未连接","Offline"))
                        }
                        Button(L("管理…","Manage…")) { m.setup.open(.tools) }.accessibilityIdentifier("settings.tools")
                        Button(L("复制说明", "Copy Instructions")) { copySkill() }
                    }
                    hair
                    row(L("任务开始时","When a task starts")) {
                        Segments(value:$m.bannerEnabled,options:[
                            (true,L("横幅和菜单栏","Banner and menu bar")),(false,L("仅菜单栏","Menu bar only"))])
                        Button(L("试一下","Try it")) { m.activity.tryExample() }.disabled(!m.tasks.isEmpty)
                            .accessibilityIdentifier("settings.demo")
                    }
                    hair
                    row(L("命令行", "Command Line")) {
                        pathPill("~/.local/bin/offstage")
                        status(m.cliInstalled ? .installed : .missing)
                        if !m.cliInstalled {
                            Button(L("安装", "Install")) { run { try Installer.installCLI() } }.buttonStyle(.borderedProminent)
                        }
                    }
                    ForEach(Installer.targets) { t in
                        let state = m.skillStates[t.id] ?? .noAgent
                        hair
                        row(t.name) {
                            status(state).help(t.label)
                            switch state {
                            case .installed: Button(L("重新安装", "Reinstall")) { run { try Installer.install(t) } }
                            case .missing: Button(L("安装", "Install")) { run { try Installer.install(t) } }.buttonStyle(.borderedProminent)
                            case .noAgent: EmptyView()
                            }
                        }
                    }
                }
                if let agentNote {
                    Text(agentNote).font(.system(size: 11)).foregroundStyle(Theme.text2).padding(.leading, 4).padding(.top, -6)
                        .fixedSize(horizontal: false, vertical: true)
                }

                group(L("系统权限", "Permissions")) {
                    HStack(spacing: 0) {
                        permission(L("屏幕录制", "Screen Recording"), m.screenOK) { m.requestScreen() }
                        Theme.line.frame(width: 1)
                        permission(L("辅助功能", "Accessibility"), m.axOK) { m.requestAccessibility() }
                    }
                    .frame(height: 33)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 14)

            HStack(spacing: 7) {
                Button { m.setup.open(.about) } label: {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 20, height: 20)
                }.buttonStyle(.plain).help(L("关于 Offstage","About Offstage"))
                Text("Offstage \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text).help(AppUpdater.version)
                // 稿上写的是「已是最新版本」；这里只说确实知道的
                Text("· " + updateLine).font(.system(size: 11.5)).foregroundStyle(readyVersion == nil ? Theme.text2 : Theme.tealInk)
                Spacer(minLength: 0)
                Button(L("快速设置…","Quick setup…")) { m.setup.open(.permissions) }
                Button(L("更新记录", "Release Notes")) { showChangelog(update: false) }
                if AppUpdater.enabled {
                    Button(L("检查更新", "Check for Updates")) { AppUpdater.shared.checkForUpdates() }
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 42)
            .background(Theme.fill.opacity(0.6))
            .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        }
        .controlSize(.small)
        .toggleStyle(.switch)
        .tint(Theme.tealFill)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .task { if Installer.cliInstalled { m.cliConnected = await Installer.connected() } }
        .onAppear {
            m.refreshPermissions()
            m.refreshAgentStatus()
            readyVersion = AppUpdater.shared.readyVersion
            AppUpdater.shared.personHere()
            if ChangelogModel.shared.pending != nil { showChangelog(update: true) }
        }
    }

    // MARK: 零件

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text2).padding(.leading, 4)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
        }
    }

    private func row<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.system(size: 13)).foregroundStyle(Theme.text)
            Spacer(minLength: 12)
            content()
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 33)
    }

    private var hair: some View { Theme.line.frame(height: 1).padding(.leading, 12) }

    private func pathPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.fill))
            .layoutPriority(1)
    }

    private func status(_ s: Installer.State) -> some View {
        dot(s == .installed, s == .installed ? L("已安装", "Installed") : s == .missing ? L("未安装", "Not Installed") : L("没检测到", "Not Found"))
    }

    /// 实心绿点：好了；空心灰圈：还没有
    private func dot(_ ok: Bool, _ text: String) -> some View {
        HStack(spacing: 5) {
            if ok {
                Circle().fill(Theme.green).frame(width: 6, height: 6)
            } else {
                Circle().strokeBorder(Theme.text3, lineWidth: 1.2).frame(width: 7, height: 7)
            }
            Text(text).font(.system(size: 11.5)).foregroundStyle(ok ? Theme.greenText : Theme.text2)
        }
        .fixedSize()
    }

    private func permission(_ name: String, _ ok: Bool, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.system(size: 13)).foregroundStyle(Theme.text)
            Spacer(minLength: 8)
            dot(ok, ok ? L("已开启", "On") : L("未开启", "Off"))
            if !ok { Button(L("前往授权", "Open Settings"), action: action) }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
    }

    private var laptopHelp: String {
        let x = { (v: String) in v.replacingOccurrences(of: "x", with: " × ") }
        return AppModel.laptopSize.map { L("笔记本屏幕：\(x($0))", "Laptop screen: \(x($0))") }
            ?? L("这台 Mac 没有笔记本屏幕，选它按 1920 × 1080 录", "This Mac has no laptop screen; that choice records at 1920 × 1080")
    }

    private var updateLine: String {
        if let readyVersion { return L("新版本 \(readyVersion) 已下载", "Version \(readyVersion) is ready") }
        return AppUpdater.enabled ? L("自动更新已开", "Updates automatically") : L("自测构建，不自动更新", "Local build, no automatic updates")
    }

    // MARK: 操作

    func showChangelog(update: Bool) {
        if update { ChangelogModel.shared.showUpdate() } else { ChangelogModel.shared.showAll() }
        NSApp.activate()
        openWindow(id: "changelog")
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: m.outputDir)
        if panel.runModal() == .OK, let url = panel.url { m.outputDir = url.path }
    }

    /// 装命令行或说明；出错把原因写在卡片下面
    func run(_ install: () throws -> Void) {
        do {
            try install()
            agentNote = nil
        } catch {
            agentNote = error.localizedDescription
        }
        m.refreshAgentStatus()
    }

    func copySkill() {
        guard let text = Installer.skillText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        agentNote = L("已复制，可以贴给别的 agent", "Copied. Paste it to any other agent.")
    }
}

/// 分段选择：灰底槽里一块白色的是选中的。
struct Segments<T: Hashable>: View {
    @Binding var value: T
    let options: [(T, String)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { option in
                let on = option.0 == value
                Button { value = option.0 } label: {
                    Text(option.1)
                        .font(.system(size: 11.5, weight: on ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(on ? Theme.text : Theme.text2)
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(on ? Theme.knob : .clear).shadow(color: .black.opacity(on ? 0.14 : 0), radius: 1, y: 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.fill))
        .fixedSize()
    }
}
