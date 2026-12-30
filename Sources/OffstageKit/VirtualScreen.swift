import AppKit
import CoreGraphics

/// 重新打开 Offstage 后要靠它认回一块屏
struct HeldScreen: Codable, Equatable {
    let display: CGDirectDisplayID, number: Int, agent: Bool, isolatedTrial: Bool, backdrop: String?
}

/// 一块看不见的 Retina 虚拟显示器。屏在另一个进程手里（见 DisplayHolder），remove() 或 Offstage 正常退出时消失。
@MainActor
public final class VirtualScreen {
    public let displayID: CGDirectDisplayID
    /// 撤掉以后，或者持有它的进程没了，是 nil
    private var link: DisplayLink?
    /// 名字里的编号，同一种里取最小的空号
    private let number: Int
    private let agent: Bool
    let isolatedTrial: Bool
    private var cover: BackdropWindow?
    /// 这次启动后摆好过的组合。再接同一组，系统让每块屏一上线就在原位，不用再绕开别的屏
    private static var arranged: Set<[[UInt32]]> = []
    /// 上一次接上或撤掉虚拟屏的时刻
    private static var changed: ContinuousClock.Instant?

    /// width × height 是点；按 2 倍像素出画面。
    public convenience init(width w: Int, height h: Int) async throws {
        try await self.init(width: w, height: h, isolatedTrial: false)
    }

    init(width w: Int, height h: Int, isolatedTrial: Bool, agent: Bool = false) async throws {
        // 每接撤一次，所有应用都要适应约半秒。挨得太近会叠在一起，前台应用卡得更久（2026-12-22 宿主实测：
        // 相隔 0.6 秒最长卡 0.6–1.2 秒，相隔 1 秒卡 0.5–0.65 秒）。用户自己点的录制不等。
        if agent, let last = Self.changed { try await Task.sleep(until: last + .seconds(1)) }
        let before = Self.origins(), setup = before.keys.map { ($0, CGDisplayMirrorsDisplay($0), CGDisplayCopyDisplayMode($0)) }
        Self.remember()
        let number = (1...).first { n in !Self.live.allObjects.contains { $0.agent == agent && $0.number == n } }!
        self.number = number
        self.agent = agent
        self.isolatedTrial = isolatedTrial || agent
        if isolatedTrial && before.keys.contains(where: {
            CGDisplayVendorNumber($0) == 0x7664 && CGDisplayModelNumber($0) == 0x7265
        }) { throw OffstageError("Another Offstage display is in use") }
        let size = CGSize(width: w, height: h), layout = Self.layout(before)
        let spot = layout.spot(for: size, hot: DisplayLayout.hotCorners) ?? .zero
        // The OS can restore a user's hidden windows on a familiar display.
        // Never borrow the identity of a normal recording screen for an isolated test.
        // 0.9.0 以前用 0x5645 到 0x5648 开头，那些组合的摆法没有记下来，所以换了开头。
        // 用户的屏睡着时改不了排列，每试一次要等十几秒才报错（2026-12-30 虚拟机 26.6.2）。只接系统记得怎么摆的，一上线就在原位
        let asleep = displaysAsleep
        guard let serial = isolatedTrial ? 0x56445030 : Self.memory.serial(from: agent ? 0x56490000 : 0x564A0000, online: Self.named(),
                                                                           frame: CGRect(origin: spot, size: size), name: Self.name, known: asleep)
        else { throw Self.cannotArrange }
        let group = Self.group(before.keys, adding: [0x7664, serial, UInt32(w), UInt32(h)])
        let start = asleep || Self.arranged.contains(group) ? nil : layout.arrival(for: size, main: CGDisplayBounds(CGMainDisplayID()))
        let spec = DisplayHolder.Spec(
            name: agent ? "Offstage Agent \(number)" : (isolatedTrial ? "Offstage Test" : (number == 1 ? "Offstage" : "Offstage \(number)")),
            serial: serial, pixels: .init(width: max(w * 2, Int(start?.width ?? 0)), height: max(h * 2, Int(start?.height ?? 0))),
            // 按约 220 ppi 报物理尺寸，系统才会把它当 Retina 屏
            millimeters: CGSize(width: Double(w * 2) / 220 * 25.4, height: Double(h * 2) / 220 * 25.4))
        try PointerFence.start(required: self.isolatedTrial)
        Self.placing = true
        defer {
            Self.placing = false
            Self.displaysChanged()
        }
        let link = try await DisplayLink.open()
        guard let id = await link.ask(.make(spec))?.display else { throw OffstageError(L("建虚拟显示器失败", "Could not create the virtual display")) }
        func apply(_ sizes: [CGSize], retina: Bool) async -> Bool {
            await link.ask(.apply(id, sizes.map { .init(width: Int($0.width), height: Int($0.height)) }, retina: retina))?.ok == true
        }
        self.link = link
        displayID = id
        Self.live.add(self)
        Self.watchDisplays()
        Self.changed = .now
        let failed = OffstageError(L("虚拟显示器设置分辨率失败", "Could not set the virtual display's resolution"))
        guard await apply([start ?? size], retina: start == nil) else {
            remove()
            throw failed
        }
        Self.refreshFence()
        // 没上线的屏也报得出大小，不能拿大小判断
        guard await waitUntil(5, { CGDisplayIsOnline(id) != 0 && CGDisplayBounds(id).width > 0 }) else {
            remove()
            throw DesktopError("DISPLAY_BUDGET")
        }
        guard await Self.unmirror(id, setup) else {
            remove()
            throw DesktopError("DISPLAY_CHANGED")
        }
        if let start {
            // 等应用自己先收到新屏再改，不然改的时候堵着主线程，窗口服务等不到回话，整台机器跟着卡。
            _ = await waitUntil(1) { NSScreen.screens.contains { Self.id(of: $0) == id } }
            // 换成最终大小和挪到位是同一次改动，中间不经过别的位置。先别去掉上线时的大小，去掉了系统会马上自己换一个。
            guard await apply([size, start], retina: true), let mode = await Self.retinaMode(id, width: w, height: h, within: 3) else {
                remove()
                throw failed
            }
            await moveAside(restoring: before, size: size, mode: mode)
            _ = await waitUntil(3) { CGDisplayCopyDisplayMode(id)?.pixelWidth == w * 2 }
        } else if !asleep {
            await Self.ensureHiDPI(id, width: w, height: h)
            _ = await waitUntil(3) { CGDisplayCopyDisplayMode(id)?.pixelWidth == w * 2 }
            await moveAside(restoring: before, size: size)
        }
        if agent {
            let after = Self.origins()
            let screen = CGDisplayBounds(id)
            guard before.allSatisfy({ after[$0.key] == $0.value && !Self.adjoins(screen, CGDisplayBounds($0.key)) }) else {
                // macOS 记着这一组屏的另一种摆法，连用户主屏的分辨率也会改回去。记下来，下次换一个身份
                Self.remember()
                remove()
                throw asleep ? Self.cannotArrange : DesktopError("DISPLAY_CHANGED")
            }
        }
        Self.refreshFence()
        if self.isolatedTrial && !PointerFence.protects(id) {
            remove()
            throw DesktopError("POINTER_GUARD_UNAVAILABLE")
        }
        Self.arranged.insert(Self.group(Self.origins().keys))
        Self.remember()
    }

    private static var cannotArrange: DesktopError {
        DesktopError("DISPLAYS_ASLEEP", L("用户的屏幕睡着了，macOS 这时摆不好新的虚拟屏，所以没有接。用现成的空闲屏，或者等亮屏再试。",
                                          "The user's screens are asleep, and macOS cannot place another virtual display until they wake, so none was connected. Use a free one, or try again when the screens are awake."))
    }

    /// 上一次运行的 Offstage 接的屏，还在
    var lost: Bool { link.map { $0 !== DisplayLink.current } ?? false }

    init(_ held: HeldScreen, link: DisplayLink) {
        (displayID, number, agent, isolatedTrial) = (held.display, held.number, held.agent, held.isolatedTrial)
        self.link = link
        Self.live.add(self)
        Self.watchDisplays()
        Self.arranged.insert(Self.group(Self.origins().keys))
    }
    var held: HeldScreen { HeldScreen(display: displayID, number: number, agent: agent, isolatedTrial: isolatedTrial, backdrop: backdrop?.text) }

    // 屏幕上线、改排列时，窗口服务要等每个登记了显示器回调的应用回话，最多等 0.25 秒，其间整台机器收不到按键。
    // 在主线程上调用，主线程就卡在这里回不了话，等的正是自己（2026-12-22 宿主日志，每次接屏都超时）。
    private nonisolated static func configure(_ option: CGConfigureOption, _ change: @escaping @Sendable (CGDisplayConfigRef?) -> Void) async -> Bool {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                var cfg: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&cfg) == .success else { return done.resume(returning: false) }
                change(cfg)
                done.resume(returning: CGCompleteDisplayConfiguration(cfg, option) == .success)
            }
        }
    }

    /// 系统设置里选了「连接显示器时镜像」，或者这个组合上次就是镜像，系统会让用户的屏跟着新屏变，不会自己恢复
    /// （2026-12-29 虚拟机 27.2 实测）。把用户的屏放回接屏前的样子，包括用户自己设的镜像。永久记下，下次再接这个组合就不会镜像。
    /// 分辨率要一起放回，不然 26.6.2 会换成别的一档，组合也就对不上。
    private static func unmirror(_ id: CGDirectDisplayID, _ setup: [(CGDirectDisplayID, CGDirectDisplayID, CGDisplayMode?)]) async -> Bool {
        guard CGDisplayIsInMirrorSet(id) != 0 else { return true }
        nonisolated(unsafe) let setup = setup
        guard await configure(.permanently, { cfg in
            CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
            for (d, source, mode) in setup {
                CGConfigureDisplayMirrorOfDisplay(cfg, d, source)
                if let mode { CGConfigureDisplayWithDisplayMode(cfg, d, mode, nil) }
            }
        }) else { return false }
        return await waitUntil(3) { CGDisplayIsInMirrorSet(id) == 0 && setup.allSatisfy { CGDisplayMirrorsDisplay($0.0) == $0.1 } }
    }

    public nonisolated var bounds: CGRect { CGDisplayBounds(displayID) }

    deinit {
        // Library clients may release a display without explicitly calling remove().
        if let link {
            link.tell(.release(displayID))
            Task { @MainActor [displayID] in Self.leaving.insert(displayID); Self.refreshFence() }
        }
    }

    public var scale: Double {
        // 前面的屏撤掉、又接了新屏以后，CGDisplayCopyDisplayMode 可能一直返回空
        Double(NSScreen.screens.first { Self.id(of: $0) == displayID }?.backingScaleFactor ?? 1)
    }

    var backdrop: Backdrop? { cover?.backdrop }
    /// 背景那一层的窗口编号
    var backdropWindow: Int? { cover?.number }

    func setBackdrop(_ backdrop: Backdrop?) async throws {
        guard backdrop != self.backdrop else { return }
        var next: BackdropWindow?
        if let backdrop { next = try await BackdropWindow(backdrop, on: displayID) }
        cover?.close()
        cover = next
        // 等图片的时候屏已经撤了
        if link == nil { cover?.close(); cover = nil }
    }

    public func remove() {
        guard let link else { return }
        cover?.close()
        cover = nil
        link.tell(.release(displayID))
        self.link = nil
        Self.changed = .now
        Self.live.remove(self)
        Self.leaving.insert(displayID)
        Self.refreshFence()
    }

    static func refreshFence() {
        leaving.formIntersection(origins().keys)
        PointerFence.update(owned: leaving.union(live.allObjects.map(\.displayID)))
    }

    // MARK: 摆在哪
    //
    // 新显示器默认贴着主屏，原来在那儿的屏会被挤开。2026-12-12 本机的排列记录里，两台外接屏中间插进了虚拟屏，
    // 另一台被推远，只能穿过看不见的虚拟屏才过得去，指针会消失在里面。所以建好后把别的屏放回原位，
    // 虚拟屏挪到最靠外那块屏的一个角外面：只碰一个角、不共用边。挑哪个角、怎么不挤到别的屏见 DisplayLayout。

    private static let live = NSHashTable<VirtualScreen>.weakObjects()
    /// 撤了但系统还没拿走的屏，要零点几秒到两秒。这时放开，指针会进去
    private static var leaving: Set<CGDirectDisplayID> = []
    public static func owns(_ screen: NSScreen) -> Bool { live.allObjects.contains { $0.displayID == id(of: screen) } }
    static func id(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private static var watching = false
    /// 正在接一块新屏。它就位前可能贴着在用的屏，这时别去挪在用的
    private static var placing = false
    private static var settle: Task<Void, Never>?

    /// 在线显示器左上角的全局坐标
    static func origins() -> [CGDirectDisplayID: CGPoint] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(n)).map { ($0, CGDisplayBounds($0).origin) })
    }

    private static func layout(_ origins: [CGDirectDisplayID: CGPoint]) -> DisplayLayout {
        var layout = DisplayLayout(physical: [], virtual: [:])
        for (id, origin) in origins {
            let rect = CGRect(origin: origin, size: CGDisplayBounds(id).size)
            if CGDisplayVendorNumber(id) == 0x7664 { layout.virtual[id] = rect } else { layout.physical.append(rect) }
        }
        return layout
    }

    private static let memoryKey = "displays.memory"
    private static var memory = UserDefaults.standard.data(forKey: memoryKey).flatMap { try? JSONDecoder().decode(DisplayMemory.self, from: $0) } ?? DisplayMemory()
    private static func name(_ serial: UInt32) -> String { "offstage \(serial)" }
    /// 系统用 UUID 认屏
    private static func named() -> [String: CGRect] {
        Dictionary(origins().keys.map { id in
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            return (CGDisplayVendorNumber(id) == 0x7664 ? name(CGDisplaySerialNumber(id)) : uuid ?? "\(id)", CGDisplayBounds(id))
        }) { a, _ in a }
    }
    /// 有虚拟屏在时，记下现在的摆法
    private static func remember() {
        let old = memory, online = named()
        guard online.keys.contains(where: { $0.hasPrefix("offstage") }) else { return }
        memory.note(online)
        if memory != old, let data = try? JSONEncoder().encode(memory) { UserDefaults.standard.set(data, forKey: memoryKey) }
    }

    private static func group(_ ids: some Sequence<CGDirectDisplayID>, adding new: [UInt32]? = nil) -> [[UInt32]] {
        (ids.map { id in
            let size = CGDisplayBounds(id).size
            return [CGDisplayVendorNumber(id), CGDisplaySerialNumber(id), UInt32(size.width), UInt32(size.height)]
        } + (new.map { [$0] } ?? [])).sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// 重叠或共用一段边（只在角上碰不算）
    nonisolated static func adjoins(_ a: CGRect, _ b: CGRect) -> Bool {
        let w = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let h = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return (w >= 0 && h > 0) || (w > 0 && h >= 0)
    }

    /// 别的屏放到 others 记的位置，这块屏挪到它们外面。mode 不为 nil 时连分辨率一起换。
    private func moveAside(restoring others: [CGDirectDisplayID: CGPoint], size: CGSize, mode: CGDisplayMode? = nil) async {
        let online = Self.origins()
        // 用户的屏镜像着自己另一块屏的，跟着那块走，单独给它位置会把镜像拆掉
        let keep = others.filter { $0.key != displayID && online[$0.key] != nil && [kCGNullDirectDisplay, displayID].contains(CGDisplayMirrorsDisplay($0.key)) }
        guard let target = Self.layout(keep).spot(for: size, hot: DisplayLayout.hotCorners) else { return }
        if mode == nil, online[displayID] == target, keep.allSatisfy({ online[$0.key] == $0.value }) { return }
        let id = displayID
        // 系统按显示器组合记排列；记下这个摆法，下次建屏、插拔显示器时一开始就不挤
        guard await Self.configure(isolatedTrial ? .forSession : .permanently, { cfg in
            if let mode { CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil) }
            for (id, o) in keep { CGConfigureDisplayOrigin(cfg, id, Int32(o.x), Int32(o.y)) }
            CGConfigureDisplayOrigin(cfg, id, Int32(target.x), Int32(target.y))
        }) else { return }
        Self.refreshFence()
        _ = await waitUntil(3) { CGDisplayBounds(id).origin == target }
    }

    /// 虚拟屏在的时候插拔显示器、开合笔记本，系统会重新排，可能又把虚拟屏夹进去：排完再挪开
    private static func watchDisplays() {
        guard !watching else { return }
        watching = true
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { VirtualScreen.displaysChanged() } }
        }, nil)
    }

    private static func displaysChanged() {
        refreshFence()
        settle?.cancel()
        settle = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, !placing else { return }
            for s in live.allObjects where s.link != nil {
                let others = origins().filter { $0.key != s.displayID }
                let mine = s.bounds
                if others.contains(where: { adjoins(mine, CGRect(origin: $0.value, size: CGDisplayBounds($0.key).size)) }) {
                    await s.moveAside(restoring: others, size: mine.size)
                }
            }
            if !placing { remember() }
        }
    }

    /// 这块屏上菜单栏的高度。系统给每块屏幕都画菜单栏（「显示器具有单独的空间」开着，默认如此）时，顶上那一条放不了窗口。
    /// AppKit 要过一会儿才知道新屏幕，等不到就当没有菜单栏。
    public func menuBarHeight() async -> CGFloat {
        let id = displayID
        var inset: CGFloat = 0
        _ = await waitUntil(3) {
            guard let s = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id
            }) else { return false }
            inset = s.frame.maxY - s.visibleFrame.maxY
            return true
        }
        return inset
    }

    /// 这台 Mac 内建屏（笔记本屏幕）的大小，单位是点；没有内建屏时为 nil。
    /// 合盖时内建屏不在在线列表里，但 Apple 芯片上它的编号是 1，CGDisplayBounds 仍给出它的分辨率
    /// （2026-12-04 本机合盖实测：编号 1、内建、离线、1512×982）。
    public static func laptopSize() -> CGSize? {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        for id in ids + [1] where CGDisplayIsBuiltin(id) != 0 {
            let s = CGDisplayBounds(id).size
            if s.width >= 320, s.height >= 240 { return s }
        }
        return nil
    }

    /// 系统没自动选 2 倍模式时，手动切到「w×h 点、2w×2h 像素」那一档。
    static func ensureHiDPI(_ id: CGDirectDisplayID, width w: Int, height h: Int) async {
        if let m = CGDisplayCopyDisplayMode(id), m.width == w, m.pixelWidth == w * 2 { return }
        guard let m = await retinaMode(id, width: w, height: h) else { return }
        _ = await configure(.forSession) { CGConfigureDisplayWithDisplayMode($0, id, m, nil) }
    }

    // 读可选的分辨率要等窗口服务，和 configure 一样不能在主线程上等
    private nonisolated static func retinaMode(_ id: CGDirectDisplayID, width w: Int, height h: Int, within seconds: Double = 0) async -> CGDisplayMode? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let end = Date().addingTimeInterval(seconds)
                var found: CGDisplayMode?
                repeat {
                    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
                    let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
                    found = modes.first { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 }
                    if found == nil, Date() < end { usleep(50_000) }
                } while found == nil && Date() < end
                done.resume(returning: found)
            }
        }
    }
}
