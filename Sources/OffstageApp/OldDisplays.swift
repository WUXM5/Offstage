import OffstageKit
import Security
import SwiftUI

/// macOS 还记着的旧虚拟屏。记得越多，接屏越慢（见 DisplayRegistry）。清掉要管理员密码，也可以输一次、以后自动清（见 CleanPermission）。
@MainActor
final class OldDisplays: ObservableObject {
    static let shared = OldDisplays()
    enum Step: Equatable { case idle, clearing, cleared(Int) }

    @Published private(set) var count = 0
    @Published private(set) var step = Step.idle
    /// 上次点「以后再说」时有多少块
    @AppStorage("displays.old.declined") private var declined = 0

    /// 记着 30 块时，同时接 8 块屏还不会慢到出问题（2026-12-25 按用户报告的数推算）。说过以后再说，就等再多 20 块
    var many: Bool { count >= 30 && count >= declined + 20 }

    func refresh() async {
        guard let n = await Self.gone() else { return }
        if count != n { count = n }
        if declined > n { declined = n }
    }

    func later() {
        if case .cleared = step { step = .idle } else { declined = count; objectWillChange.send() }
    }

    func clear() {
        guard step != .clearing else { return }
        step = .clearing
        Task {
            let before = count, prompt = L("清掉 macOS 记着的旧虚拟屏。", "Clear the old virtual displays macOS remembers.")
            var status = errAuthorizationSuccess
            if await !AppModel.shared.recorder.clearOldDisplays() {
                guard let always = await aside({ Self.ask() }) else { step = .idle; return }
                status = await Task.detached { Self.clean(prompt: prompt, always: always) }.value
            }
            await refresh()
            if status == errAuthorizationCanceled { step = .idle; return }
            guard status == errAuthorizationSuccess, count < before else {
                step = .idle
                AppModel.shared.notice = L("没清掉。在终端运行 offstage screen clean，按它说的做。", "Could not clear them. Run offstage screen clean in Terminal and follow what it says.")
                return
            }
            step = .cleared(before - count)
            try? await Task.sleep(for: .seconds(4))
            if case .cleared = step { step = .idle }
        }
    }

    /// true：以后自动清。nil：取消
    private static func ask() -> Bool? {
        let alert = NSAlert()
        alert.messageText = L("以后自动清理旧屏的记录？", "Clear old displays automatically from now on?")
        alert.informativeText = L("输一次密码后，Offstage 接屏前会自己清，不再问密码。它只能清旧屏的记录，做不了别的。想收回，在终端运行 sudo offstage screen clean --never。",
                                  "Enter your password once. After that, Offstage clears them before it connects a display and does not ask again. It can do nothing else with this permission. To take it back, run sudo offstage screen clean --never in Terminal.")
        alert.addButton(withTitle: L("以后自动清理", "Clear Automatically"))
        alert.addButton(withTitle: L("只清这一次", "Clear Once"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    private nonisolated static func gone() async -> Int? {
        await Task.detached { try? DisplayRegistry.gone().displays.count }.value
    }

    /// 弹 macOS 的密码框，再以管理员身份运行自带的命令，等它做完。
    /// macOS 27 会在框里提醒 Offstage 没有公证，也不显示 prompt，交给 osascript 去要也一样。直接调 ColorSyncUnregisterDevice
    /// 只要一项窄权限，没有那段提醒，可是每块屏都要输一次密码（2026-12-26 虚拟机实测）
    private nonisolated static func clean(prompt: String, always: Bool) -> OSStatus {
        // Swift 不让直接调这个旧接口，按名字找；系统哪天拿掉了，App 也不会因此打不开
        typealias Execute = @convention(c) (AuthorizationRef, UnsafePointer<CChar>, AuthorizationFlags, UnsafePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else { return errAuthorizationToolExecuteFailure }
        let execute = unsafeBitCast(symbol, to: Execute.self)
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return errAuthorizationInternal }
        defer { AuthorizationFree(ref, [.destroyRights]) }
        let asked = kAuthorizationRightExecute.withCString { right in kAuthorizationEnvironmentPrompt.withCString { key in prompt.withCString { text in
            var item = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0)
            var line = AuthorizationItem(name: key, valueLength: strlen(text), value: UnsafeMutableRawPointer(mutating: text), flags: 0)
            return withUnsafeMutablePointer(to: &item) { item in withUnsafeMutablePointer(to: &line) { line in
                var rights = AuthorizationRights(count: 1, items: item), shown = AuthorizationEnvironment(count: 1, items: line)
                return AuthorizationCopyRights(ref, &rights, &shown, [.interactionAllowed, .extendRights, .preAuthorize], nil)
            } }
        } } }
        guard asked == errAuthorizationSuccess else { return asked }
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("screen"), strdup("clean")] + (always ? [strdup("--always")] : []) + [nil], output: UnsafeMutablePointer<FILE>?
        defer { arguments.forEach { free($0) } }
        let ran = execute(ref, Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/offstage").path, [], &arguments, &output)
        if let output { while fgetc(output) != EOF {}; fclose(output) }
        return ran
    }
}

/// 接屏慢下来的两种提醒：系统给屏配颜色已经跟不上（琥珀色，见 DisplayLoad），或旧屏的记录攒多了（灰色）。能清就给「清理」。
struct DisplayNotice: View {
    @EnvironmentObject private var m: AppModel
    @ObservedObject private var old = OldDisplays.shared
    /// 侧栏窄，「清理」另起一行
    var narrow = false

    private var cleared: Int? { if case .cleared(let n) = old.step { n } else { nil } }

    var body: some View {
        if m.strained || old.many || old.step != .idle {
            let tint = m.strained ? Theme.amber : Theme.text
            let layout = narrow ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 7)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if m.strained || cleared != nil {
                        Image(systemName: cleared == nil ? "exclamationmark.triangle.fill" : "checkmark").font(.system(size: 12)).foregroundStyle(m.strained ? tint : Theme.text2)
                    }
                    Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).help(hint)
                    if narrow { dismiss }
                }
                if cleared == nil, old.count > 0 {
                    let busy = old.step == .clearing
                    Button { old.clear() } label: {
                        Text(busy ? L("清理中…", "Clearing…") : L("清理", "Clear")).fontWeight(.medium).padding(.horizontal, 10).frame(height: 24)
                            .background(m.strained ? Theme.amber.opacity(0.15) : Theme.card, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(busy).opacity(busy ? 0.6 : 1).help(hint).accessibilityIdentifier("displays.clear")
                }
                if !narrow { dismiss }
            }
            .font(.system(size: 12)).foregroundStyle(tint)
            .padding(.leading, narrow ? 10 : 16).padding(.trailing, narrow ? 8 : 10).padding(.vertical, 9)
            .background(m.strained ? Theme.amberTint : Theme.fill2)
            .accessibilityElement(children: .contain).accessibilityIdentifier(m.strained ? "displays.strained" : "displays.old")
        }
    }

    @ViewBuilder private var dismiss: some View {
        if !m.strained, old.step != .clearing {
            Key(symbol: "xmark", kind: .small, label: cleared == nil ? L("以后再说", "Not now") : L("收起", "Dismiss"), id: "displays.later") { old.later() }
        }
    }

    private var text: String {
        if let n = cleared { return L("清掉了 \(n) 块旧屏的记录", "\(n) old displays cleared") }
        return m.strained ? L("系统处理不过来，先别再接虚拟屏。", "macOS cannot keep up. Add no more displays for now.")
            : L("旧虚拟屏的记录太多，接屏会变慢", "Too many old displays on record. Connecting gets slow.")
    }

    private var hint: String {
        if cleared != nil { return "" }
        return old.count == 0 ? L("再接可能让整个桌面重启", "More could restart the whole desktop")
            : L("macOS 还记着 \(old.count) 块撤掉的虚拟屏。清掉不影响在用的屏。", "macOS still remembers \(old.count) displays that are gone. Clearing them does not touch the ones in use.")
    }
}

/// 窗口服务攒的端口快满了（见 ServerPorts）。只有重启能清零，重启由用户自己来
struct PortNotice: View {
    @EnvironmentObject private var m: AppModel

    var body: some View {
        if m.portsHigh {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12))
                Text(m.portsFull ? L("请重启 Mac。为免你突然被注销，先不接新任务。", "Restart your Mac. No new tasks until then, or macOS could log you out.")
                    : L("找时间重启 Mac，不然可能突然被注销。", "Restart your Mac when you can, or macOS could log you out."))
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if !m.portsFull { Key(symbol: "xmark", kind: .small, label: L("以后再说", "Not now"), id: "ports.later") { m.laterForPorts() } }
            }
            .font(.system(size: 12)).foregroundStyle(Theme.amber)
            .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9).background(Theme.amberTint)
            .help(L("macOS 的窗口服务攒了 \(m.ports) 个收不回的端口，约 30 万个时会突然注销，没保存的内容会丢。注销清不掉，只有重启可以。",
                    "WindowServer has kept \(m.ports) ports. At about 300,000 macOS logs you out without warning, and unsaved work is lost. Logging out does not clear them. Only a restart does."))
            .accessibilityElement(children: .contain).accessibilityIdentifier(m.portsFull ? "ports.full" : "ports.many")
        }
    }
}
