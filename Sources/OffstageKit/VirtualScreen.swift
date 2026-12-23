import AppKit
import CoreGraphics
import CVirtualDisplay

/// 一块看不见的 Retina 虚拟显示器。remove() 或进程退出时消失。
@MainActor
public final class VirtualScreen {
    public let displayID: CGDirectDisplayID
    private var display: CGVirtualDisplay?
    private let serial: UInt32
    let isolatedTrial: Bool
    /// 在用的序列号。同时有几块虚拟屏时各用一个；用完还回来，只录一段时一直是 1，
    /// 系统按序列号记显示器排列，不会越记越多。
    private static var serials: Set<UInt32> = []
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
        let before = Self.origins()
        // The OS can restore a user's hidden windows on a familiar display.
        // Never borrow the identity of a normal recording screen for an isolated test.
        let serial: UInt32
        if agent {
            let used = Set(before.keys.map { CGDisplaySerialNumber($0) }).union(Self.serials)
            guard let free = (1...UInt32(DesktopBudget.slots)).lazy.map({ 0x56445030 + $0 }).first(where: { !used.contains($0) })
            else { throw DesktopError("DISPLAY_BUDGET") }
            serial = free
        } else {
            serial = isolatedTrial ? 0x56445030 : (UInt32(1)...).first { !Self.serials.contains($0) }!
        }
        self.isolatedTrial = isolatedTrial || agent
        if isolatedTrial && before.keys.contains(where: {
            CGDisplayVendorNumber($0) == 0x7664 && CGDisplayModelNumber($0) == 0x7265
        }) { throw OffstageError("Another Offstage display is in use") }
        let d = CGVirtualDisplayDescriptor()
        d.setDispatchQueue(DispatchQueue.main)
        d.name = agent ? "Offstage Agent \(serial - 0x56445030)" : (isolatedTrial ? "Offstage Test" : (serial == 1 ? "Offstage" : "Offstage \(serial)"))
        d.maxPixelsWide = UInt32(w * 2)
        d.maxPixelsHigh = UInt32(h * 2)
        // 按约 220 ppi 报物理尺寸，系统才会把它当 Retina 屏
        d.sizeInMillimeters = CGSize(width: Double(w * 2) / 220 * 25.4, height: Double(h * 2) / 220 * 25.4)
        d.vendorID = 0x7664
        d.productID = 0x7265
        d.serialNum = serial
        try PointerFence.start(required: self.isolatedTrial)
        var ready = false
        defer { if !ready { Self.refreshFence() } }
        guard let vd = CGVirtualDisplay(descriptor: d) else { throw OffstageError(L("建虚拟显示器失败", "Could not create the virtual display")) }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 1
        s.modes = [CGVirtualDisplayMode(width: UInt(w), height: UInt(h), refreshRate: 60)]
        let id = vd.displayID
        display = vd
        displayID = id
        self.serial = serial
        Self.serials.insert(serial)
        Self.live.add(self)
        Self.watchDisplays()
        Self.changed = .now
        guard await Self.apply(s, to: vd) else {
            remove()
            throw OffstageError(L("虚拟显示器设置分辨率失败", "Could not set the virtual display's resolution"))
        }
        Self.refreshFence()
        guard await waitUntil(5, { CGDisplayBounds(id).width > 0 }) else {
            remove()
            throw OffstageError(L("虚拟显示器没有上线", "The virtual display did not come online"))
        }
        await Self.ensureHiDPI(id, width: w, height: h)
        _ = await waitUntil(3) { CGDisplayCopyDisplayMode(id)?.pixelWidth == w * 2 }
        await moveAside(restoring: before)
        if agent {
            let after = Self.origins()
            let screen = CGDisplayBounds(id)
            guard before.allSatisfy({ after[$0.key] == $0.value && !Self.adjoins(screen, CGDisplayBounds($0.key)) }) else {
                remove()
                throw DesktopError("DISPLAY_CHANGED")
            }
        }
        Self.refreshFence()
        if self.isolatedTrial && !PointerFence.protects(id) {
            remove()
            throw DesktopError("POINTER_GUARD_UNAVAILABLE")
        }
        ready = true
    }

    // 屏幕上线、改排列时，窗口服务要等每个登记了显示器回调的应用回话，最多等 0.25 秒，其间整台机器收不到按键。
    // 在主线程上调用，主线程就卡在这里回不了话，等的正是自己（2026-12-22 宿主日志，每次接屏都超时）。
    private nonisolated static func apply(_ settings: CGVirtualDisplaySettings, to display: CGVirtualDisplay) async -> Bool {
        nonisolated(unsafe) let settings = settings, display = display
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: display.apply(settings)) }
        }
    }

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

    public nonisolated var bounds: CGRect { CGDisplayBounds(displayID) }

    deinit {
        // Library clients may release a display without explicitly calling remove().
        if display != nil {
            let abandoned = serial
            Task { @MainActor in
                if !Self.live.allObjects.contains(where: { $0.serial == abandoned }) {
                    Self.serials.remove(abandoned)
                }
                Self.refreshFence()
            }
        }
    }

    public var scale: Double {
        Double(CGDisplayCopyDisplayMode(displayID)?.pixelWidth ?? Int(bounds.width)) / bounds.width
    }

    public func remove() {
        guard display != nil else { return }
        display = nil
        Self.changed = .now
        Self.serials.remove(serial)
        Self.live.remove(self)
        Self.refreshFence()
    }

    static func refreshFence() {
        PointerFence.update(owned: Set(live.allObjects.map(\.displayID)))
    }

    // MARK: 摆在哪
    //
    // 新显示器默认接在主屏右边，原来在那儿的屏会被挤开。2026-12-12 本机的排列记录里，两台外接屏中间插进了虚拟屏，
    // 另一台被推远，只能穿过看不见的虚拟屏才过得去，指针会消失在里面。所以建好后把别的屏放回原位，
    // 虚拟屏挪到整个排列最右下那块屏的右下角外面：只碰一个角、不共用边。

    private static let live = NSHashTable<VirtualScreen>.weakObjects()
    public static func owns(_ screen: NSScreen) -> Bool {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return live.allObjects.contains { $0.displayID == id }
    }

    private static var watching = false
    private static var settle: Task<Void, Never>?

    /// 在线显示器左上角的全局坐标
    static func origins() -> [CGDirectDisplayID: CGPoint] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(n)).map { ($0, CGDisplayBounds($0).origin) })
    }

    /// 重叠或共用一段边（只在角上碰不算）
    nonisolated static func adjoins(_ a: CGRect, _ b: CGRect) -> Bool {
        let w = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let h = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return (w >= 0 && h > 0) || (w > 0 && h >= 0)
    }

    /// 别的屏放到 others 记的位置，这块屏挪到它们右下角外面
    private func moveAside(restoring others: [CGDirectDisplayID: CGPoint]) async {
        let online = Self.origins()
        let keep = others.filter { $0.key != displayID && online[$0.key] != nil }
        // x + y 最大的那块屏：它右下角外面碰不到别的屏（能碰到的屏 maxX + maxY 一定更大）
        guard let last = keep.map({ CGRect(origin: $0.value, size: CGDisplayBounds($0.key).size) })
            .max(by: { $0.maxX + $0.maxY < $1.maxX + $1.maxY }) else { return }
        let target = CGPoint(x: last.maxX, y: last.maxY)
        if online[displayID] == target && keep.allSatisfy({ online[$0.key] == $0.value }) { return }
        let id = displayID
        // 系统按显示器组合记排列；记下这个摆法，下次建屏、插拔显示器时一开始就不挤
        guard await Self.configure(isolatedTrial ? .forSession : .permanently, { cfg in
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
            guard !Task.isCancelled else { return }
            for s in live.allObjects where s.display != nil {
                let others = origins().filter { $0.key != s.displayID }
                let mine = s.bounds
                if others.contains(where: { adjoins(mine, CGRect(origin: $0.value, size: CGDisplayBounds($0.key).size)) }) {
                    await s.moveAside(restoring: others)
                }
            }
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
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        guard let m = modes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 }) else { return }
        _ = await configure(.forSession) { CGConfigureDisplayWithDisplayMode($0, id, m, nil) }
    }
}
