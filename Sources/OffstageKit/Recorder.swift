import AppKit
import AVFoundation
import ScreenCaptureKit

public enum RecordTarget: Sendable {
    /// 任意应用的一个窗口
    case window(WindowQuery)
    /// 名字是这个的 ego 任务空间；没人在看时会自动开成独立窗口
    case space(String)
    /// ego-browser 里的空间 id
    case spaceID(Int)
    /// 一块常驻的虚拟屏，录它的整块画面
    case screen(String)
}

public struct RecordOptions: Sendable {
    public var width: Int
    public var height: Int
    public var fps: Int
    public var cursor: Bool
    public var hevc: Bool
    /// 视频像素是画面点数的几倍：2 或 1
    public var scale: Int
    /// 录进被录应用的声音
    public var audio: Bool
    /// 没指定 output 时存进 folder，按录的对象起名
    public var output: URL?
    public var folder: URL
    public var duration: Double?
    /// 录的时候虚拟屏用什么背景。录常驻屏时不看这一项，用那块屏自己的
    public var backdrop: Backdrop?

    public init(width: Int, height: Int, fps: Int, cursor: Bool, hevc: Bool, scale: Int, audio: Bool,
                output: URL?, folder: URL, duration: Double?) {
        self.width = width
        self.height = height
        self.fps = fps
        self.cursor = cursor
        self.hevc = hevc
        self.scale = scale
        self.audio = audio
        self.output = output
        self.folder = folder
        self.duration = duration
    }
}

public struct RecordingInfo: Sendable, Identifiable, Equatable {
    /// "r1"、"r2"…：同时录几段时靠它区分
    public let id: String
    public let target: String
    public let output: URL
    public let startedAt: Date
    /// 录的是哪块常驻虚拟屏；录单个窗口时为 nil
    public let screen: String?
    /// 画面大小（点）
    public let size: CGSize
    public let fps: Int
    /// 画面里那些窗口各自的应用（进程号），按摆放顺序
    public let pids: [Int32]
}

public struct RecordingResult: Sendable {
    public let id: String
    public let output: URL
    public let seconds: Double
    public let width: Int
    public let height: Int
    public let bytes: Int64
}

/// 一块常驻的虚拟屏（offstage screen list 返回的一项）。
public struct ScreenInfo: Codable, Sendable, Identifiable, Equatable {
    /// "s1"、"s2"…
    public let id: String
    /// 画面大小（点），如 "1920x1080"
    public let size: String
    /// 画面左上角在全局坐标里的位置：自己把窗口开到这块屏上时用
    public let origin: [Int]
    /// 摆在上面的窗口编号
    public let windows: [Int]
    /// 正在录它的那一段的 id
    public let recording: String?
    /// 换过的背景，"#RRGGBB" 或图片路径。和主屏一样时不写
    public let background: String?
}

/// 常驻屏是人在界面里建的，还是命令行建的
public enum ScreenCreator: String, Codable, Sendable { case user, agent }

/// 任务结束后留着的空屏
public struct SpareDisplays: Equatable, Sendable {
    public let count: Int
    /// 还有几分钟撤掉，nil 是一直留着
    public let minutes: Int?
}

/// 一次只让一个过去，按先来后到。
@MainActor
final class Turn {
    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if taken { await withCheckedContinuation { waiting.append($0) } }
        taken = true
    }
    func give() {
        if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() }
    }
}

/// 录制都在虚拟屏上进行：
/// - 录一个窗口：建一块临时虚拟屏 → 把窗口挪过去调成指定大小 → 只录这个应用在窗口区域里的画面 → 停止后放回、移除虚拟屏。
/// - 几个窗口一起录：临时虚拟屏上并排摆好，录整块画面。
/// - 常驻虚拟屏：先建好、摆好窗口，再录整块画面；录完屏还在，要自己移除。
/// 可以同时录几段，各用各的虚拟屏。开始、停止、摆窗口这些操作排队一个个做（开 ego 的藏着的空间要动前台和指针，不能交叉）。
@MainActor
public final class Recorder {
    /// 录制或虚拟屏有变化
    public var onChange: (() -> Void)?
    /// 窗口没了、到了设定的时长、或系统中断录制时，自动停止后回调。
    public var onAutoStop: ((RecordingInfo, Result<RecordingResult, Error>) -> Void)?
    /// 一段录制存好了（不管是谁停的）。
    public var onFinish: ((RecordingInfo, RecordingResult) -> Void)?
    /// 已经停了、文件还在收尾的那几段的输出文件
    public private(set) var finishing: Set<URL> = [] { didSet { onChange?() } }
    /// 正在做、排着队的操作数
    public private(set) var pending = 0 { didSet { onChange?() } }

    private var sessions: [Session] = [] { didSet { onChange?() } }
    private var stages: [Stage] = [] { didSet { onChange?() } }
    private var agentProcesses: [pid_t: UUID] = [:]
    var parkedDisplays: [String] { stages.filter(\.parked).map(\.id) }
    /// 任务用着的屏和任务留下的空屏一共多少像素，按 2 倍算，带菜单栏那一条
    var desktopPixels: Int { stages.filter { $0.agent != nil }.map(\.display.bounds).reduce(0) { $0 + Int($1.width) * Int($1.height) * 4 } }
    /// 接上或撤掉屏幕前后各调一次：正在跑的会话先停手，等屏幕稳了再接着做
    var beforeDisplayChange: (() async -> Void)?
    var afterDisplayChange: (() async -> Void)?
    /// 虚拟屏的菜单栏有多高，上次量到的。macOS 26 和 27 上是 30 点
    private var menuBar = 30
    private var lastRecording = 0
    private var lastScreen = 0
    private var tail: Task<Void, Never>?
    private var windowWatch: Task<Void, Never>?
    /// 接撤屏返回以后，接着把晚动的窗口搬回去
    private var lateWatch: Task<Void, Never>?

    /// 一块虚拟屏和摆在上面的窗口
    private final class Stage {
        private(set) var id: String
        let display: any ConnectedDisplay
        /// 虚拟屏菜单栏的高度
        let bar: CGFloat
        /// 画面贴着屏的底边
        let atBottom: Bool
        /// 除去菜单栏，这块屏有多大。录制时画面可以比它小
        let full: CGSize
        private(set) var size: CGSize
        /// 跟着一段录制建的，录完就移除；不出现在 screens 里
        private(set) var temporary: Bool
        var agent: UUID?
        /// 空着等下一个任务复用，从这个时刻算起
        var parkedSince: ContinuousClock.Instant?
        var parked: Bool { parkedSince != nil }
        /// 已经要撤了，等接在它后面的屏用完
        var leaving = false
        /// 上一次运行时放在这里、还没认回来的窗口
        var missing: [Saved.Window] = []
        /// 锁屏时用完的，上面的窗口还没放回原处，这之前不撤也不给别人用。解锁后每秒看一次，应用答应了却搬不动的，这么多次就算了
        var owing = 0
        var standing: Bool { !temporary && agent == nil && !parked }
        /// 常驻屏是谁建的；任务屏和录制屏为 nil
        var creator: ScreenCreator?
        /// 上面什么都没有，从这个时刻算起
        var emptySince: ContinuousClock.Instant? = .now
        var placed: [Placed] = [] { didSet { if placed.isEmpty != oldValue.isEmpty { emptySince = placed.isEmpty ? .now : nil } } }
        var arranger = DesktopArranger()

        /// 画面区域（全局坐标）：菜单栏以下、宽高是要的大小。插拔显示器时虚拟屏会被挪开，所以每次现算
        var area: CGRect {
            let b = display.bounds
            return CGRect(x: b.minX, y: atBottom ? b.maxY - size.height : b.minY + bar, width: size.width, height: size.height)
        }

        init(id: String, display: any ConnectedDisplay, bar: CGFloat, atBottom: Bool, full: CGSize, size: CGSize, temporary: Bool) {
            self.id = id
            self.display = display
            self.bar = bar
            self.atBottom = atBottom
            self.full = full
            self.size = size
            self.temporary = temporary
        }

        /// 录制屏或常驻屏用完了：当空屏留着，能给下个任务用。leaving 是本来就要撤，等接在它后面的屏用完
        func leave(as id: String, leaving: Bool) {
            self.id = id
            size = full
            temporary = false
            creator = nil
            self.leaving = leaving
            parkedSince = .now
        }
    }

    private struct Placed {
        let window: AXUIElement
        let id: Int
        let original: CGRect
        /// 自动开出来的、或原本收在程序坞里的窗口，放回后收进程序坞
        let minimizeAfter: Bool
    }

    private final class Session {
        let info: RecordingInfo
        let stage: Stage
        /// 录单个窗口时盯着它：窗口没了就自动停
        let window: AXUIElement?
        let stream: SCStream
        let delegate: StreamDelegate
        let source: PreviewSource
        var watchdog: Task<Void, Never>?

        init(info: RecordingInfo, stage: Stage, window: AXUIElement?, stream: SCStream, delegate: StreamDelegate, source: PreviewSource) {
            self.info = info
            self.stage = stage
            self.window = window
            self.stream = stream
            self.delegate = delegate
            self.source = source
        }
    }

    public init() {}

    public var recordings: [RecordingInfo] { sessions.map(\.info) }

    public var screens: [ScreenInfo] { stages.filter(\.standing).map(info) }

    /// 没有在录的、也没有虚拟屏
    public var idle: Bool { sessions.isEmpty && stages.isEmpty }
    /// 没有在录的，虚拟屏也都空着等复用：重启不会打断谁
    public var restful: Bool { sessions.isEmpty && stages.allSatisfy(\.parked) }

    /// 已经在某块虚拟屏上（在录或摆着）的窗口编号
    public var busyWindows: Set<Int> { Set(stages.flatMap { $0.placed.map(\.id) + $0.missing.map(\.id) }) }
    /// On one of the virtual displays, also when its app put it there by itself.
    func shows(_ frame: CGRect) -> Bool { stages.contains { $0.display.bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) } }

    /// 画面在某块虚拟屏上的窗口，不管是谁开的：offstage run 的命令开的窗口没有登记
    public var shownWindows: Set<Int> {
        let areas = stages.map(\.display.bounds)
        guard !areas.isEmpty else { return [] }
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(rows.compactMap { row in
            guard let data = row[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: data),
                  areas.contains(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { return nil }
            return row[kCGWindowNumber as String] as? Int
        })
    }

    private func info(_ s: Stage) -> ScreenInfo {
        ScreenInfo(id: s.id, size: "\(Int(s.area.width))x\(Int(s.area.height))", origin: [Int(s.area.minX), Int(s.area.minY)],
                   windows: s.placed.map(\.id), recording: sessions.first { $0.stage === s }?.info.id, background: s.display.backdrop?.text)
    }

    // MARK: 对外的操作

    /// 开始录。一个对象：录这个窗口（或这块常驻虚拟屏）；几个窗口：并排摆在一块临时虚拟屏上一起录。
    public func start(_ targets: [RecordTarget], _ o: RecordOptions) async throws -> RecordingInfo {
        var changes = true
        if targets.count == 1, case .screen = targets[0] { changes = false }
        if changes { try await makeRoom() }
        defer { if changes { room.give() } }
        return try await exclusive(displays: changes) { try await self.begin(targets, o) }
    }

    public func stop(_ id: String) async throws -> RecordingResult {
        let changes = sessions.first { $0.info.id == id }?.stage.temporary == true
        return try await exclusive(displays: changes) { try await self.end(id) }
    }

    /// 建一块常驻的虚拟屏，大小取放得下的那一档。
    public func createScreen(width: Int, height: Int, by creator: ScreenCreator = .user, backdrop: Backdrop? = nil) async throws -> ScreenInfo {
        let size = CGSize(width: width, height: height), full = DisplayPreset.holding(size) ?? size
        let width = Int(full.width), height = Int(full.height)
        let connects = vacantDesktop(width: width, height: height) == nil
        if connects { try await makeRoom() }
        defer { if connects { room.give() } }
        do { return try await create(width: width, height: height, connects: connects, by: creator, backdrop: backdrop) }
        catch is SpareTaken {
            try await makeRoom()
            defer { room.give() }
            return try await create(width: width, height: height, connects: true, by: creator, backdrop: backdrop)
        }
    }

    /// 空着的那块刚被别人用掉。要新接一块，得先看系统撑不撑得住
    struct SpareTaken: Error {}

    private func create(width: Int, height: Int, connects: Bool, by creator: ScreenCreator, backdrop: Backdrop?) async throws -> ScreenInfo {
        try await exclusive(displays: true) {
            // 接一次屏，系统就多一份配颜色的活（见 DisplayLoad），所以有留着的先用
            let stage: Stage
            if let spare = self.vacantDesktop(width: width, height: height) {
                stage = spare
                stage.agent = nil
                stage.parkedSince = nil
                stage.leaving = false
                stage.emptySince = .now
            } else {
                guard connects else { throw SpareTaken() }
                stage = try await self.makeStage(width: width, height: height, temporary: false)
            }
            stage.creator = creator
            do { try await stage.display.setBackdrop(backdrop) } catch { await self.retire(stage); throw error }
            return self.info(stage)
        }
    }

    /// 换一块常驻屏的背景，nil 是和主屏一样。
    public func setBackdrop(_ backdrop: Backdrop?, on id: String) async throws -> ScreenInfo {
        try await exclusive {
            let stage = try self.screen(id)
            try await stage.display.setBackdrop(backdrop)
            self.onChange?()
            return self.info(stage)
        }
    }

    package func createTrialScreen() async throws -> ScreenInfo {
        try await exclusive {
            let stage = try await self.makeStage(width: 1920, height: 1080, temporary: false, isolatedTrial: true)
            return self.info(stage)
        }
    }

    /// 把一个窗口摆到常驻虚拟屏上。cell 是相对画面左上角的位置和大小（点），nil 表示占满画面。
    /// 已经在这块屏上的窗口再摆一次就是换位置。
    public func place(_ target: RecordTarget, on id: String, at cell: CGRect?) async throws -> ScreenInfo {
        try await exclusive {
            try self.checkAccessibility()
            let stage = try self.screen(id)
            let (window, opened) = try await self.resolve(target)
            _ = try await self.put(window, on: stage, at: cell, opened: opened)
            return self.info(stage)
        }
    }

    /// 常驻屏之间移动时直接转交 Placed，保留最初的本机位置和最小化状态。
    public func transfer(_ id: Int, from source: String?, to destination: String?, at point: CGPoint?,
                         original: CGRect? = nil) async throws {
        try await exclusive {
            try self.checkAccessibility()
            let old = try source.map(self.screen)
            let next = try destination.map(self.screen)
            if let old, let i = old.placed.firstIndex(where: { $0.id == id }) {
                let p = old.placed[i]
                guard let now = AX.frame(p.window) else { throw Self.windowGone }
                if let next {
                    guard old !== next else { return }
                    let cell = self.dropCell(p.window, size: now.size, point: point, on: next)
                    do { _ = try await self.position(p.window, on: next, at: cell) }
                    catch { AX.setFrame(p.window, now); throw error }
                    next.placed.append(p)
                } else {
                    await self.restore(p)
                }
                old.placed.remove(at: i)
                self.onChange?()
            } else if old == nil, let next, !self.busyWindows.contains(id) {
                let (window, _) = try await self.resolve(.window(WindowQuery(id: id)))
                guard let now = AX.frame(window) else { throw Self.windowGone }
                let cell = self.dropCell(window, size: now.size, point: point, on: next)
                _ = try await self.put(window, on: next, at: cell, opened: false, original: original)
            } else { throw Self.windowGone }
        }
    }

    private func dropCell(_ window: AXUIElement, size: CGSize, point: CGPoint?, on stage: Stage) -> CGRect {
        DesktopGeometry(stage.size).placement(at: point, window: size, index: stage.placed.count,
                                              fixed: !AX.settable(window, kAXSizeAttribute))
    }

    public func restoreWindows(on id: String) async throws {
        try await exclusive {
            let stage = try self.screen(id)
            for p in stage.placed { await self.restore(p) }
            stage.placed.removeAll()
            self.onChange?()
        }
    }

    /// 工具栏与标题栏双击使用同一个还原记录。只调整已在屏内的窗口，避免逐扇执行跨屏搬移。
    public func arrangeWindows(on id: String, matching expected: DesktopArrangement? = nil, zoom window: Int? = nil) async throws {
        try await exclusive {
            try self.checkAccessibility()
            let (stage, area) = try self.desktop(id)
            let windows = self.desktopWindows(stage, in: area)
            guard windows.count == stage.placed.count else { throw Self.windowGone }
            let before = windows.filter { window == nil || $0.id == window }
            guard before.allSatisfy({ CGRect(origin: .zero, size: area.size).intersects($0.frame) }) else { throw Self.windowGone }
            guard let plan = stage.arranger.plan(before, in: area.size), plan.enabled else { return }
            // 排队期间若屏内的窗口或可执行的动作变了，刷新界面，让用户重新选择。
            if let expected, expected.action != plan.action || expected.targets.map(\.id) != plan.targets.map(\.id) { return }
            let placed = stage.placed.filter { window == nil || $0.id == window }
            var actual = before
            func global(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: area.minX, dy: area.minY) }
            @MainActor func move(_ i: Int, to frame: CGRect) throws {
                let p = placed[i], old = actual[i]
                guard old.frame != frame else { return }
                AX.arrange(p.window, from: global(old.frame), to: global(frame), resizable: old.resizable)
                guard let result = AX.frame(p.window) else { throw Self.windowGone }
                actual[i].frame = result.offsetBy(dx: -area.minX, dy: -area.minY)
            }
            do {
                for i in actual.indices { try move(i, to: plan.targets[i].frame) }
                if plan.action == .split {
                    let conflict = OffstageError(L("窗口的最小宽度超过屏幕可用空间。请换一块更宽的虚拟屏。", "The windows need more room side by side. Try a wider display."))
                    // 应用实际接受的宽度可能大于半屏。把多出的宽度从另一侧扣除。
                    let left = actual[0].frame, right = actual[1].frame
                    if let cells = DesktopArranger.fitSplit(left: left, right: right, in: area.size) {
                        for i in actual.indices { try move(i, to: cells[i]) }
                    }
                    guard actual[0].frame.maxX <= actual[1].frame.minX, actual[1].frame.maxX <= area.width else { throw conflict }
                }
            } catch {
                for i in before.indices where actual[i].frame != before[i].frame {
                    AX.arrange(placed[i].window, from: global(actual[i].frame), to: global(before[i].frame), resizable: before[i].resizable)
                }
                throw error
            }
            stage.arranger.record(plan.action, before: before, after: actual)
        }
    }

    public enum Removal: Sendable {
        case gone
        /// 先留着给下一次用，和任务用完的空屏一样
        case spare
        /// 要等后面接着的屏用完才能撤
        case waiting
        /// 用户的屏睡着或锁着，macOS 断不开屏，窗口也挪不动。先留着，用户回来后放回、撤掉
        case later
    }
    /// 移除常驻虚拟屏，上面的窗口放回原处。keep：先当空屏留着。反复接撤会拖垮系统（见 DisplayLoad），脚本和 agent 常这么做。
    @discardableResult
    public func removeScreen(_ id: String, keep: Bool = false) async throws -> Removal {
        try await exclusive(displays: true) {
            if let spare = self.stages.first(where: { $0.id == id && $0.parked }) {
                spare.leaving = true
                try await self.disconnect(self.stages.drop { $0 !== spare }.filter(\.parked))
                return self.removal(of: spare)
            }
            let stage = try self.screen(id)
            if let s = self.sessions.first(where: { $0.stage === stage }) {
                throw OffstageError(L("虚拟屏 \(id) 正在录（\(s.info.id)），先停止录制", "Screen \(id) is being recorded (\(s.info.id)); stop that recording first"))
            }
            if keep, self.currentLife != .zero {
                await self.retire(stage, keep: true)
                return stage.owing > 0 ? .later : .spare
            }
            // 后面只剩空屏时一起撤，不然这块要等它们到期
            let behind = self.stages.drop { $0 !== stage }.dropFirst()
            if behind.allSatisfy(\.parked) { try await self.disconnect(Array(behind)) }
            await self.retire(stage)
            return self.removal(of: stage)
        }
    }
    private func removal(of stage: Stage) -> Removal {
        stages.contains { $0 === stage } ? userAway || stage.owing > 0 ? .later : .waiting : .gone
    }

    /// 预览用：这段录制或这块常驻虚拟屏的画面来源。
    public func previewSource(_ id: String) async throws -> PreviewSource {
        if let s = sessions.first(where: { $0.info.id == id }) { return s.source }
        let stage = try screen(id)
        let (filter, bounds) = try await filter(stage, pid: nil)
        return PreviewSource(filter: filter, rect: stage.area.offsetBy(dx: -bounds.minX, dy: -bounds.minY), size: stage.area.size)
    }

    /// 退出前：停掉所有录制（视频照常存好），窗口都放回原处，移除所有虚拟屏。
    public func shutdown() async {
        _ = try? await exclusive {
            for s in self.sessions { _ = try? await self.end(s.info.id) }
            for stage in self.stages.reversed() { await self.remove(stage) }
        }
    }

    // MARK: 重新打开以后接着用

    /// 屏和上面的窗口，写给下一次运行的 Offstage（见 Handover）
    struct Saved: Codable, Equatable {
        struct Window: Codable, Equatable { let id: Int, pid: pid_t, birth: ProcessBirth, original: CGRect, minimizeAfter: Bool }
        struct Screen: Codable, Equatable {
            let id: String, display: HeldScreen, bar: CGFloat, atBottom: Bool, full: CGSize, size: CGSize, temporary: Bool, agent: UUID?
            let parkedSince: ContinuousClock.Instant?, leaving: Bool, creator: ScreenCreator?, emptySince: ContinuousClock.Instant?
            let windows: [Window]
            var owing: Int?
        }
        var guests: [Window]?
        var screens: [Screen]
        let lastScreen: Int, lastRecording: Int, menuBar: Int
    }

    var saved: Saved {
        Saved(guests: guests.isEmpty ? nil : guests, screens: stages.map { stage in
            Saved.Screen(id: stage.id, display: stage.display.held, bar: stage.bar, atBottom: stage.atBottom, full: stage.full, size: stage.size,
                         temporary: stage.temporary, agent: stage.agent, parkedSince: stage.parkedSince, leaving: stage.leaving,
                         creator: stage.creator, emptySince: stage.emptySince, windows: stage.placed.compactMap(Self.saved) + stage.missing,
                         owing: stage.owing == 0 ? nil : stage.owing)
        }, lastScreen: lastScreen, lastRecording: lastRecording, menuBar: menuBar)
    }

    private static func saved(_ p: Placed) -> Saved.Window? {
        let pid = Windows.pid(of: p.window)
        return ProcessBirth(pid).map { .init(id: p.id, pid: pid, birth: $0, original: p.original, minimizeAfter: p.minimizeAfter) }
    }

    func restore(_ saved: Saved) async {
        (lastScreen, lastRecording, menuBar) = (saved.lastScreen, saved.lastRecording, saved.menuBar)
        var backdrops: [(Stage, Backdrop)] = []
        for item in saved.screens {
            guard let display = mac.reconnect(item.display) else { continue }
            let stage = Stage(id: item.id, display: display, bar: item.bar, atBottom: item.atBottom, full: item.full, size: item.size, temporary: item.temporary)
            (stage.agent, stage.parkedSince, stage.leaving) = (item.agent, item.parkedSince, item.leaving)
            (stage.creator, stage.emptySince) = (item.creator, item.emptySince ?? .now)
            (stage.missing, stage.owing) = (item.windows, item.owing ?? 0)
            stages.append(stage)
            if let text = item.display.backdrop, let backdrop = try? Backdrop.parse(text) { backdrops.append((stage, backdrop)) }
        }
        guard !stages.isEmpty else { return }
        // 先护住指针，再慢慢认窗口
        try? mac.startFence(required: stages.contains { $0.agent != nil })
        VirtualScreen.refreshFence()
        for stage in stages { await recognize(stage) }
        for (stage, backdrop) in backdrops { try? await stage.display.setBackdrop(backdrop) }
        watchLoad()
        watchStandingWindows()
        guests = saved.guests ?? []
        sendGuestsHome()
    }

    /// 应用正忙时列不出它的窗口，先记着，下一次再认
    private func recognize(_ stage: Stage) async {
        for w in stage.missing {
            var window: AXUIElement?
            if ProcessBirth(w.pid) == w.birth, Windows.exists(w.id) {
                window = try? await Self.find(WindowQuery(id: w.id))
                if window == nil { continue }
            }
            stage.missing.removeAll { $0 == w }
            if let window { stage.placed.append(Placed(window: window, id: w.id, original: w.original, minimizeAfter: w.minimizeAfter)) }
        }
    }

    /// 持有它的进程没了
    func lost(_ id: String) -> Bool { stages.first { $0.id == id && !$0.temporary }?.display.lost == true }

    /// 没有任务来认的屏当空屏留着；录到一半断了的，把窗口放回原处
    func finishRestoring(tasks: Set<UUID>) {
        for stage in stages {
            guard let owner = stage.agent, !stage.parked, !tasks.contains(owner) else { continue }
            if stage.creator == nil { stage.parkedSince = .now } else { stage.agent = nil }
        }
        guard stages.contains(where: \.temporary) else { return }
        Task { try? await self.exclusive(displays: true) { for stage in self.stages.reversed() where stage.temporary { await self.retire(stage) } } }
    }

    /// 更新前：在录的都停下存好，屏留着
    package func finishRecordings() async {
        _ = try? await exclusive { for s in self.sessions { _ = try? await self.end(s.info.id) } }
    }

    /// 持有虚拟屏的进程没了，屏也都没了，窗口已经被系统挪走。任务用着的等任务自己结束
    func displaysLost() {
        Task {
            try? await self.exclusive(displays: true) {
                for stage in self.stages.reversed() where stage.display.lost && !stage.temporary && (stage.agent == nil || stage.parked) { await self.remove(stage) }
            }
        }
    }

    // MARK: 排队

    private func exclusive<T: Sendable>(displays: Bool = false, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        guard displays else { return try await enqueue(body) }
        await beforeDisplayChange?()
        let result: Result<T, Error>
        do { result = .success(try await enqueue(body)) } catch { result = .failure(error) }
        await afterDisplayChange?()
        return try result.get()
    }

    private func enqueue<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        pending += 1
        let task = Task { @MainActor () async throws -> T in
            await previous?.value
            defer { self.pending -= 1 }
            return try await body()
        }
        tail = Task { @MainActor in _ = try? await task.value }
        return try await task.value
    }

    // MARK: 开始、停止

    private func checkAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw OffstageError(L("Offstage 还没有「辅助功能」权限，请在 系统设置 → 隐私与安全性 → 辅助功能 里打开 Offstage",
                               "Offstage does not have the Accessibility permission. Turn it on in System Settings → Privacy & Security → Accessibility"))
        }
    }

    private func begin(_ targets: [RecordTarget], _ o: RecordOptions) async throws -> RecordingInfo {
        try checkAccessibility()
        guard CGPreflightScreenCaptureAccess() else {
            throw OffstageError(L("Offstage 还没有「屏幕录制」权限，请在 系统设置 → 隐私与安全性 → 屏幕与系统录音 里打开 Offstage，然后重开 Offstage",
                               "Offstage does not have the Screen Recording permission. Turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Offstage"))
        }
        if let out = o.output, FileManager.default.fileExists(atPath: out.path) {
            throw OffstageError(L("输出文件已存在：\(out.path)", "The output file already exists: \(out.path)"))
        }

        // 录常驻虚拟屏的整块画面
        if targets.count == 1, case .screen(let id) = targets[0] {
            let stage = try screen(id)
            if let s = sessions.first(where: { $0.stage === stage }) {
                throw OffstageError(L("虚拟屏 \(id) 已经在录了（\(s.info.id)）", "Screen \(id) is already being recorded (\(s.info.id))"))
            }
            return try await record(stage, window: nil, rect: stage.area, name: L("虚拟屏 \(id)", "Screen \(id)"), o)
        }

        // 先把窗口都找到（藏着的 ego 空间在这一步开成窗口），再建虚拟屏
        var found: [(window: AXUIElement, opened: Bool)] = []
        var stage: Stage?
        do {
            for t in targets { found.append(try await resolve(t)) }
            let st = try await makeStage(width: o.width, height: o.height, temporary: true)
            stage = st
            try await st.display.setBackdrop(o.backdrop)
            if found.count == 1 {
                let frame = try await put(found[0].window, on: st, at: nil, opened: found[0].opened)
                let name = AX.title(found[0].window)
                let pid = Windows.pid(of: found[0].window)
                let shown = name.isEmpty ? (mac.app(pid)?.localizedName ?? "window") : name
                return try await record(st, window: found[0].window, rect: frame, name: shown, o)
            }
            let cells = Self.tile(found.count, in: st.area.size)
            for (i, f) in found.enumerated() { _ = try await put(f.window, on: st, at: cells[i], opened: f.opened) }
            let name = found.map { AX.title($0.window) }.filter { !$0.isEmpty }.joined(separator: " + ")
            return try await record(st, window: nil, rect: st.area, name: name.isEmpty ? "windows" : name, o)
        } catch {
            // 刚开出来、还没摆上虚拟屏的 ego 空间窗口，收回程序坞
            for f in found where f.opened && stage?.placed.contains(where: { CFEqual($0.window, f.window) }) != true {
                AX.set(f.window, kAXMinimizedAttribute, kCFBooleanTrue)
            }
            if let stage { await remove(stage) }
            throw error
        }
    }

    /// 开始录 stage 上 rect 这块区域（全局坐标）。window 不为 nil：只录这个窗口所属的应用，并盯着这个窗口。
    private func record(_ stage: Stage, window: AXUIElement?, rect: CGRect, name: String, _ o: RecordOptions) async throws -> RecordingInfo {
        let output = o.output ?? Self.defaultOutput(in: o.folder, name: name)
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw OffstageError(L("输出文件已存在：\(output.path)", "The output file already exists: \(output.path)"))
        }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

        let (filter, bounds) = try await filter(stage, pid: window.map { Windows.pid(of: $0) })
        let cfg = SCStreamConfiguration()
        // 录单个窗口时只录这个应用在窗口区域里的画面（含它弹出的菜单、气泡），菜单栏和桌面不录
        cfg.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let k = o.scale == 1 ? 1 : stage.display.scale
        // 视频编码要偶数宽高
        cfg.width = Int(rect.width * k) & ~1
        cfg.height = Int(rect.height * k) & ~1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(o.fps))
        cfg.showsCursor = o.cursor
        cfg.capturesAudio = o.audio
        let delegate = StreamDelegate()
        let stream = SCStream(filter: filter, configuration: cfg, delegate: delegate)
        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = output
        rc.outputFileType = output.pathExtension.lowercased() == "mov" ? .mov : .mp4
        rc.videoCodecType = o.hevc ? .hevc : .h264
        try stream.addRecordingOutput(SCRecordingOutput(configuration: rc, delegate: delegate))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            stream.startCapture { e in if let e { c.resume(throwing: e) } else { c.resume() } }
        }

        lastRecording += 1
        let pids = window.map { [Windows.pid(of: $0)] } ?? stage.placed.map { Windows.pid(of: $0.window) }
        let info = RecordingInfo(id: "r\(lastRecording)", target: name, output: output, startedAt: Date(),
                                 screen: stage.temporary ? nil : stage.id, size: rect.size, fps: o.fps, pids: pids)
        let s = Session(info: info, stage: stage, window: window, stream: stream, delegate: delegate,
                        source: PreviewSource(filter: filter, rect: cfg.sourceRect, size: rect.size))
        sessions.append(s)
        s.watchdog = Task { [weak self] in await self?.watch(s, duration: o.duration) }
        return info
    }

    private func end(_ id: String) async throws -> RecordingResult {
        guard let s = sessions.first(where: { $0.info.id == id }) else {
            throw OffstageError(L("没有 id 为 \(id) 的录制", "No recording with id \(id)"))
        }
        finishing.insert(s.info.output)
        defer { finishing.remove(s.info.output) }
        sessions.removeAll { $0 === s }
        s.watchdog?.cancel()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            s.stream.stopCapture { _ in c.resume() }
        }
        await s.delegate.waitFinished()
        // 先把窗口放回原处，再移除虚拟屏
        if s.stage.temporary { await retire(s.stage) }
        if let e = s.delegate.failure { throw e }

        let asset = AVURLAsset(url: s.info.output)
        let seconds = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        let size = (try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)) ?? .zero
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: s.info.output.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let result = RecordingResult(id: id, output: s.info.output, seconds: seconds, width: Int(size.width), height: Int(size.height), bytes: bytes)
        onFinish?(s.info, result)
        return result
    }

    /// 每秒看一次：窗口没了（比如 agent 结束了空间）、到时长、或系统中断，就自动停。
    private func watch(_ s: Session, duration: Double?) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            var windowGone = s.window.map { AX.frame($0) == nil && !StuckApps.contains($0) } ?? false
            // 锁屏时窗口都读不到，不是关了。到时长、被系统断开的照样停
            if windowGone { windowGone = !(await screenJustLocked()) }
            guard sessions.contains(where: { $0 === s }), !Task.isCancelled else { return }
            let timeUp = duration.map { Date().timeIntervalSince(s.info.startedAt) >= $0 } ?? false
            if timeUp || windowGone || s.delegate.streamStopped {
                do { onAutoStop?(s.info, .success(try await stop(s.info.id))) } catch { onAutoStop?(s.info, .failure(error)) }
                return
            }
        }
    }

    // MARK: 虚拟屏和窗口

    private static var windowGone: OffstageError {
        OffstageError(L("窗口已关闭或已移到别处", "The window was closed or moved to another display"))
    }

    private func desktop(_ id: String) throws -> (Stage, CGRect) {
        if let s = sessions.first(where: { $0.info.id == id }) {
            let b = s.stage.display.bounds
            return (s.stage, s.source.rect.offsetBy(dx: b.minX, dy: b.minY))
        }
        let stage = try screen(id)
        return (stage, stage.area)
    }

    public func desktopSize(_ id: String) -> CGSize? { (try? desktop(id))?.1.size }

    /// Internal test clients need the current, usable rectangle, not the display's menu bar.
    package func managedDisplay(_ id: String) throws -> (id: CGDirectDisplayID, area: CGRect) {
        guard let stage = stages.first(where: { $0.id == id && !$0.temporary }) else { throw DesktopError("DISPLAY_CHANGED") }
        return (stage.display.displayID, stage.area)
    }

    package func hasStandingDisplay(_ id: String) -> Bool {
        stages.contains { $0.id == id && !$0.temporary }
    }

    func claimProcess(_ pid: pid_t, owner: UUID) throws {
        guard pending == 0, agentProcesses[pid] == nil || agentProcesses[pid] == owner,
              !stages.contains(where: { stage in stage.placed.contains { Windows.pid(of: $0.window) == pid } })
        else { throw DesktopError("OCCUPIED") }
        agentProcesses[pid] = owner
    }

    /// 上一次运行时已经认过的，见 Handover
    func reclaimProcess(_ pid: pid_t, owner: UUID) { agentProcesses[pid] = owner }

    func dropProcess(_ pid: pid_t, owner: UUID) {
        if agentProcesses[pid] == owner { agentProcesses[pid] = nil }
    }

    private func vacantDesktop(width: Int, height: Int) -> Stage? {
        stages.first { stage in
            stage.parked && stage.owing == 0 && stage.placed.isEmpty && stage.size == CGSize(width:width,height:height) &&
            isConnected(stage.display.displayID) && isClear(stage.area)
        }
    }

    func reserveDesktop(_ owner: UUID, loan: String?, width: Int, height: Int) async throws -> String {
        try await exclusive(displays: true) {
            let candidate = loan == nil ? self.vacantDesktop(width:width,height:height) : nil
            let stage: Stage
            if let loan {
                stage = try self.screen(loan)
                // The last task's window can stay on screen for a moment after its app quit.
                _ = await waitUntil(3) { !stage.placed.isEmpty || self.isClear(stage.area) }
                guard stage.placed.isEmpty, !self.sessions.contains(where: { $0.stage === stage }), self.isClear(stage.area)
                else { throw DesktopError("OCCUPIED") }
            } else if let candidate {
                stage = candidate
            } else {
                do { stage = try await self.makeStage(width:width,height:height,temporary:false,agent:owner) }
                catch let error as DesktopError where error.code == "DISPLAY_BUDGET" {
                    // 数量由 macOS 说了算。接不上时先撤掉空着的，再试一次
                    let idle = self.removable(self.stages.filter(\.parked))
                    guard !idle.isEmpty else { throw error }
                    try await self.disconnect(idle)
                    stage = try await self.makeStage(width:width,height:height,temporary:false,agent:owner)
                }
            }
            if loan != nil || candidate != nil {
                try mac.startFence(required: true)
                VirtualScreen.refreshFence()
                guard mac.fences(stage.display.displayID) else { throw DesktopError("POINTER_GUARD_UNAVAILABLE") }
            }
            stage.agent = owner
            stage.parkedSince = nil
            stage.leaving = false
            self.onChange?()
            return stage.id
        }
    }

    // Disconnecting even a nonadjacent display can relocate other windows on
    // macOS. Park empty task displays until no active task depends on the
    // current topology.
    func returnDesktop(_ id: String, owner: UUID, borrowed: Bool) async throws {
        try await exclusive {
            guard let stage = self.stages.first(where: { $0.id == id && $0.agent == owner }) else { throw DesktopError("STALE_TARGET") }
            if borrowed {
                stage.agent = nil
                stage.emptySince = .now
            } else { stage.parkedSince = .now }
            self.onChange?()
            if stage.display.lost { return await self.remove(stage) }
            guard self.spareLife == .zero, !self.desktopsInUse else { return }
            try await self.disconnect(self.stages.filter(\.parked), ending: owner)
        }
    }

    /// 任务结束后，空出来的屏再留多久给下一个任务：.zero 不留，nil 一直留着。
    /// 接一次、撤一次屏，整台机器都要重新排列显示器
    public var spareLife: Duration? = .seconds(600)
    /// 界面上写的「几块、还剩几分钟」，由任务服务定时更新
    public private(set) var spare: SpareDisplays?
    var desktopsInUse: Bool { stages.contains { $0.agent != nil && !$0.parked } }
    // Removing one display can still move the windows of other tasks.
    private var currentLife: Duration? { spareLife == .zero && desktopsInUse ? .seconds(600) : spareLife }
    /// 还留多久，nil 是一直留着。前面有等着撤的，这块空出来就跟它一起撤
    private func timeLeft(_ stage: Stage) -> Duration? {
        guard let since = stage.parkedSince else { return nil }
        let waited = stage.leaving || stages.prefix { $0 !== stage }.contains(where: \.leaving)
        return waited ? .zero : currentLife.map { $0 - (ContinuousClock.now - since) }
    }
    private func due(_ stage: Stage, within slack: Duration = .zero) -> Bool { timeLeft(stage).map { $0 <= slack } ?? false }
    private var expired: [Stage] {
        let parked = stages.filter(\.parked)
        guard parked.contains(where: { due($0) }) else { return [] }
        // Take those that are nearly due as well, so the screens change once.
        return removable(parked.filter { due($0, within: .seconds(60)) })
    }
    /// 只能从最后接上的往前撤。先撤前面的，后面的会被系统挪位；下次再接屏时，系统在本进程里
    /// 还会把后面那块当成已经拔掉，之后录到的全是黑的，重开 Offstage 才好（2026-12-24 虚拟机实测）。
    private func removable(_ idle: [Stage]) -> [Stage] {
        Array(stages.reversed().prefix { stage in stage.owing == 0 && idle.contains { $0 === stage } })
    }
    /// 还有多久撤，要连后面接着的一起等；后面有在用的、或设成一直留着时为 nil
    private func removedIn(_ stage: Stage) -> Duration? {
        let rest = stages.drop { $0 !== stage }, left = rest.compactMap(timeLeft)
        return left.count == rest.count ? left.max() : nil
    }
    func updateSpare() {
        let parked = stages.filter(\.parked)
        let next = parked.isEmpty ? nil : SpareDisplays(count: parked.count, minutes: parked.compactMap(removedIn).min().map(Self.minutes))
        if spare != next { spare = next; onChange?() }
    }
    static func minutes(_ left: Duration) -> Int { max(0, Int((Double(left.components.seconds) / 60).rounded(.up))) }
    /// 不等到期，现在就撤
    @discardableResult
    public func removeSpares() async throws -> Removal {
        try await exclusive(displays: true) {
            for stage in self.stages where stage.parked { stage.leaving = true }
            try await self.disconnect(self.stages.filter(\.parked))
        }
        updateSpare()
        if spare != nil {
            if userAway || stages.contains(where: { $0.owing > 0 }) { return .later }
            throw OffstageError(L("后面接着的屏还在用，等它用完就撤。现在撤会影响那块屏。",
                                  "A display attached after this one is still in use. This one is removed when that is done, so the other keeps working."))
        }
        return .gone
    }

    /// Every connected display, for an agent that looks for a free one.
    struct DisplayState {
        let id: String, size: CGSize, creator: ScreenCreator?
        let temporary: Bool, parked: Bool, vacant: Bool
        let freeFor: Duration?, removedIn: Duration?
    }
    var displayStates: [DisplayState] {
        let windows = Windows.visibleWindows().filter { !isGuest($0.key, $0.value.pid) }.values, now = ContinuousClock.now
        return stages.map { stage in
            let vacant = !stage.temporary && (stage.agent == nil || stage.parked) && stage.placed.isEmpty &&
                !sessions.contains { $0.stage === stage } && !windows.contains { $0.frame.intersects(stage.area) && !Windows.isSystems($0.pid) }
            let since = stage.parkedSince ?? stage.emptySince
            return DisplayState(id: stage.id, size: stage.size, creator: stage.creator, temporary: stage.temporary, parked: stage.parked,
                                vacant: vacant, freeFor: vacant ? since.map { now - $0 } : nil,
                                removedIn: removedIn(stage))
        }
    }
    var parkedTooLong: Bool { !userAway && !expired.isEmpty }
    func releaseParked() async throws {
        try await exclusive(displays: true) { try await self.disconnect(self.expired) }
    }
    /// Whether a task of this size can start, or this one end, without a display change.
    func hasSpare(width: Int, height: Int) -> Bool { vacantDesktop(width: width, height: height) != nil }

    private func disconnect(_ idle: [Stage], ending owner: UUID? = nil) async throws {
        let idle = removable(idle)
        guard !idle.isEmpty else { return }
        // 睡着时撤，系统照样留着它，要到亮屏才断开（2026-12-30 虚拟机 26.6.2）。一夜的测试每次都接新的，会越积越多。
        // 先留着给下一个任务用，用户回来后到期的一起撤。锁屏时也等：撤屏会挪动用户的窗口，这时搬不回来
        guard !userAway else { return idle.forEach { $0.leaving = true } }
        let physical = VirtualScreen.origins().filter { CGDisplayVendorNumber($0.key) != 0x7664 }
        let others = trackWindows(except: idle.map(\.display.bounds), ending: owner)
        // Disconnect them together, so that every app adapts once.
        for item in idle where item.placed.isEmpty { item.display.remove() }
        for item in idle { await remove(item) }
        let live = Set(NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
        })
        let origins = VirtualScreen.origins()
        guard idle.allSatisfy({ origins[$0.display.displayID] == nil && !live.contains($0.display.displayID) }),
              physical.allSatisfy({ origins[$0.key] == $0.value })
        else { throw DesktopError("CLEANUP_PENDING") }
        await restoreDisplacedWindows(others)
    }

    /// 实体屏上放得下窗口的范围
    private var hostArea: CGRect? {
        guard let main = NSScreen.screens.first, let host = NSScreen.screens.first(where: { !VirtualScreen.owns($0) }) else { return nil }
        let visible = host.visibleFrame
        return CGRect(x: visible.minX, y: main.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
    }

    /// 应用可在常驻屏上直接新建窗口。打开主窗口时将这些标准窗口纳入同一套归属和恢复逻辑。
    /// 它们没有移入前的位置，送回时放在实体屏可见范围内。
    public func discoverDesktopWindows() {
        guard pending == 0, stages.contains(where: { !$0.temporary }),
              let main = NSScreen.screens.first, let hostArea else { return }
        let entries = Windows.visibleWindows()
        var changed = false
        // 应用也能自行移回实体屏。仅在窗口服务器和辅助功能都确认移出后解除归属，
        // 不让随后的一键分屏把已移走的窗口拉回来。最小化和暂时无响应的窗口仍保留。
        if !mac.leftButtonDown {
            let physical = NSScreen.screens.filter { !VirtualScreen.owns($0) }.map(\.frame)
            for stage in stages where !stage.temporary {
                let bounds = stage.display.bounds
                stage.placed.removeAll { p in
                    guard let seen = entries[p.id], !bounds.intersects(seen.frame),
                          let actual = AX.frame(p.window), !bounds.intersects(actual),
                          physical.contains(where: { $0.contains(CGPoint(x: actual.midX, y: main.frame.maxY - actual.midY)) }) else { return false }
                    changed = true
                    return true
                }
            }
        }
        let held = busyWindows
        for (id, entry) in entries where !held.contains(id) && !isGuest(id, entry.pid) {
            let center = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
            guard agentProcesses[entry.pid] == nil,
                  let stage = stages.first(where: { $0.standing && $0.area.contains(center) }),
                  mac.app(entry.pid)?.activationPolicy == .regular else { continue }
            let app = AXUIElementCreateApplication(entry.pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            guard let windows = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self),
                  let window = windows.first(where: { Windows.id(of: $0) == id }), Windows.isNormal(window),
                  let actual = AX.frame(window), stage.area.contains(CGPoint(x: actual.midX, y: actual.midY)) else { continue }
            let offset = CGFloat(stage.placed.count % 5) * 24
            let r = DesktopGeometry(hostArea.size).fit(CGRect(x: 30 + offset, y: 30 + offset, width: actual.width, height: actual.height),
                                                       fixed: !AX.settable(window, kAXSizeAttribute))
            stage.placed.append(Placed(window: window, id: id, original: r.offsetBy(dx: hostArea.minX, dy: hostArea.minY), minimizeAfter: false))
            changed = true
        }
        if changed {
            watchStandingWindows()
            onChange?()
        }
    }

    private func desktopWindows(_ stage: Stage, in area: CGRect) -> [DesktopWindow] {
        let windows = stage.placed.compactMap { p -> DesktopWindow? in
            guard let f = AX.frame(p.window) else { return nil }
            let pid = Windows.pid(of: p.window)
            let name = AX.title(p.window)
            return DesktopWindow(id: p.id, pid: pid, title: name.isEmpty ? (mac.app(pid)?.localizedName ?? "") : name,
                                 frame: f.offsetBy(dx: -area.minX, dy: -area.minY), resizable: AX.settable(p.window, kAXSizeAttribute))
        }
        if windows.count == stage.placed.count { stage.arranger.reconcile(windows) }
        return windows
    }

    /// 画面坐标与 previewSource 同源。命中测试按前后顺序，布局和悬停预览按移入顺序。
    public func layout(_ id: String) -> DesktopLayout? {
        guard let (stage, area) = try? desktop(id) else { return nil }
        let windows = desktopWindows(stage, in: area)
        let plan = windows.count == stage.placed.count ? stage.arranger.plan(windows, in: area.size) : nil
        // 至少有两扇窗口时才需要从 WindowServer 查询前后顺序。
        guard windows.count > 1 else {
            return DesktopLayout(area: area, windows: windows, temporary: stage.temporary, arrangement: plan)
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        var ranks: [Int: Int] = [:]
        for (rank, info) in list.enumerated() {
            if let id = info[kCGWindowNumber as String] as? Int { ranks[id] = rank }
        }
        let ordered = windows.sorted { (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max) }
        return DesktopLayout(area: area, windows: ordered, temporary: stage.temporary, arrangement: plan)
    }

    /// 连续拖动不排一串过期坐标。仅在串行队列空闲时同步写当前窗口，期间没有悬挂点。
    @discardableResult
    public func adjustWindow(_ window: Int, on id: String, to frame: CGRect? = nil, raise: Bool = false) -> Bool {
        guard pending == 0, let (stage, area) = try? desktop(id),
              let p = stage.placed.first(where: { $0.id == window }) else { return false }
        if raise {
            if AX.value(p.window, kAXMinimizedAttribute, as: Bool.self) == true {
                AX.set(p.window, kAXMinimizedAttribute, kCFBooleanFalse)
            }
            AXUIElementPerformAction(p.window, kAXRaiseAction as CFString)
            AX.set(p.window, kAXMainAttribute, kCFBooleanTrue)
        }
        if let frame {
            let r = DesktopGeometry(area.size).fit(frame, fixed: !AX.settable(p.window, kAXSizeAttribute))
            AX.setFrame(p.window, r.offsetBy(dx: area.minX, dy: area.minY))
        }
        return true
    }

    private func screen(_ id: String) throws -> Stage {
        guard let s = stages.first(where: { $0.id == id && $0.standing }) else {
            if stages.contains(where: { $0.id == id && $0.agent != nil && !$0.parked }) {
                throw OffstageError(L("虚拟屏 \(id) 正被一个任务占用。录它用 offstage desktop record，要放窗口请等任务结束",
                                      "Screen \(id) is in use by a task. Record it with offstage desktop record. To place windows, wait until the task ends"))
            }
            throw OffstageError(L("没有 id 为 \(id) 的虚拟屏（用 offstage screen list 看有哪些）", "No screen with id \(id) (run offstage screen list to see them)"))
        }
        return s
    }

    /// 窗口服务攒了多少端口（见 ServerPorts）
    public private(set) var ports = 0
    private var portsAsked = -TimeInterval.infinity, portsKnown = -TimeInterval.infinity
    private var portsReading: Task<Void, Never>?
    /// 十分钟最多读一次，没读到就一分钟后再试
    package func readPorts() {
        guard mac.uptime - portsAsked >= 600 else { return }
        portsAsked = mac.uptime
        portsReading = Task {
            guard let now = await mac.serverPorts() else { return portsAsked = mac.uptime - 540 }
            portsKnown = mac.uptime
            if now != ports { ports = now; onChange?() }
        }
    }
    /// 读一次约一秒。一小时内涨不了多少，用旧的数；刚打开或闲了很久，就等这一次读完
    func knowPorts() async {
        readPorts()
        if mac.uptime - portsKnown > 3600 { await portsReading?.value }
    }

    /// 系统配颜色快跟不上了。空屏照常留着给下一项用：多撤一块、多接一块，系统的活都只会更多
    public private(set) var strained = false
    /// 已经积压到桌面随时可能重启
    public private(set) var overloaded = false
    private var loadWatch: Task<Void, Never>?
    private func watchLoad() {
        guard loadWatch == nil else { return }
        loadWatch = Task { [weak self] in
            var last = await mac.displayLoad(), wasBusy = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                let load = await mac.displayLoad()
                guard let self else { return }
                // 接一块屏也要忙一下，连着两次都忙才算
                let busy = load.busy(since: last, seconds: 20), next = (busy && wasBusy || load.critical, load.critical)
                (last, wasBusy) = (load, busy)
                if next != (strained, overloaded) { (strained, overloaded) = next; onChange?() }
                if stages.isEmpty, !strained { loadWatch = nil; return }
            }
        }
    }

    /// 一次只接一块：后一个要等前一块接好，才算得准
    let room = Turn()

    /// 等系统空下来再接屏，一直忙就不接。要在 exclusive 外面等：里面等的话，别的任务也跟着停。
    /// 没有报错时，接完屏要 room.give()
    func makeRoom() async throws {
        await room.take()
        do { try await waitForRoom() } catch { room.give(); throw error }
    }

    /// 清的时候不能有屏正在接：还没上线的那块会被当成旧的
    package func clearOldDisplays() async -> Bool { (try? await exclusive(displays: true) { await mac.clearOldDisplays() }) ?? false }

    private func waitForRoom() async throws {
        // 旧屏的记录越多，系统给每块屏配颜色越慢
        if let old = await mac.oldDisplays(), old >= 10 { _ = await clearOldDisplays() }
        if await DisplayLoad.hasRoom(within: 0) { return }
        // 空着的先撤。屏少了，颜色服务才赶得上
        if stages.contains(where: \.parked) { try await exclusive(displays: true) { try await self.disconnect(self.stages.filter(\.parked)) } }
        guard await DisplayLoad.hasRoom() else {
            let why = DesktopError("DISPLAY_OVERLOAD")
            throw DesktopError(why.code, stages.isEmpty ? nil : why.localizedDescription + occupants)
        }
    }

    /// 拒绝接屏时说清现在的屏都给谁用着
    private var occupants: String {
        let list = stages.map { stage in
            if sessions.contains(where: { $0.stage === stage }) { return stage.temporary ? L("录制", "a recording") : L("\(stage.id) 正在录", "\(stage.id) being recorded") }
            if stage.agent != nil, !stage.parked { return L("\(stage.id) 任务在用", "\(stage.id) used by a task") }
            return stage.placed.isEmpty ? L("\(stage.id) 空着", "\(stage.id) free") : L("\(stage.id) 有 \(stage.placed.count) 扇窗", "\(stage.id) with windows: \(stage.placed.count)")
        }
        return L("现在连着：", " Connected now: ") + list.joined(separator: L("、", ", ")) + L("。", ".")
    }

    private func makeStage(width: Int, height: Int, temporary: Bool, isolatedTrial: Bool = false, agent: UUID? = nil) async throws -> Stage {
        let others = isolatedTrial ? DisplacedWindows([:]) : trackWindows()
        watchLoad()
        let size = CGSize(width: width, height: height), full = DisplayPreset.holding(size) ?? size
        // 屏比画面高出一条菜单栏，应用最大化时就正好是画面的大小。菜单栏多高要接上才量得到，所以记着上次的，这次更高就按新的重接。
        // 小于 800 × 600 的屏 macOS 不给 2 倍画面。再小（640 × 400 以下）就不当桌面用，
        // 还会记住这块屏的身份，下次在同一个位置接正常大小的也上不了线（2026-12-24 虚拟机实测）
        func connect() async throws -> any ConnectedDisplay {
            try await mac.connect(width: max(Int(full.width), 800), height: max(Int(full.height) + menuBar, 600), isolatedTrial: isolatedTrial, agent: agent != nil)
        }
        var display = try await connect()
        let bar = await display.menuBarHeight(), short = bar > CGFloat(menuBar)
        // 0 是设成了自动隐藏
        if bar > 0 { menuBar = Int(bar.rounded(.up)) }
        if short {
            display.remove()
            display = try await connect()
        }
        // 应用自己开的窗口，系统贴着虚拟屏朝主屏的那条边放。虚拟屏在主屏上方时画面要贴底，窗口才落在画面里
        let above = display.bounds.maxY <= CGDisplayBounds(CGMainDisplayID()).minY
        await restoreDisplacedWindows(others, new: display.bounds)
        guard !display.lost else { throw OffstageError(L("建虚拟显示器失败", "Could not create the virtual display")) }
        if !temporary { lastScreen += 1 }
        let stage = Stage(id: temporary ? "" : "s\(lastScreen)", display: display, bar: bar, atBottom: above, full: full, size: size, temporary: temporary)
        stage.agent = agent
        stages.append(stage)
        return stage
    }

    /// 接撤屏之前记下别的应用的窗口在哪，之后交给 restoreDisplacedWindows。
    private func trackWindows(except areas: [CGRect] = [], ids: Set<Int> = [], ending owner: UUID? = nil) -> DisplacedWindows {
        lateWatch?.cancel()
        let shown = Windows.visibleWindows().filter { id, window in
            // 任务认领了的应用，平时由 DesktopService 摆回去。锁屏时它也摆不了，先记下
            (isUsers(window.pid, ending: owner) || mac.locked) && !isGuest(id, window.pid) && !ids.contains(id) && !areas.contains { $0.intersects(window.frame) } &&
            mac.app(window.pid)?.activationPolicy == .regular
        }
        // 台前调度侧栏里的窗口、正在做动画的窗口，窗口服务器报的是缩略图的位置和大小。拿它当原位，用户这时切到那扇窗，
        // 窗口就真的变成那么小（2026-12-28 虚拟机复现）。只记应用自己也说在那儿的。
        var actual: [Int: CGRect] = [:]
        for pid in Set(shown.values.map(\.pid)) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            for window in AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self) ?? [] { actual[Windows.id(of: window)] = AX.frame(window) }
        }
        // 锁屏时应用不说
        let unchecked = mac.locked
        var windows = DisplacedWindows(unchecked ? shown : shown.filter { actual[$0.key] == $0.value.frame }, owner: owner)
        windows.unchecked = unchecked
        return windows
    }

    /// 锁屏时被系统搬到新屏上的窗口，和它们的原位。解锁后才搬得动，在那之前不算占着那块屏。
    /// 接上以前用过的屏，系统会把在那儿开过的应用的窗口带过去，用户自己开的也算（2026-12-30 虚拟机 26.6.2）
    private var guests: [Saved.Window] = []
    private var homecoming: Task<Void, Never>?
    /// 是不是 offstage run 开的，由 DesktopService 回答
    var belongsToTask: (pid_t) -> Bool = { _ in false }

    private func isGuest(_ id: Int, _ pid: pid_t) -> Bool {
        guests.contains { $0.id == id && $0.pid == pid && ProcessBirth(pid) == $0.birth }
    }

    private func keepGuests(_ windows: DisplacedWindows, on new: CGRect) async {
        // 屏上线后约 0.15 秒内搬完
        try? await Task.sleep(for: .milliseconds(500))
        let now = Windows.visibleWindows()
        let physical = VirtualScreen.origins().keys.filter { CGDisplayVendorNumber($0) != 0x7664 }.map { CGDisplayBounds($0) }
        for (id, old) in windows.original {
            // 台前调度侧栏里的窗口，大小是缩略图的
            guard let seen = now[id], seen.pid == old.pid, seen.frame.size == old.frame.size, new.intersects(seen.frame),
                  let birth = ProcessBirth(old.pid) else { continue }
            // 任务的窗口锁屏时会开在用户屏上，那不是它的原位
            if belongsToTask(old.pid), physical.contains(where: { $0.intersects(old.frame) }) { continue }
            guests.append(.init(id: id, pid: old.pid, birth: birth, original: old.frame, minimizeAfter: false))
        }
        sendGuestsHome()
    }

    private func sendGuestsHome() {
        guard !guests.isEmpty, homecoming == nil else { return }
        homecoming = Task { [weak self] in
            while true {
                while mac.locked { try? await Task.sleep(for: .milliseconds(200)) }
                guard let self else { return }
                let online = VirtualScreen.origins().keys.map { CGDisplayBounds($0) }
                guests.removeAll { guest in ProcessBirth(guest.pid) != guest.birth || !online.contains { $0.intersects(guest.original) } }
                let batch = guests
                guard !batch.isEmpty else { homecoming = nil; return }
                var windows = DisplacedWindows(Dictionary(batch.map { ($0.id, .init(pid: $0.pid, frame: $0.original)) }) { a, _ in a })
                for _ in 0..<30 where !windows.settled && !mac.locked {
                    moveBack(&windows, late: false, claimed: true)
                    try? await Task.sleep(for: .milliseconds(100))
                }
                // 又锁了屏的、应用没回话的，接着等。应用回话了还搬不动的就算了
                let locked = await screenJustLocked()
                guests.removeAll { batch.contains($0) && !(windows.away.contains($0.id) && (locked || !answers($0.pid))) }
                if !guests.isEmpty { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    private func answers(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return AX.value(app, kAXRoleAttribute, as: String.self) != nil
    }

    /// 没有窗口，等着搬走的不算，调度中心在每块屏上写的桌面名字也不算（27.2）
    func isClear(_ area: CGRect, in rows: [Int: Windows.VisibleWindow] = Windows.visibleWindows()) -> Bool {
        !rows.contains { area.intersects($0.value.frame) && !isGuest($0.key, $0.value.pid) && !Windows.isSystems($0.value.pid) }
    }

    private func isUsers(_ pid: pid_t, ending owner: UUID?) -> Bool {
        agentProcesses[pid].map { $0 == owner } ?? true
    }

    /// 系统会恢复上一次同一组显示器的布局，既可能把其他窗口带到新屏，也可能
    /// 把已归位的窗口在本机再次挪走。新屏先插在两块实体屏中间、再被挪开时，旁边那块屏上的窗口
    /// 还会被扔到主屏中央（2026-12-23 虚拟机实测，约四分之一）。只复原切换前后确实发生变化的同一扇普通窗口。
    /// 只查一次不够：应用平时过约 0.1 秒才动，用户按着鼠标时要等松手，比主屏高的窗口搬回去后要再设一次高度。
    private func restoreDisplacedWindows(_ windows: DisplacedWindows, new: CGRect? = nil) async {
        if mac.locked || windows.unchecked {
            if let new { await keepGuests(windows, on: new) }
            return
        }
        var windows = windows
        let end = ContinuousClock.now + .seconds(2)
        while !windows.settled, ContinuousClock.now < end {
            moveBack(&windows, late: false)
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !windows.isEmpty else { return }
        // 机器忙时有的应用过一秒多才动（同日实测最长 1.35 秒）。放到后台接着看，不让调用方等。
        lateWatch = Task { [weak self, windows] in
            var windows = windows
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                moveBack(&windows, late: true)
            }
        }
    }

    /// claimed：任务认领了的应用，它的窗口也搬
    private func moveBack(_ windows: inout DisplacedWindows, late: Bool, claimed: Bool = false) {
        guard var now = Windows.visibleWindowSnapshot() else { return }
        // 调用方已经拿到虚拟屏，这时到了屏上的窗口可能是它自己摆的
        if late { now = now.filter { window in !stages.contains { $0.display.bounds.intersects(window.value.frame) } } }
        func pressed() -> Bool { mac.leftButtonDown }
        let used = Duration.seconds(mac.secondsSince(late ? .leftMouseDown : .leftMouseDragged))
            < ContinuousClock.now - windows.start
        for (id, frame) in windows.check(now, pointer: used ? mac.pointer : nil) {
            // 逐扇再核对：查找要花时间，其间用户可能开始拖，窗口也可能又动了
            guard !pressed(), let seen = now[id], claimed || isUsers(seen.pid, ending: windows.owner) else { continue }
            let window: AXUIElement
            if claimed {
                // 对话框也算，Windows.find 只找普通窗口
                let app = AXUIElementCreateApplication(seen.pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                guard let all = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self) else { continue }
                guard let own = all.first(where: { Windows.id(of: $0) == id }) else { continue }
                window = own
            } else {
                guard let own = try? Windows.find(WindowQuery(id: id)) else { continue }
                window = own
            }
            guard AX.value(window, "AXFullScreen", as: Bool.self) != true,
                  let actual = AX.frame(window), actual == seen.frame, !pressed() else { continue }
            AX.setFrame(window, frame, sizeFirst: true)
            windows.attempted(id)
        }
    }

    /// 把窗口摆到虚拟屏上，返回它实际落下的位置（全局坐标）。固定大小的窗口保持原来的大小。
    private func put(_ window: AXUIElement, on stage: Stage, at cell: CGRect?, opened: Bool, original: CGRect? = nil) async throws -> CGRect {
        guard agentProcesses[Windows.pid(of: window)] == nil else { throw DesktopError("OCCUPIED") }
        let name = AX.title(window)
        let adding = !stage.placed.contains(where: { CFEqual($0.window, window) })
        if adding {
            if stages.contains(where: { $0.placed.contains { CFEqual($0.window, window) } }) {
                throw OffstageError(L("窗口「\(name)」已经在别的录制或虚拟屏上了", "Window “\(name)” is already in another recording or on another screen"))
            }
            let wasMinimized = AX.value(window, kAXMinimizedAttribute, as: Bool.self) == true
            if wasMinimized {
                // 收在程序坞里的窗口先放出来
                AX.set(window, kAXMinimizedAttribute, kCFBooleanFalse)
                _ = await waitUntil(3) { AX.value(window, kAXMinimizedAttribute, as: Bool.self) != true }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let original = original ?? AX.frame(window) else {
                throw OffstageError(L("读不到窗口「\(name)」的位置", "Could not read the position of window “\(name)”"))
            }
            if AX.value(window, "AXFullScreen", as: Bool.self) == true {
                AX.set(window, "AXFullScreen", kCFBooleanFalse)
                _ = await waitUntil(5) { AX.value(window, "AXFullScreen", as: Bool.self) != true }
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            stage.placed.append(Placed(window: window, id: Windows.id(of: window), original: original, minimizeAfter: opened || wasMinimized))
            if !stage.temporary { watchStandingWindows() }
            onChange?()
        }

        do {
            return try await position(window, on: stage, at: cell)
        } catch {
            if adding, let i = stage.placed.firstIndex(where: { CFEqual($0.window, window) }) {
                await restore(stage.placed.remove(at: i))
                onChange?()
            }
            throw error
        }
    }

    private func position(_ window: AXUIElement, on stage: Stage, at cell: CGRect?) async throws -> CGRect {
        var wanted = (cell ?? CGRect(origin: .zero, size: stage.area.size)).offsetBy(dx: stage.area.minX, dy: stage.area.minY)
        if !AX.settable(window, kAXSizeAttribute), let now = AX.frame(window) { wanted.size = now.size }
        let bounds = stage.display.bounds
        AX.setFrame(window, wanted)
        let landed = await waitUntil(3) { AX.frame(window).map { bounds.contains($0.origin) && $0.size == wanted.size } ?? false }
        // 有的应用要到了新屏幕上才肯变成这个大小，再设一次
        if !landed { AX.setFrame(window, wanted) }
        try? await Task.sleep(nanoseconds: 500_000_000)  // 等内容按新大小重排
        guard let frame = AX.frame(window), bounds.contains(frame.origin) else {
            let name = AX.title(window)
            throw OffstageError(L("窗口「\(name)」没能移到虚拟屏上", "Could not move window “\(name)” onto the virtual screen"))
        }
        return frame.intersection(bounds)
    }

    /// 用户现在能在桌面上直接关闭应用窗口。只有 AX 明确报告元素已失效才解除归属，
    /// 应用在忙、暂时不响应或最小化都要保留归位信息。
    private func watchStandingWindows() {
        guard windowWatch == nil else { return }
        windowWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                guard pending == 0 else { continue }
                var changed = false
                let standing = stages.filter { !$0.temporary }
                for stage in standing {
                    let count = stage.placed.count
                    func closed(_ p: Placed) -> Bool {
                        var role: CFTypeRef?
                        return AXUIElementCopyAttributeValue(p.window, kAXRoleAttribute as CFString, &role) == .invalidUIElement
                    }
                    // 锁屏时应用的窗口都读成无效，不是关了
                    if stage.placed.contains(where: closed), !(await screenJustLocked()) { stage.placed.removeAll(where: closed) }
                    await recognize(stage)
                    // 屏已经移除、留着备用，窗口这时才认回来
                    if stage.parked {
                        for p in stage.placed { await restore(p) }
                        if await cutOff(stage) {
                            // 又锁上了，放没放回说不准，下次再放
                            stage.missing += stage.placed.compactMap(Self.saved)
                        } else if stage.owing > 0 {
                            // 应用正忙时不算次数。它一直不回话，窗口也不会丢：屏留着，等它
                            let busy = evacuate(stage, patience: 0.25) || !stage.missing.isEmpty
                            stage.owing = busy ? stage.owing : isClear(stage.area) ? 0 : stage.owing - 1
                        }
                        stage.placed = []
                    }
                    if count != stage.placed.count { changed = true }
                }
                if changed { onChange?() }
                if standing.allSatisfy({ $0.placed.isEmpty && $0.missing.isEmpty && $0.owing == 0 }) { windowWatch = nil; return }
            }
        }
    }

    /// 用户锁了屏，窗口这时放不回去
    private func cutOff(_ stage: Stage) async -> Bool {
        if stage.placed.contains(where: { AX.frame($0.window) == nil }) { return await screenJustLocked() }
        return mac.locked
    }

    private func restore(_ p: Placed) async {
        _ = await waitUntil(6) { !StuckApps.contains(p.window) }
        guard AX.frame(p.window) != nil else { return }  // 窗口已经关了
        // 接撤屏后的巡视会把这次移动当成系统挪的，又搬回虚拟屏
        lateWatch?.cancel()
        AX.setFrame(p.window, p.original, sizeFirst: true)
        _ = await waitUntil(2) { AX.frame(p.window).map { p.original.contains($0.origin) || $0.equalTo(p.original) } ?? true }
        guard p.minimizeAfter else { return }
        // 刚挪完时偶尔不响应，确认收进去了再走
        for _ in 0..<3 where AX.value(p.window, kAXMinimizedAttribute, as: Bool.self) != true {
            try? await Task.sleep(nanoseconds: 300_000_000)
            AX.set(p.window, kAXMinimizedAttribute, kCFBooleanTrue)
            _ = await waitUntil(1) { AX.value(p.window, kAXMinimizedAttribute, as: Bool.self) == true }
        }
    }

    /// 应用自己开到这块屏上的窗口没有原位，挪到实体屏上，不然就留在看不见的地方了。
    /// 返回还有没有应用没回话
    @discardableResult
    private func evacuate(_ stage: Stage, patience: Float = 1) -> Bool {
        // 刚放回去的那几扇，窗口服务器报的可能还是旧位置
        let own = Set(stage.placed.map(\.id) + stage.missing.map(\.id))
        let left = Windows.visibleWindows().filter { !own.contains($0.key) && !isGuest($0.key, $0.value.pid) && stage.area.intersects($0.value.frame) }
        guard !left.isEmpty, let host = hostArea else { return false }
        lateWatch?.cancel()
        var busy = false
        for pid in Set(left.values.map(\.pid)) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, patience)
            // 辅助功能只列真正的窗口。标题栏按钮、提示和弹出层在窗口服务器里也各算一个，它们跟着窗口走
            let windows = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self)
            if windows == nil { busy = true }
            for window in windows ?? [] {
                guard let shown = left[Windows.id(of: window)]?.frame, let own = AX.frame(window) else { continue }
                // 台前调度侧栏里的窗口，窗口服务器报的是缩略图（见 trackWindows）
                let frame = shown.size == own.size ? shown : own
                AX.setFrame(window, StrayWindows.destination(for: frame, on: stage.area, in: host))
            }
        }
        return busy
    }

    /// 录完、或移除常驻屏。后面还接着别的屏时先不撤，当空屏留着，窗口照样放回原处。
    private func retire(_ stage: Stage, keep: Bool = false) async {
        guard keep || userAway || removable([stage]).isEmpty else { return await remove(stage) }
        await recognize(stage)
        if !mac.locked { for p in stage.placed { await restore(p) } }
        if await cutOff(stage) {
            // 解锁后才挪得动，到时认回来再放回去
            if !stage.placed.isEmpty || !stage.missing.isEmpty || !isClear(stage.area) { stage.owing = 10 }
            stage.missing += stage.placed.compactMap(Self.saved)
            watchStandingWindows()
        } else { evacuate(stage) }
        stage.placed = []
        if stage.temporary { lastScreen += 1 }
        stage.leave(as: stage.temporary ? "s\(lastScreen)" : stage.id, leaving: !keep)
        try? await stage.display.setBackdrop(nil)
        onChange?()
    }

    /// 窗口都放回原处，移除虚拟屏。
    private func remove(_ stage: Stage) async {
        await recognize(stage)
        let placed = stage.placed
        for p in placed { await restore(p) }
        let others = stage.display.isolatedTrial ? DisplacedWindows([:]) : trackWindows(ids: Set(placed.map(\.id)))
        stage.placed = []
        let displayID = stage.display.displayID
        stage.display.remove()
        stages.removeAll { $0 === stage }
        // 标题栏实拖后，macOS 拔屏时会重新应用松手处的位置，覆盖上面的归位。
        // 等拔屏完成，只校正仍由这块屏管理、且被系统再次挪动的普通窗口。
        _ = await waitUntil(2) {
            VirtualScreen.origins()[displayID] == nil && !NSScreen.screens.contains {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == displayID
            }
        }
        await restoreDisplacedWindows(others)
        for p in placed where !p.minimizeAfter {
            if let frame = AX.frame(p.window), frame != p.original { await restore(p) }
        }
    }

    /// 只按标题找时要把每个应用问一遍（本机约半秒），放到后台线程，别卡住界面
    private nonisolated static func find(_ q: WindowQuery) async throws -> AXUIElement { try Windows.find(q) }

    private func resolve(_ target: RecordTarget) async throws -> (window: AXUIElement, opened: Bool) {
        switch target {
        case .window(let q):
            let window = try await Self.find(q)
            guard agentProcesses[Windows.pid(of: window)] == nil else { throw DesktopError("OCCUPIED") }
            return (window, false)
        case .space(let name):
            guard agentProcesses.isEmpty else { throw DesktopError("OCCUPIED") }
            guard Ego.app() != nil else { throw OffstageError(L("ego lite 没在运行", "ego lite is not running")) }
            if let w = Ego.window(titled: name) { return (w, false) }
            return (try await Ego.reveal(space: name), true)
        case .spaceID(let id):
            guard agentProcesses.isEmpty else { throw DesktopError("OCCUPIED") }
            guard let s = try await Ego.spaces().first(where: { $0.id == id }) else {
                throw OffstageError(L("ego 里没有 id 为 \(id) 的空间", "ego has no space with id \(id)"))
            }
            return try await resolve(.space(s.name))
        case .screen:
            throw OffstageError(L("虚拟屏不能和窗口一起选", "A screen cannot be combined with windows"))
        }
    }

    private func filter(_ stage: Stage, pid: pid_t?) async throws -> (SCContentFilter, CGRect) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == stage.display.displayID }) else {
            throw OffstageError(L("录制接口里找不到虚拟屏", "ScreenCaptureKit does not list the virtual screen"))
        }
        guard let pid else { return (SCContentFilter(display: display, excludingWindows: []), stage.display.bounds) }
        guard let app = content.applications.first(where: { $0.processID == pid }) else {
            throw OffstageError(L("录制接口里找不到这个窗口的应用", "ScreenCaptureKit does not list this window's app"))
        }
        // 换过背景时把背景也录进去，窗口的圆角和没盖住的地方才有画面
        let cover = content.windows.filter { Int($0.windowID) == stage.display.backdropWindow }
        return (SCContentFilter(display: display, including: [app], exceptingWindows: cover), stage.display.bounds)
    }

    /// n 个窗口在画面里怎么排（相对画面左上角）：三个以内排一行，再多按方阵。
    public static func tile(_ n: Int, in size: CGSize) -> [CGRect] {
        DesktopArranger.cells(n, in: size)
    }

    public static func defaultOutput(in folder: URL, name: String) -> URL {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/:\\?*\"<>|\n")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let base = safe.isEmpty ? "Offstage" : String(safe.prefix(60))
        return folder.appendingPathComponent("\(base)-\(f.string(from: Date())).mp4")
    }
}

/// 录制回调可能来自任意线程，状态都在锁里改。
final class StreamDelegate: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var failure: Error?
    private(set) var streamStopped = false

    private func finish(_ e: Error?) {
        lock.lock()
        if let e, failure == nil { failure = e }
        finished = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }

    func waitFinished() async {
        // 兜底：系统 10 秒内既没报完成也没报失败，就不再等
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.finish(nil) }
        await withCheckedContinuation { c in
            lock.lock()
            if finished { lock.unlock(); c.resume() } else { waiter = c; lock.unlock() }
        }
    }

    func recordingOutputDidFinishRecording(_ r: SCRecordingOutput) { finish(nil) }
    func recordingOutput(_ r: SCRecordingOutput, didFailWithError e: Error) { finish(e) }
    func stream(_ s: SCStream, didStopWithError e: Error) {
        lock.lock()
        if failure == nil { failure = e }
        streamStopped = true
        lock.unlock()
    }
}
