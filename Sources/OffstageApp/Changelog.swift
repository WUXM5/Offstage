import AppKit
import SwiftUI
import OffstageKit

/// 更新说明：每一版改了什么，几句大白话。照 AuthBaton 的做法：更新后菜单栏面板顶上提示一行、打开设置时弹出，
/// 关掉才算看过；全新安装不弹；设置里「更新记录…」随时看全部。
struct ReleaseNote: Identifiable {
    struct Item: Identifiable {
        let title: String
        let detail: String
        var id: String { title }
    }
    let version: String
    let month: Int
    let day: Int
    let items: [Item]
    var id: String { version }
    var date: String {
        L("\(month)月\(day)日", "\(["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][month - 1]) \(day)")
    }
}

enum Changelog {
    /// 新的在前。每版一到三条：先说改了什么，再说对你有什么用，不写技术细节。
    static let notes: [ReleaseNote] = [
        ReleaseNote(version: "0.7.2", month: 12, day: 21, items: [
            .init(title: L("拖动只读预览", "Move the read-only preview"),
                  detail: L("拖动标题栏、画面或底栏就能移开预览窗，同时还能在原窗口打字。",
                            "Drag the title, picture or bottom bar to move the preview while you keep typing in your app.")),
            .init(title: L("减少预览时的误暂停", "Fewer unexpected pauses"),
                  detail: L("Offstage 会等系统共享标记显示完整，遇到应用对话框时仍会暂停自动操作。",
                            "Offstage gives the macOS sharing indicator time to appear and still pauses automation for app dialogs.")),
        ]),
        ReleaseNote(version: "0.7.1", month: 12, day: 21, items: [
            .init(title: L("全新柔光图标", "A new app icon"),
                  detail: L("深蓝底上的光圈托起一扇小窗，在访达、快速设置和任务提醒中都能认出 Offstage。",
                            "Look for a small window over a soft glow on deep blue in Finder, Quick Setup and task banners.")),
            .init(title: L("菜单栏图标更醒目", "Easier to spot in the menu bar"),
                  detail: L("圆形和小窗放大后与旁边的图标更齐整，菜单栏占用的空间不变。",
                            "The circle and window now line up with nearby icons without taking up more menu bar space.")),
        ]),
        ReleaseNote(version: "0.7.0", month: 12, day: 21, items: [
            .init(title: L("快速设置", "Quick Setup"),
                  detail: L("检查系统权限，一键安装命令行和所选的 Skill，再确认 Agent 能连上 Offstage。",
                            "Check permissions, install the CLI and selected skills in one click, and verify the connection to Offstage.")),
            .init(title: L("查看 Agent 正在做什么", "See what your agent is doing"),
                  detail: L("点击任务提醒即可只读预览，继续在原窗口打字。也可以在设置里选择仅菜单栏提醒。",
                            "Click the task banner to watch while you keep typing in your app. Choose Menu bar only in Settings to hide banners.")),
            .init(title: L("从总览关闭窗口", "Close windows from Overview"),
                  detail: L("在「这台 Mac」中点窗口右上角的 ×。有未存储的修改时，由原应用询问如何处理。",
                            "Click × on a window in This Mac. Its app handles any unsaved changes.")),
        ]),
        ReleaseNote(version: "0.6.0", month: 12, day: 19, items: [
            .init(title: L("鼠标留在看得见的屏幕上", "Keep your pointer in view"),
                  detail: L("移动或拖动鼠标经过屏幕角落时，Offstage 会挡住通往虚拟屏的路径。",
                            "Offstage keeps your pointer on a visible screen when you move or drag across a corner next to a virtual display.")),
            .init(title: L("多个应用共用一块虚拟屏", "Reuse a display across apps"),
                  detail: L("连续测试多个应用时可以少接几次屏，还能等你停下打字再接入或移除虚拟屏。",
                            "Run several apps in sequence on one display and let your agent connect or disconnect it when you pause typing.")),
            .init(title: L("在后台打开应用", "Open apps in the background"),
                  detail: L("Agent 可以先检查应用是否支持后台启动，再把计算器、文本编辑或 Chrome 窗口打开到虚拟屏上。",
                            "Your agent can check for background launch support before opening Calculator, TextEdit or Chrome on a virtual display.")),
        ]),
        ReleaseNote(version: "0.5.2", month: 12, day: 18, items: [
            .init(title: L("虚拟桌面不再逐次确认", "No more prompts for desktop tasks"),
                  detail: L("同一 macOS 账户下的程序可直接请求查看、操作和录制指定窗口。请只运行你信任的程序。",
                            "Any app running under your macOS account can request to view, control and record a selected window. Run only apps you trust.")),
            .init(title: L("预览和录制不再误停", "More reliable previews and recordings"),
                  detail: L("Offstage 能识别 macOS 的屏幕共享指示器，遇到应用对话框时仍会暂停自动操作。",
                            "Offstage recognizes the macOS sharing indicator and still pauses automation for app dialogs.")),
            .init(title: L("由你交还控制权", "You decide when to hand back control"),
                  detail: L("手动暂停、接管或按 Esc 后，任务会等你在虚拟屏总览中点「交还 Agent」再继续。",
                            "After you pause a task, take over or press Esc, automation waits until you select Hand back in Display Overview.")),
        ]),
        ReleaseNote(version: "0.5.1", month: 12, day: 18, items: [
            .init(title: L("总览空闲时更省资源", "Lower CPU use in Display Overview"),
                  detail: L("窗口没变化时减少重复刷新。把总览最小化后，只读预览会暂停，录制和后台任务照常继续。",
                            "Display Overview refreshes less when windows stay still. Minimize it to pause read-only previews while recordings and background tasks continue.")),
            .init(title: L("从 VDRec 升级", "Upgrading from VDRec"),
                  detail: L("请在设置的「给 AI Agent 用」里安装新的命令行和技能，并把脚本里的命令改为 offstage。",
                            "Install the new command and skill in Settings → For AI Agents, then update your scripts to use offstage.")),
        ]),
        ReleaseNote(version: "0.5.0", month: 12, day: 18, items: [
            .init(title: L("你好，Offstage", "Meet Offstage"),
                  detail: L("把后台任务放到独立的虚拟桌面。原有录屏功能还在，命令行现在用 offstage。",
                            "Give background tasks a dedicated virtual desktop. Keep recording as before and use offstage for the command line.")),
            .init(title: L("随时接管，再交还", "Take over when needed"),
                  detail: L("在总览底部暂停任务、接管或交还。按 Esc 退出操作后，任务会等你确认再继续。",
                            "Pause, take over or hand back control in Display Overview. Press Esc to leave the task paused until you hand it back.")),
            .init(title: L("多轮测试共用一块屏", "Reuse one display"),
                  detail: L("同一程序的多轮测试可以连续使用一块虚拟屏，减少反复连接显示器时的闪动。",
                            "Run successive tests of one app on the same display to reduce desktop flashes between launches.")),
        ]),
        ReleaseNote(version: "0.4.1", month: 12, day: 14, items: [
            .init(title: L("一键铺满或分屏", "Fill or split a display"),
                  detail: L("在「操作」模式下，右下角的按钮能将单个窗口铺满虚拟屏，或将两个窗口左右等分。鼠标停在按钮上可以预览位置。",
                            "In Control, use the bottom-right button to fill the display with one window or split it between two. Hover to preview where each window will go.")),
            .init(title: L("一键还原布局", "Restore your layout"),
                  detail: L("点「还原」回到上一次排列前的位置和大小。单个窗口也可以双击标题栏来回切换。",
                            "Click Restore to bring back the previous window sizes and positions. You can also double-click a title bar to fill or restore a window.")),
        ]),
        ReleaseNote(version: "0.4.0", month: 12, day: 14, items: [
            .init(title: L("先建虚拟屏，随时再录", "Create a display and record when ready"),
                  detail: L("从菜单栏新建虚拟屏，先把窗口摆好。点「录制」才开始录，停止后桌面和窗口都保留。",
                            "Create a virtual display from the menu bar and arrange your windows. Click Record when ready. Stop keeps the display and its windows in place.")),
            .init(title: L("把窗口拖进虚拟屏", "Drag windows between displays"),
                  detail: L("在「虚拟屏总览」里拖动窗口、调整大小或平铺。也可以把本机窗口的标题栏拖到置顶监视窗里，随时移回本机。",
                            "Move, resize, or tile windows in Display Overview. You can also drag a window by its title bar onto a pinned monitor and send it back to your Mac later.")),
            .init(title: L("双击预览进入操作", "Double-click a preview to take control"),
                  detail: L("点进画面就能操作应用，按 Esc 回到预览。操作 Agent 正在录制的屏幕前会请你确认，Agent 会继续运行。",
                            "Click and type in the app, then press Esc to return to View. Offstage asks before you control an Agent recording. The agent keeps running.")),
        ]),
        ReleaseNote(version: "0.3.1", month: 12, day: 12, items: [
            .init(title: L("接外接显示器时不再挡鼠标", "No more lost pointer with external displays"),
                  detail: L("录制用的虚拟屏以前可能插到你两台显示器中间、把一台挤开，指针过去时会消失在看不见的屏上。现在它放在所有屏幕的右下角外面，你的显示器排列保持原样。",
                            "The virtual screen used for recording could land between two of your displays and push one aside, so the pointer vanished on its way across. It now sits outside the bottom-right corner of your screens, and your display arrangement stays as it was.")),
        ]),
        ReleaseNote(version: "0.3.0", month: 12, day: 7, items: [
            .init(title: L("任何应用的窗口都能录", "Record a window of any app"),
                  detail: L("不再只认 ego lite：菜单栏里列出所有应用的窗口，agent 也能用 offstage 按应用、标题或窗口编号来录。",
                            "No longer just ego lite: the menu bar panel lists the windows of every app, and agents can pick one with offstage by app, title or window id.")),
            .init(title: L("几个窗口一起录，几段同时录，边录边看", "Several windows at once, several recordings at once, and a live view"),
                  detail: L("点行首的圆环多选窗口，会并排摆在一块虚拟屏上一起录；可以同时录好几段；面板里直接看得到每段正在录的画面，点一下开成浮在上面的监视窗。",
                            "Click the rings to pick several windows and record them side by side on one virtual screen. Recordings can run at the same time. The panel shows each one live; click the picture for a floating monitor window.")),
            .init(title: L("文件更小、能录声音、英文界面", "Smaller files, sound, and English"),
                  detail: L("设置里可选 HEVC 或 1 倍像素，文件小很多；能把应用的声音录进去；系统语言不是中文时界面显示英文。",
                            "Settings has HEVC or 1× pixels for much smaller files, and can record the app's sound. The interface is in English unless your system language is Chinese.")),
        ]),
        ReleaseNote(version: "0.2.2", month: 12, day: 4, items: [
            .init(title: L("更新后告诉你改了什么", "See what changed after an update"),
                  detail: L("装好新版本后，菜单栏面板顶上会提示，点开就能看这一版改了什么；设置里的「更新记录」随时能看全部。",
                            "After an update, the menu bar panel shows a line at the top; click it to see what's new. Release Notes in Settings lists every version.")),
            .init(title: L("录藏着的空间时少动你的指针", "Less pointer movement when opening a hidden space"),
                  detail: L("你的指针停在 ego 窗口上时一点不动；不在的话只借半秒左右，马上放回原处。",
                            "If your pointer is over an ego window it doesn't move at all; otherwise it is borrowed for about half a second and put back.")),
        ]),
        ReleaseNote(version: "0.2.1", month: 12, day: 4, items: [
            .init(title: L("ego 的空间总览开着时也能录", "Works while ego's Spaces overview is open"),
                  detail: L("以前总览开着，agent 空间开不成窗口、录不了；现在直接用开着的总览，用完也不替你关。",
                            "An open overview used to stop agent spaces from opening in a window. Offstage now uses the open overview and leaves it open.")),
            .init(title: L("空间多也找得到", "Finds spaces further down the overview"),
                  detail: L("要录的空间排在总览下面时，会先滚过去再打开。",
                            "When the space is below the visible part of the overview, Offstage scrolls to it first.")),
        ]),
        ReleaseNote(version: "0.2.0", month: 12, day: 4, items: [
            .init(title: L("自动更新", "Automatic updates"),
                  detail: L("每小时检查一次，新版本先在后台下好，装之前问你；录制中不会打扰。",
                            "Offstage checks every hour, downloads a new version in the background and asks before installing. It never interrupts a recording.")),
            .init(title: L("更新后不用重新授权", "Permissions survive updates"),
                  detail: L("换成固定的签名，以后更新，「屏幕录制」「辅助功能」都还在。",
                            "Releases are now signed with one fixed certificate, so Screen Recording and Accessibility stay granted after an update.")),
        ]),
        ReleaseNote(version: "0.1.2", month: 12, day: 4, items: [
            .init(title: L("看得到 agent 装好没有", "See which agents are set up"),
                  detail: L("设置里逐行显示命令行和每个 agent 的说明装好没有。",
                            "Settings shows, line by line, whether the command and each agent's instructions are installed.")),
        ]),
        ReleaseNote(version: "0.1.1", month: 12, day: 4, items: [
            .init(title: L("按笔记本屏幕的大小录", "Record at the laptop screen's size"),
                  detail: L("窗口默认和这台 Mac 的笔记本屏幕一样大，合盖接外接屏时也一样。",
                            "By default the window is as large as this Mac's built-in screen, even with the lid closed and an external display.")),
        ]),
        ReleaseNote(version: "0.1.0", month: 12, day: 3, items: [
            .init(title: L("第一版", "First version"),
                  detail: L("在菜单栏里选 ego 窗口或 agent 空间就能录，ego 画的蒙层和 agent 鼠标都录得到；agent 也能用 offstage 命令自己录。",
                            "Pick an ego window or agent space in the menu bar and record it, including ego's overlay and agent cursor. Agents can record on their own with the offstage command.")),
        ]),
    ]

    /// 按版本号逐段比，"0.10.0" 在 "0.9.3" 之后
    static func compare(_ a: String, _ b: String) -> Int {
        func parts(_ v: String) -> [Int] {
            let n = v.split(separator: ".").prefix(3).map { Int($0.prefix { $0.isNumber }) ?? 0 }
            return n + Array(repeating: 0, count: 3 - n.count)
        }
        for (x, y) in zip(parts(a), parts(b)) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    static func note(_ version: String) -> ReleaseNote? { notes.first { compare($0.version, version) == 0 } }

    /// from 之后、到 to 为止的版本，新的在前；from 不知道时只给 to 这一版
    static func between(_ from: String?, _ to: String) -> [ReleaseNote] {
        notes.filter { n in
            guard compare(n.version, to) <= 0 else { return false }
            guard let from else { return compare(n.version, to) == 0 }
            return compare(n.version, from) > 0
        }
    }
}

@MainActor
final class ChangelogModel: ObservableObject {
    static let shared = ChangelogModel()
    /// 看过的最新版本
    static let seenKey = "changelog.seen"

    enum Shown: Equatable {
        /// 从 from 升上来之后改了什么；from 为 nil：从还没有更新说明的版本（0.2.0、0.2.1）升上来
        case update(from: String?)
        case all
    }
    struct Pending: Equatable { let from: String? }

    let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? Changelog.notes[0].version
    /// 更新了、还没看过
    @Published var pending: Pending?
    /// 更新说明窗口里放什么
    @Published var shown: Shown = .all

    func launch() {
        let d = UserDefaults.standard
        if let seen = d.string(forKey: Self.seenKey) {
            settle(from: seen)
        } else if d.object(forKey: "SULastCheckTime") != nil {
            // 还没记过版本、但 Sparkle 查过更新：是从 0.2.0、0.2.1 升上来的，只说这一版
            settle(from: nil)
        } else {
            record()  // 全新安装（或本机自己打的包）只记下版本
        }
    }

    private func settle(from seen: String?) {
        if let seen, Changelog.compare(current, seen) <= 0 { return }  // 重装同一版或降级
        guard !Changelog.between(seen, current).isEmpty else { record(); return }
        pending = Pending(from: seen)
    }

    func showUpdate() {
        if let pending { shown = .update(from: pending.from) }
    }

    func showAll() { shown = .all }

    /// 有人关掉了更新说明，或点了提示条上的 ×：这一版算看过
    func record() {
        pending = nil
        let d = UserDefaults.standard
        if let seen = d.string(forKey: Self.seenKey), Changelog.compare(current, seen) <= 0 { return }
        d.set(current, forKey: Self.seenKey)
    }
}

/// 更新说明窗口
struct ChangelogView: View {
    @ObservedObject private var model = ChangelogModel.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            if isUpdate {
                content.padding(18)
            } else {
                ScrollView { content.padding(18) }.frame(height: 300)
            }
            Divider()
            HStack {
                if isUpdate { Button(L("全部更新记录", "All Release Notes")) { model.showAll() }.buttonStyle(.link) }
                Spacer()
                Button(isUpdate ? L("知道了", "OK") : L("关闭", "Close")) { dismissWindow(id: "changelog") }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .focusEffectDisabled()
        .onDisappear { model.record() }
    }

    private var isUpdate: Bool { if case .update = model.shown { true } else { false } }
    private var title: String { isUpdate ? L("已更新到 \(model.current)", "Updated to \(model.current)") : L("更新记录", "Release Notes") }

    private var subtitle: String? {
        switch model.shown {
        case .update(let from):
            let line = [from.map { L("从 \($0) 升级", "From \($0)") }, Changelog.note(model.current)?.date].compactMap { $0 }.joined(separator: " · ")
            return line.isEmpty ? nil : line
        case .all:
            return L("当前 \(model.current)", "Current: \(model.current)")
        }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.shown {
            case .update(let from):
                let range = Changelog.between(from, model.current)
                let main = range.first { Changelog.compare($0.version, model.current) == 0 }
                let skipped = range.filter { Changelog.compare($0.version, model.current) != 0 }
                if let main { items(main) }
                if !skipped.isEmpty {
                    DisclosureGroup(L("之前跳过的 \(skipped.count) 个版本", skipped.count == 1 ? "1 earlier version" : "\(skipped.count) earlier versions"), isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(skipped) { n in section(n) }
                        }
                        .padding(.top, 8)
                    }
                    .font(.callout)
                }
            case .all:
                ForEach(Changelog.notes) { n in section(n) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ n: ReleaseNote) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(n.version) · \(n.date)").font(.callout.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit()
            items(n)
        }
    }

    private func items(_ n: ReleaseNote) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(n.items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body.weight(.semibold))
                    Text(item.detail).font(.callout).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 菜单栏面板顶上的一行：更新后、看过之前一直在。点「查看变更」看这一版改了什么，× 算看过。
struct ChangelogHint: View {
    @ObservedObject private var model = ChangelogModel.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.pending != nil {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.circle").font(.system(size: 12)).foregroundStyle(Theme.teal)
                Text(L("已更新到 \(model.current)", "Updated to \(model.current)")).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.tealDeep).lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    model.showUpdate()
                    NSApp.activate()
                    openWindow(id: "changelog")
                } label: {
                    Text(L("查看变更", "What’s New")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.tealInk)
                        .frame(height: 28).contentShape(Rectangle())
                }
                Button { model.record() } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text3)
                        .frame(width: 18, height: 28).contentShape(Rectangle())
                }
                .help(L("不看了", "Dismiss"))
            }
            .buttonStyle(.plain)
            .padding(.leading, 9)
            .padding(.trailing, 4)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.tealTint))
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
        }
    }
}
