import AppKit
import Sparkle
import OffstageKit

/// 自动更新（Sparkle）。只有发版构建打开：scripts/build-app.sh 只在设了 OFFSTAGE_UPDATE_FEED 时写 SUFeedURL。
/// 每小时查一次，有新版先在后台下载好，再挑不打扰的时候用 Sparkle 自己的窗口问装不装：打开设置窗口时，
/// 或者 5 分钟没有键盘鼠标操作时。有任务或录制时不问；这时点了「安装并重启」，更新不影响的任务接着做，
/// 有录制、或者有更新会结束的任务，由用户选现在更新还是等结束。
/// 选「退出应用时安装」，这一版 24 小时内不再问，退出 Offstage 时照样会装上。
@MainActor
final class AppUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()
    static let enabled = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
    /// "<版本>|<unix 秒>"：这个时间之前不再问这一版
    static let remindKey = "update.remindAfter"
    static let awayAfter: TimeInterval = 300
    static let remindLater: TimeInterval = 86400

    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let (version, build) = (info["CFBundleShortVersionString"] as? String ?? "?", info["CFBundleVersion"] as? String ?? "?")
        return L("\(version)（\(build)）", "\(version) (\(build))")
    }

    private var controller: SPUStandardUpdaterController?
    private var pendingRelaunch: (() -> Void)?
    /// 下载好、等着问的版本，以及 Sparkle 的窗口是不是正在问
    private var ready: SUAppcastItem?
    private var asking = false
    /// 马上退出，装好新版再打开
    private(set) var relaunching = false
    /// 已经下载好、等着装的新版本
    var readyVersion: String? { ready?.displayVersionString }

    func start() {
        guard Self.enabled, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    func checkForUpdates() {
        // 之前选了等结束后更新：Sparkle 还停在那一步，再叫它没有反应，由这里接着问
        if pendingRelaunch != nil {
            Task { if await confirmed() { relaunch() } }
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    /// 有人来了：打开了设置窗口
    func personHere() {
        offer(here: true)
    }

    /// 屏、窗口和大多数任务会留给更新后的 Offstage（见 Handover），录制和少数任务不行
    private var interrupted: Set<String> {
        let model = AppModel.shared
        return Set(model.recorder.recordings.map(\.id) + model.recorder.finishing.map(\.path) + model.desktops.cutByUpdate.map(\.uuidString))
    }
    /// 正在接撤屏时等几秒就好，不用问
    private var canRelaunch: Bool { interrupted.isEmpty && !AppModel.shared.busy }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }
    /// 没装成，Offstage 接着运行。之后退出就是普通的退出
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) { relaunching = false }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        // 用户刚点了「安装并重启」。有东西在跑就问：现在就更新，还是等跑完
        guard !canRelaunch else { return false }
        pendingRelaunch = installHandler
        Task { if await confirmed() { relaunch() } else { await relaunchWhenIdle() } }
        return true
    }

    /// 有会被打断的才问。问的时候又多出来的，再问一次
    private func confirmed() async -> Bool {
        var seen: Set<String> = []
        while !interrupted.isSubset(of: seen) {
            seen.formUnion(interrupted)
            guard await aside({ Ending.ask(.update, .shared) }) else { return false }
        }
        return !seen.isEmpty || canRelaunch
    }

    /// 下载并校验好了，会在退出时装上；Sparkle 自己要等一周才提。返回 false 结束这次会话，
    /// 之后 checkForUpdates() 才能弹出 Sparkle 的「可以安装了」窗口（会话挂着时它会拒绝）。
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let waiting = ready != nil
        ready = item
        if !waiting { Task { await offerWhenCalm() } }
        return false
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        asking = false
        switch choice {
        case .dismiss: Self.remind(updateItem.versionString, after: Date().addingTimeInterval(Self.remindLater))
        case .skip: Self.remind(updateItem.versionString, after: .distantFuture)
        default: break
        }
    }

    private func relaunchWhenIdle() async {
        while !canRelaunch {
            try? await Task.sleep(for: .seconds(2))
        }
        relaunch()
    }

    private func relaunch() {
        let go = pendingRelaunch
        pendingRelaunch = nil
        go?()
    }

    private func offerWhenCalm() async {
        while ready != nil {
            offer(here: false)
            try? await Task.sleep(for: .seconds(30))
        }
    }

    private func offer(here: Bool) {
        guard let item = ready, !asking, canRelaunch, AppModel.shared.desktops.taskNames.isEmpty, Date() >= Self.remindAfter(item.versionString),
              let updater = controller?.updater, !updater.sessionInProgress else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard here || idle >= Self.awayAfter else { return }
        asking = true
        // 不先激活的话，Sparkle 的窗口会压在别的 App 后面
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    static func remindAfter(_ version: String) -> Date {
        guard let mark = UserDefaults.standard.string(forKey: remindKey) else { return .distantPast }
        let parts = mark.split(separator: "|").map(String.init)
        guard parts.count == 2, parts[0] == version, let at = Double(parts[1]) else { return .distantPast }
        return Date(timeIntervalSince1970: at)
    }

    static func remind(_ version: String, after date: Date) {
        UserDefaults.standard.set("\(version)|\(date.timeIntervalSince1970)", forKey: remindKey)
    }
}
