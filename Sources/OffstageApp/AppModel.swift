import AppKit
import AVFoundation
import SwiftUI
import OffstageKit

/// 面板里一个可以录的对象：ego 的 agent 空间，或某个应用的窗口。
struct TargetItem: Identifiable, Hashable {
    enum Kind: Hashable {
        case space(String)
        case window(WindowInfo)
    }

    let kind: Kind
    /// agent 空间现在没有窗口：开始录的时候自动开成窗口
    var ghost = false

    var id: String {
        switch kind {
        case .space(let name): "space:\(name)"
        case .window(let w): "window:\(w.id)"
        }
    }

    var title: String {
        switch kind {
        case .space(let name): name
        case .window(let w): w.title.isEmpty ? w.app : w.title
        }
    }

    var target: RecordTarget {
        switch kind {
        case .space(let name): .space(name)
        case .window(let w): .window(WindowQuery(id: w.id))
        }
    }

    var window: WindowInfo? { if case .window(let w) = kind { w } else { nil } }
    var app: String { window?.app ?? L("ego lite 空间", "ego lite space") }
    @MainActor var pid: pid_t { window?.pid ?? Ego.app()?.processIdentifier ?? 0 }
}

struct RecentItem: Identifiable, Hashable {
    let id: URL
    let date: Date
    var seconds: Double = 0
    var bytes: Int64 = 0
    var url: URL { id }

    /// 文件名去掉扩展名和 Offstage 自己加在末尾的时间（-20261206-140412）
    var name: String {
        let base = id.deletingPathExtension().lastPathComponent
        return base.replacingOccurrences(of: #"-\d{8}-\d{6}$"#, with: "", options: .regularExpression)
    }
}

/// 刚录完的一段：面板里的成片卡。
struct FinishedItem: Equatable {
    let url: URL
    let seconds: Double
    let bytes: Int64
    /// 视频的像素
    let width: Int
    let height: Int
    let date: Date
    /// 录的是临时虚拟屏：窗口已经放回原处
    let restored: Bool
    /// 画面里有几个窗口
    let windows: Int
}

/// 菜单栏上的计时每秒走一下；单独放，免得整块面板跟着每秒重算。
@MainActor
final class StatusClock: ObservableObject {
    static let shared = StatusClock()
    @Published var now = Date()
    private var timer: Timer?

    func run(_ on: Bool) {
        if on, timer == nil {
            now = Date()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { StatusClock.shared.now = Date() }
            }
        } else if !on {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// 时长写成 0:42、1:02:03
func clockText(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    static let sizes = ["laptop", "1280x720", "1920x1080", "2560x1440"]
    /// 新建一块屏时的几档
    static var screenSizes: [String] {
        DisplayPreset.all.map { let size = "\(Int($0.width))x\(Int($0.height))"; return size == laptopSize ? "laptop" : size }
    }
    static func sizeLabel(_ size: String) -> String {
        (size == "laptop" ? laptopSize ?? "1920x1080" : size).replacingOccurrences(of: "x", with: " × ")
    }
    /// 笔记本屏幕的大小（"1512x982" 这样）；没有内建屏的 Mac 为 nil，"laptop" 按 1920x1080 录
    static var laptopSize: String? { VirtualScreen.laptopSize().map { "\(Int($0.width))x\(Int($0.height))" } }

    @Published var recordings: [RecordingInfo] = []
    @Published var screens: [ScreenInfo] = []
    @Published private(set) var tasks: [DesktopOverview] = []
    func managed(_ id: String) -> DesktopOverview? { tasks.first { $0.id == id } }
    var unavailableWindows: Set<Int> { recorder.busyWindows.union(tasks.flatMap { $0.layout.windows.map(\.id) }) }
    /// agent 用命令行发起的那几段
    @Published var byAgent: Set<String> = []
    /// 已经点了停止、还没停完的
    @Published var stopping: Set<String> = []
    @Published var targets: [TargetItem] = []
    /// 选中的对象，按选的先后：并排录时就按这个顺序从左到右摆
    @Published var selected: [String] = []
    /// 窗口的小图，按窗口编号
    @Published var thumbs: [Int: NSImage] = [:]
    @Published var recents: [RecentItem] = []
    /// 视频的封面，按文件
    @Published var posters: [URL: NSImage] = [:]
    @Published var finished: FinishedItem?
    /// 面板现在开着：小画面只在这时候采集
    @Published var panelVisible = false
    @Published var notice: String?
    /// 主窗口底下一闪而过的一句
    @Published var toast: String?
    /// 说的是一个文件时，旁边带一个「在访达中显示」
    private(set) var toastFile: URL?
    private var toastTurn = 0
    func say(_ text: String, file: URL? = nil) {
        toastTurn += 1
        let turn = toastTurn
        toastFile = file
        toast = text
        Task {
            try? await Task.sleep(for: .seconds(file == nil ? 3 : 6))
            if turn == toastTurn { toast = nil }
        }
    }
    /// 窗口服务攒的端口（见 ServerPorts）
    @Published var ports = 0
    /// 上次点「以后再说」时有多少
    @AppStorage("ports.declined") private var portsDeclined = 0
    var portsFull: Bool { ports >= ServerPorts.full }
    /// 说过以后再说，就等再多 2.5 万个
    var portsHigh: Bool { portsFull || ports >= ServerPorts.many && ports >= portsDeclined + 25_000 }
    func laterForPorts() { portsDeclined = ports; objectWillChange.send() }
    /// 屏太多，系统忙不过来
    @Published var strained = false
    @Published var busy = false
    @Published var axOK = false
    @Published var screenOK = false
    let locationRequired = Installer.temporaryCopy
    @Published var cliConnected: Bool?
    @Published var bannerEnabled = UserDefaults.standard.object(forKey: "agent.showBanner") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(bannerEnabled, forKey: "agent.showBanner")
            if !bannerEnabled { activity.dismiss() }
        }
    }
    /// 任务结束后屏留多久：0 不留，10 分钟，always 一直
    @Published var keepDisplays = UserDefaults.standard.string(forKey: "agent.keepDisplays") ?? "10" {
        didSet {
            UserDefaults.standard.set(keepDisplays, forKey: "agent.keepDisplays")
            applyKeepDisplays()
            if keepDisplays == "0", spare != nil { removeSpares() }
        }
    }
    private func applyKeepDisplays() { recorder.spareLife = keepDisplays == "always" ? nil : .seconds((Int(keepDisplays) ?? 10) * 60) }
    @Published private(set) var spare: SpareDisplays?
    func removeSpares() {
        Task {
            do { try await recorder.removeSpares() } catch { notice = error.localizedDescription }
        }
    }
    lazy var activity = AgentActivity(model: self)
    lazy var setup = SetupController(model: self)
    @Published var lastTask: String?
    @Published var showDemo = false { didSet { if oldValue != showDemo { desktop.sync() } } }
    enum Destination: Equatable { case desktop, settings }
    func present(_ target: Destination) { AppScenes.shared.destination = target }

    enum SettingsPage { case record, agent, general, changelog }
    @Published var settingsPage = SettingsPage.record
    func openSettings(_ page: SettingsPage = .record) {
        settingsPage = page
        present(.settings)
    }

    /// 主窗口打开一块屏；nil 是这台 Mac
    func openStage(_ id: String?, control: Bool = false) {
        desktop.open(id: id, control: control)
        present(.desktop)
    }

    @Published var cliInstalled = false
    @Published var skillStates: [String: Installer.State] = [:]

    @Published var outputDir: String { didSet { UserDefaults.standard.set(outputDir, forKey: "outputDir"); loadRecents() } }
    @Published var size: String { didSet { UserDefaults.standard.set(size, forKey: "size") } }
    @Published var fps: Int { didSet { UserDefaults.standard.set(fps, forKey: "fps") } }
    @Published var cursor: Bool { didSet { UserDefaults.standard.set(cursor, forKey: "cursor") } }
    @Published var hevc: Bool { didSet { UserDefaults.standard.set(hevc, forKey: "hevc") } }
    @Published var scale: Int { didSet { UserDefaults.standard.set(scale, forKey: "scale") } }
    @Published var audio: Bool { didSet { UserDefaults.standard.set(audio, forKey: "audio") } }

    let recorder = Recorder()
    lazy var desktops = DesktopService(recorder: recorder)
    lazy var handover = Handover(recorder: recorder, service: desktops) { [weak self] in self?.screenNames ?? [:] }
    lazy var desktop = DesktopState(model: self)
    @Published var screenNames: [String: String] = [:]

    var desktopIDs: [String] {
        (showDemo ? [AgentActivity.sample] : []) + tasks.map(\.id) + screens.map(\.id) + recordings.filter { $0.screen == nil }.map(\.id)
    }

    func recordingOn(_ id: String) -> RecordingInfo? {
        recordings.first { $0.screen == id || $0.id == id }
    }

    func screenName(_ id: String) -> String {
        if let task = managed(id) { return task.name }
        if id == AgentActivity.sample { return L("图片切换测试", "Gallery test") }
        if let name = screenNames[id] { return name }
        if let r = recordingOn(id), r.screen == nil { return r.target }
        return L("虚拟屏 ", "Display ") + String(id.dropFirst())
    }

    private var server: ControlServer?
    private var refreshing = false
    private var refreshAgain = false
    /// 上次看到的、在虚拟屏上的窗口
    private var held: Set<Int> = []
    /// 正在写的视频文件（在录的、刚停还在收尾的）：不进「最近录制」
    private var writing: Set<URL> = []
    private var meta: [URL: (seconds: Double, bytes: Int64)] = [:]
    /// 上次读到的 agent 空间名字；ego-browser 偶尔读失败时沿用，免得图标乱跳
    private var agentSpaces: [String] = []

    init() {
        let d = UserDefaults.standard
        outputDir = d.string(forKey: "outputDir") ?? (NSHomeDirectory() + "/Movies/Offstage")
        size = d.string(forKey: "size") ?? "laptop"
        fps = d.object(forKey: "fps") as? Int ?? 60
        cursor = d.bool(forKey: "cursor")
        hevc = d.bool(forKey: "hevc")
        scale = d.object(forKey: "scale") as? Int ?? 2
        audio = d.bool(forKey: "audio")
    }

    func launch() {
        refreshPermissions()
        Installer.syncInstalledSkills()
        refreshAgentStatus()
        loadRecents()
        FocusGuard.recover()
        applyKeepDisplays()
        Task {
            // 上一次运行的 Offstage 崩溃了，或者在更新：屏和任务都还在，先接过来再收新的请求
            let names = await handover.takeOver()
            startControl()
            sync()
            desktops.onChange?()
            screenNames.merge(names) { $1 }
            handover.start()
        }
    }

    /// 已经收下的请求都答完。之后命令行看不到这个 App，会等更新后的来接
    func drainControl() async {
        await server?.drain(within: 30)
    }

    func stopControl() {
        server?.stop()
        server = nil
    }

    func startControl() {
        recorder.readPorts()
        desktops.onChange = { [weak self] in
            guard let self else { return }
            // 用户按了暂停、接手，崩溃以后也得算数
            self.handover.save()
            let next = self.desktops.overview
            guard next != self.tasks else { return }
            let layoutChanged = self.tasks.map(\.layout) != next.map(\.layout) || self.tasks.map(\.id) != next.map(\.id)
            let previous = self.tasks
            self.tasks = next
            self.activity.update(previous: previous, tasks: next)
            if layoutChanged { self.desktop.sync() }
            else { self.desktop.syncControl() }
            self.sync()
        }
        recorder.onChange = { [weak self] in
            self?.sync()
            self?.handover.save()
        }
        recorder.onFinish = { [weak self] info, res in
            self?.finished = FinishedItem(url: res.output, seconds: res.seconds, bytes: res.bytes, width: res.width, height: res.height,
                                          date: Date(), restored: info.screen == nil, windows: info.pids.count)
            self?.say(L("已存到 ", "Saved to ") + (res.output.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                      + (info.screen == nil ? L("，窗口已放回", ". The window is back.") : ""))
        }
        recorder.onAutoStop = { [weak self] info, result in
            self?.byAgent.remove(info.id)
            if case .failure(let e) = result { self?.notice = e.localizedDescription }
        }
        desktops.clearSavedFiles()
        let server = ControlServer { req in
            let answer = await AppModel.shared.handle(req)
            // 先记下再回答：对方拿到的凭据、屏号，崩溃以后还得认
            await AppModel.shared.handover.settle()
            return answer
        }
        do {
            try server.start()
            self.server = server
        } catch {
            notice = error.localizedDescription
        }
    }

    // MARK: 状态

    private func sync() {
        var changed = false
        if recordings != recorder.recordings {
            // 又开了一段：上一段的成片卡让位
            if recorder.recordings.contains(where: { r in !recordings.contains { $0.id == r.id } }) { finished = nil }
            recordings = recorder.recordings
            StatusClock.shared.run(!recordings.isEmpty)
            changed = true
        }
        if screens != recorder.screens {
            screens = recorder.screens
            screenNames = screenNames.filter { key, _ in screens.contains { $0.id == key } || recorder.hasStandingDisplay(key) }
            changed = true
        }
        // 停录后窗口要过一会儿才放回来：按「哪些窗口在虚拟屏上」也看一遍
        if held != unavailableWindows {
            held = unavailableWindows
            changed = true
        }
        // agent 用命令行开录、停录、摆窗口时面板可能正开着：能选的对象跟着变
        if changed {
            desktop.sync()
            activity.prune(desktopIDs)
            Stills.prune(Set(desktopIDs))
        }
        if changed, panelVisible { Task { await refreshTargets() } }
        let files = Set(recorder.recordings.map(\.output)).union(recorder.finishing)
        if writing != files {
            writing = files
            loadRecents()
        }
        if spare != recorder.spare { spare = recorder.spare }
        if strained != recorder.strained { strained = recorder.strained }
        if ports != recorder.ports {
            ports = recorder.ports
            // 重启过了
            if ports < ServerPorts.many { portsDeclined = 0 }
        }
        let b = recorder.pending > 0
        if busy != b { busy = b }
    }

    func refreshPermissions() {
        let trusted = AXIsProcessTrusted()
        let authorized = CGPreflightScreenCaptureAccess()
        if axOK != trusted { axOK = trusted }
        if screenOK != authorized { screenOK = authorized }
    }

    func refreshAgentStatus() {
        if !Installer.cliInstalled { cliConnected = nil }
        cliInstalled = Installer.cliInstalled
        skillStates = Dictionary(uniqueKeysWithValues: Installer.targets.map { ($0.id, Installer.state($0)) })
    }

    func refreshTargets() async {
        // 同时跑两个 ego-browser 会有一个失败，所以一次只刷一个；刷的过程中又有变化，刷完再来一遍
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            await loadTargets()
        } while refreshAgain
    }

    private func loadTargets() async {
        // 要问每个应用一遍（本机 24 个应用约半秒），放到后台线程
        let windows = await Task.detached { Windows.list() }.value
        let ego = Ego.app()?.processIdentifier
        if ego == nil { agentSpaces = [] }
        // 空间要另外问 ego，慢一些：先把窗口列出来
        var items = list(windows, ego)
        if ego != nil, let spaces = try? await Ego.spaces() {
            agentSpaces = spaces.filter { $0.createdBy == "agent" && !$0.name.isEmpty }.map(\.name)
            items = list(windows, ego)
        }
        guard screenOK else { return }
        let ids = items.compactMap { $0.window?.id }
        let shots = await Snapshot.windows(ids, width: 380)
        // 这次没截到的（比如窗口去了别的桌面）先留着上一张
        let listed = Set(shots.keys).union(ids)
        thumbs = thumbs.filter { listed.contains($0.key) }
            .merging(shots.mapValues { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) }) { $1 }
    }

    private func list(_ windows: [WindowInfo], _ ego: pid_t?) -> [TargetItem] {
        // 已经在虚拟屏上（在录或摆着）的不再列
        let busy = unavailableWindows.union(recorder.shownWindows)
        let inUse = Set(recordings.map(\.target))
        let open = Set(windows.filter { $0.pid == ego }.map(\.title))
        var items = agentSpaces.filter { !inUse.contains($0) }.map { TargetItem(kind: .space($0), ghost: !open.contains($0)) }
        for w in windows where !busy.contains(w.id) {
            // agent 空间的窗口标题就是空间名，上面已经列了
            if w.pid == ego, agentSpaces.contains(w.title) { continue }
            items.append(TargetItem(kind: .window(w)))
        }
        if targets != items { targets = items }
        let ids = Set(items.map(\.id))
        if selected.contains(where: { !ids.contains($0) }) { selected.removeAll { !ids.contains($0) } }
        return items
    }

    func loadRecents() {
        let dir = URL(fileURLWithPath: outputDir)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let skip = Set(writing.map(\.path)).union([finished?.url.path].compactMap { $0 })
        recents = files
            .filter { ["mp4", "mov"].contains($0.pathExtension.lowercased()) && !skip.contains($0.path) }
            .map { RecentItem(id: $0, date: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.date > $1.date }
            .prefix(1)
            .map { r in meta[r.url].map { RecentItem(id: r.id, date: r.date, seconds: $0.seconds, bytes: $0.bytes) } ?? r }
        // 时长和封面要读视频文件，慢一点补上
        let missing = (recents.map(\.url) + [finished?.url].compactMap { $0 }).filter { posters[$0] == nil }
        guard !missing.isEmpty else { return }
        Task {
            for url in missing {
                let asset = AVURLAsset(url: url)
                let seconds = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
                let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
                meta[url] = (seconds, bytes)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 240, height: 240)
                let frame = try? await gen.image(at: CMTime(seconds: min(1, seconds / 2), preferredTimescale: 600)).image
                // 读不出画面的也记一张空图，免得每次打开面板都重读
                posters[url] = frame.map { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) } ?? NSImage()
            }
            recents = recents.map { r in meta[r.url].map { RecentItem(id: r.id, date: r.date, seconds: $0.seconds, bytes: $0.bytes) } ?? r }
        }
    }

    /// 设置里的画面大小换成点数
    var resolvedSize: (Int, Int) { (try? Self.parseSize(size)) ?? (1920, 1080) }

    // MARK: 录制

    static func parseSize(_ text: String) throws -> (Int, Int) {
        var spec = text.lowercased()
        if spec == "laptop" { spec = laptopSize ?? "1920x1080" }
        let parts = spec.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 320, parts[1] >= 240 else {
            throw OffstageError(L("画面大小要写成 宽x高（比如 1920x1080）或 laptop", "The size must be WIDTHxHEIGHT (for example 1920x1080) or laptop"))
        }
        return (parts[0], parts[1])
    }

    /// 没给的用设置里的。
    func options(size: String? = nil, fps: Int? = nil, cursor: Bool? = nil, audio: Bool? = nil, codec: String? = nil,
                 scale: Int? = nil, output: String? = nil, duration: Double? = nil, background: String? = nil) throws -> RecordOptions {
        let (w, h) = try Self.parseSize(size ?? self.size)
        let fps = fps ?? self.fps
        guard (1...120).contains(fps) else { throw OffstageError(L("帧率要在 1 到 120 之间", "The frame rate must be between 1 and 120")) }
        let codec = codec?.lowercased() ?? (hevc ? "hevc" : "h264")
        guard ["h264", "hevc"].contains(codec) else { throw OffstageError(L("编码只能是 h264 或 hevc", "The codec must be h264 or hevc")) }
        let scale = scale ?? self.scale
        guard scale == 1 || scale == 2 else { throw OffstageError(L("--scale 只能是 1 或 2", "--scale must be 1 or 2")) }
        var out = RecordOptions(width: w, height: h, fps: fps, cursor: cursor ?? self.cursor, hevc: codec == "hevc", scale: scale,
                             audio: audio ?? self.audio, output: output.map { URL(fileURLWithPath: $0) },
                             folder: URL(fileURLWithPath: outputDir), duration: duration)
        out.backdrop = try background.flatMap(Backdrop.parse)
        return out
    }

    // MARK: 界面上的操作

    /// 点一下选中，再点拿出来。选几个就几个一起录或一起移走，先后就是从左到右的次序。
    func pick(_ id: String) {
        if let i = selected.firstIndex(of: id) { selected.remove(at: i) } else { selected.append(id) }
    }

    /// 角上写什么：nil 没选；"" 只选了它；"2" 多选里的第二个
    func mark(_ id: String) -> String? {
        guard let i = selected.firstIndex(of: id) else { return nil }
        return selected.count == 1 ? "" : "\(i + 1)"
    }

    var selectedItems: [TargetItem] { selected.compactMap { id in targets.first { $0.id == id } } }

    func startSelected() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        Task {
            do {
                _ = try await recorder.start(items.map(\.target), try options())
                notice = nil
                selected = []
            } catch {
                notice = error.localizedDescription
            }
            await refreshTargets()
        }
    }

    func stopRecording(_ id: String) {
        stopping.insert(id)
        Task {
            do { _ = try await recorder.stop(id) } catch { notice = error.localizedDescription }
            stopping.remove(id)
            byAgent.remove(id)
            await refreshTargets()
        }
    }

    /// 收起成片卡：这一段回到「最近录制」里
    func dismissFinished() {
        finished = nil
        loadRecents()
    }

    /// 录一块常驻虚拟屏的整块画面
    func recordScreen(_ id: String) {
        Task {
            do {
                var o = try options()
                o.output = Recorder.defaultOutput(in: o.folder, name: screenName(id))
                _ = try await recorder.start([.screen(id)], o)
                notice = nil
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    func removeScreen(_ id: String) {
        Task {
            do { try await recorder.removeScreen(id) } catch { notice = error.localizedDescription }
            await refreshTargets()
        }
    }

    func requestScreen() {
        if !CGRequestScreenCaptureAccess() { openPrivacy("Privacy_ScreenCapture") }
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) { openPrivacy("Privacy_Accessibility") }
    }

    func openPrivacy(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }

    func openOutputFolder() {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: outputDir))
    }

    // MARK: 命令行请求

    /// 请求里点名的窗口或 ego 空间
    private func target(_ req: ControlRequest) throws -> RecordTarget {
        if let name = req.space { return .space(name) }
        if let id = req.spaceId { return .spaceID(id) }
        let q = WindowQuery(id: req.windowId, app: req.app, title: req.title, pid: req.pid)
        guard !q.isEmpty else {
            throw OffstageError(L("要说明是哪个窗口：--window-id、--app、--title、--pid、--space 或 --space-id",
                               "Say which window: --window-id, --app, --title, --pid, --space or --space-id"))
        }
        return .window(q)
    }

    /// stop 没写 --id：只有一段在录就停它
    private func recording(_ id: String?) throws -> String {
        if let id { return id }
        let all = recorder.recordings
        if all.count == 1 { return all[0].id }
        if all.isEmpty { throw OffstageError(L("现在没有在录", "Nothing is being recorded")) }
        let ids = all.map { "\($0.id) “\($0.target)”" }.joined(separator: "; ")
        throw OffstageError(L("有 \(all.count) 段在录，用 --id 指定停哪一段：\(ids)", "\(all.count) recordings are running; pick one with --id: \(ids)"))
    }

    private func statuses() -> [RecordingStatus] {
        recorder.recordings.map {
            RecordingStatus(id: $0.id, target: $0.target, output: $0.output.path,
                            elapsed: (Date().timeIntervalSince($0.startedAt) * 10).rounded() / 10, screen: $0.screen)
        }
    }

    func handle(_ req: ControlRequest) async -> ControlResponse {
        do {
            // 正在为更新退出，新的请求等更新后的 Offstage 来做
            if desktops.restarting, req.cmd != "status" { throw DesktopError("RESTARTING") }
            var r = ControlResponse(ok: true)
            switch req.cmd {
            case "desktop":
                guard let command = req.desktop else { throw DesktopError("INVALID_REQUEST") }
                return await desktops.handle(command)
            case "status":
                r.servicePID = getpid()
                refreshPermissions()
                r.recordings = statuses()
                r.recording = !recorder.recordings.isEmpty
                if !recorder.screens.isEmpty { r.screens = recorder.screens }
                if !axOK || !screenOK {
                    let missing = [screenOK ? nil : L("屏幕录制", "Screen Recording"), axOK ? nil : L("辅助功能", "Accessibility")].compactMap { $0 }
                    r.error = L("缺少权限：", "Missing permissions: ") + missing.joined(separator: L("、", ", "))
                }
            case "list":
                let app = req.app
                r.windows = await Task.detached {
                    Windows.list().filter { w in
                        guard let app else { return true }
                        return w.bundleId?.caseInsensitiveCompare(app) == .orderedSame || w.app.localizedCaseInsensitiveContains(app)
                    }
                }.value
                if Ego.app() != nil {
                    do { r.spaces = try await Ego.spaces() } catch { r.error = error.localizedDescription }
                }
                if !recorder.screens.isEmpty { r.screens = recorder.screens }
            case "start":
                let o = try options(size: req.size, fps: req.fps, cursor: req.cursor, audio: req.audio, codec: req.codec,
                                    scale: req.scale, output: req.output, duration: req.duration, background: req.background)
                if req.screen != nil, req.background != nil {
                    throw OffstageError(L("录常驻屏时用它自己的背景，先用 offstage screen background 换", "A standing screen is recorded with its own background. Change it first with offstage screen background"))
                }
                let info = try await recorder.start([try req.screen.map { .screen($0) } ?? target(req)], o)
                byAgent.insert(info.id)
                r.recording = true
                r.id = info.id
                r.target = info.target
                r.output = info.output.path
                r.size = "\(Int(info.size.width))x\(Int(info.size.height))"
            case "stop":
                let res = try await recorder.stop(try recording(req.id))
                byAgent.remove(res.id)
                r.recording = !recorder.recordings.isEmpty
                r.id = res.id
                r.output = res.output.path
                r.seconds = (res.seconds * 10).rounded() / 10
                r.width = res.width
                r.height = res.height
                r.bytes = res.bytes
            case "screen":
                switch req.action {
                case "create":
                    let (w, h) = try Self.parseSize(req.size ?? size)
                    if req.size != nil { try DisplayPreset.check(CGSize(width: w, height: h)) }
                    r.screen = try await recorder.createScreen(width: w, height: h, by: .agent, backdrop: try req.background.flatMap(Backdrop.parse))
                case "background":
                    guard let id = req.screen, let background = req.background else {
                        throw OffstageError(L("要写虚拟屏的 id 和背景", "Give the screen id and a background"))
                    }
                    r.screen = try await recorder.setBackdrop(try Backdrop.parse(background), on: id)
                case "place":
                    guard let id = req.screen else { throw OffstageError(L("要写虚拟屏的 id", "Give the screen id")) }
                    var cell: CGRect?
                    if let text = req.frame {
                        let n = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                        guard n.count == 4, n[2] >= 1, n[3] >= 1 else {
                            throw OffstageError(L("--frame 要写成 x,y,宽,高（比如 0,0,960,1080）", "--frame must be x,y,width,height (for example 0,0,960,1080)"))
                        }
                        cell = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
                    }
                    r.screen = try await recorder.place(try target(req), on: id, at: cell)
                case "remove":
                    guard let id = req.screen else { throw OffstageError(L("要写虚拟屏的 id", "Give the screen id")) }
                    let removal = try await id == "spare" ? recorder.removeSpares() : recorder.removeScreen(id, keep: true)
                    if id != "spare" || removal != .gone { r.connected = removal != .gone }
                    switch removal {
                    case .gone: break
                    case .spare: r.note = L("窗口已放回。这块屏留着备用，同尺寸的 screen create 会直接用它，没人用会自动撤。现在就撤用 offstage screen remove spare。",
                                            "The windows are back. The display is kept for the next screen create of the same size and removed when nobody uses it. To remove it now, run offstage screen remove spare.")
                    case .waiting: r.note = L("后面接着的屏还在用，这块屏等它用完就撤。", "A display attached after this one is still in use. This one is removed when that is done.")
                    case .later: r.note = L("用户的屏幕锁着或睡着了，macOS 这时挪不动窗口，也断不开虚拟屏。用户回来后会自动放回、撤掉。", "The user's screen is locked or asleep. macOS moves no windows and disconnects no displays until the user is back. Then the windows go back and the display is removed.")
                    }
                case "list":
                    r.screens = recorder.screens
                default:
                    throw OffstageError(L("offstage screen 后面要跟 create、place、background、remove 或 list", "offstage screen needs create, place, background, remove or list"))
                }
            default:
                throw OffstageError(L("不认识的命令 \(req.cmd)", "Unknown command \(req.cmd)"))
            }
            return r
        } catch {
            var r = ControlResponse(ok: false, error: error.localizedDescription)
            r.code = (error as? DesktopError)?.code
            return r
        }
    }
}
