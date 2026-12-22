import AppKit
import SwiftUI
import OffstageKit

struct QuickSetup: View {
    @ObservedObject var controller: SetupController
    @EnvironmentObject private var m: AppModel

    var body: some View {
        VStack(spacing: 0) {
            scene.frame(height: 250)
            VStack(spacing: 0) {
                if m.locationRequired { location } else { setup }
                if let message = controller.message {
                    Text(message).font(.system(size: 12)).foregroundStyle(Theme.amber).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.center).padding(.horizontal, 34).padding(.top, 26).padding(.bottom, 34)
        }
        .font(.system(size: 13)).foregroundStyle(Theme.text)
        .frame(width: 520).fixedSize(horizontal: false, vertical: true)
        .background(Theme.bg).ignoresSafeArea()
        .onExitCommand { controller.close() }
    }

    /// 图标那轮月亮，和它前面的一扇窗
    private var scene: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x2A3F5E)), Color(nsColor: NSColor(hex: 0x121D31))], startPoint: .top, endPoint: .bottom)
            Circle().fill(RadialGradient(colors: [.white, Color(nsColor: NSColor(hex: 0xEFF5FB)), Color(nsColor: NSColor(hex: 0xDBE7F4))], center: .center, startRadius: 0, endRadius: 118))
                .frame(width: 236, height: 236)
                .shadow(color: Color(nsColor: NSColor(hex: 0xDBE7F4)).opacity(0.5), radius: 14).shadow(color: Color(nsColor: NSColor(hex: 0x78A0DC)).opacity(0.4), radius: 56)
                .offset(x: 104, y: 62)
            DemoWindow(photo: 0).frame(width: 210, height: 144).clipShape(RoundedRectangle(cornerRadius: 6))
                .shadow(color: .black.opacity(0.5), radius: 22, y: 16).offset(x: 236, y: 50)
        }.clipped().accessibilityHidden(true)
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 21, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(Theme.text2)
        }.fixedSize(horizontal: false, vertical: true).padding(.bottom, 20)
    }

    @ViewBuilder private var location: some View {
        let copy = URL(fileURLWithPath: "/Applications/Offstage.app")
        let ready = Bundle(url: copy)?.bundleIdentifier == Bundle.main.bundleIdentifier
        heading(L("先把 Offstage 拖进「应用程序」", "Move Offstage to Applications first"),
                L("从安装镜像里打开时，给的权限不会保留。", "Permissions don’t stick while it runs from the disk image."))
        primary(ready ? L("从「应用程序」打开", "Open from Applications") : L("在访达中显示", "Show in Finder"), "openInstalled") {
            if ready { controller.reopen(copy) } else { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
        }
    }

    @ViewBuilder private var setup: some View {
        let ok = m.axOK && m.screenOK && !controller.restartNeeded
        heading(L("让 Agent 在幕后工作", "Let agents work offstage"), L("它们用自己的屏，你的屏幕和键盘还是你的。", "They get their own screen. Yours, and your keyboard, stay yours."))
        SettingGroup {
            Permissions(last: false)
            SettingRow(L("连接 Agent", "Connect agents"), agents, last: true) {
                if connected { Good() } else {
                    Key(symbol: nil, kind: .text, label: L("连接 Agent", "Connect agents"), text: m.cliInstalled ? L("重新检查", "Check again") : L("安装", "Install"), id: "setup.install") {
                        if m.cliInstalled, m.skillStates.values.allSatisfy({ $0 != .missing }) { controller.check() } else { controller.install() }
                    }
                }
            }
        }.multilineTextAlignment(.leading)
        primary(ok ? L("看一次演示", "Watch a demo") : L("先打开两项权限", "Turn on both permissions first"), "demo") { controller.demo() }
            .disabled(!ok || controller.busy || !m.tasks.isEmpty)
    }

    private var connected: Bool { m.cliInstalled && m.cliConnected != false }

    private var agents: String {
        if m.cliInstalled, m.cliConnected == false { return L("命令行没有回应。退出所有 Offstage，再打开一次", "No reply. Quit every copy of Offstage, then open it again") }
        if controller.installed { return L("新开一个 Agent 会话即可使用", "Start a new agent session to use it") }
        return Installer.targets.map(\.name).joined(separator: " · ")
    }

    private func primary(_ title: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if controller.busy { ProgressView().controlSize(.small) }
                Text(title)
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(KeyStyle(kind: .main, size: 42)).keyboardShortcut(.defaultAction).padding(.top, 20).accessibilityIdentifier("setup." + id)
    }
}
