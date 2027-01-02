import AppKit
import ApplicationServices

/// 用到的系统私有接口都在运行时按名字找：哪天系统拿掉了，对应的功能退化（见各处的注释），App 不至于启动不了、连更新都收不到。
func symbol<T>(_ name: String, as _: T.Type) -> T? {
    // -2 是 RTLD_DEFAULT：在已经加载的系统库里找
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
}

/// 辅助功能里的窗口元素对应的系统窗口编号（CGWindowID）。
private let windowID = symbol("_AXUIElementGetWindow", as: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
/// 按「进程号 + 元素编号」直接造出一个辅助功能元素。
private let elementForToken = symbol("_AXUIElementCreateWithRemoteToken", as: (@convention(c) (CFData) -> Unmanaged<AXUIElement>?).self)
/// 窗口在哪些桌面（空间）上。
private let mainConnection = symbol("CGSMainConnectionID", as: (@convention(c) () -> Int32).self)
private let spacesForWindows = symbol("CGSCopySpacesForWindows", as: (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?).self)
/// 某块屏正显示着的桌面，和把一个进程指定到某个桌面。
private let currentSpace = symbol("SLSManagedDisplayGetCurrentSpace", as: (@convention(c) (Int32, CFString) -> UInt64).self)
private let assignProcess = symbol("SLSProcessAssignToSpace", as: (@convention(c) (Int32, pid_t, UInt64) -> Int32).self)

/// 一个可以录的窗口（offstage list 返回的一项）。
public struct WindowInfo: Codable, Hashable, Sendable, Identifiable {
    /// 系统窗口编号，offstage start --window-id 用它
    public let id: Int
    public let app: String
    public let bundleId: String?
    public let pid: Int32
    public let title: String
    /// 窗口大小（点），如 "1512x982"
    public let size: String
    public let minimized: Bool
    /// 不在现在看得见的桌面上（在别的桌面或全屏空间里）
    public let otherDesktop: Bool
}

/// 按什么找窗口：窗口编号最准；否则按应用（名字或 Bundle ID）、标题片段、进程号组合着找。
public struct WindowQuery: Sendable, Equatable {
    public var id: Int?
    public var app: String?
    public var title: String?
    public var pid: Int32?

    public init(id: Int? = nil, app: String? = nil, title: String? = nil, pid: Int32? = nil) {
        self.id = id
        self.app = app
        self.title = title
        self.pid = pid
    }

    public var isEmpty: Bool { id == nil && app == nil && title == nil && pid == nil }
}

/// 所有应用的窗口：列出来、按条件找。只读别的进程，可以在后台线程调。
public enum Windows {
    public static func id(of window: AXUIElement) -> Int {
        var id = 0
        _ = StuckApps.ask(window) {
            id = mac.number(of: window)
            return id == 0 ? .cannotComplete : .success
        }
        return id
    }
    static func number(of window: AXUIElement) -> Int {
        var id: CGWindowID = 0
        return windowID?(window, &id) == .success ? Int(id) : 0
    }

    /// Whether an element is in this window. A sheet, a popover and the content of an open panel have numbers of their own.
    static func belongs(_ element: AXUIElement, to number: Int) -> Bool {
        var next: AXUIElement? = element
        for _ in 0..<20 {
            guard let e = next else { return false }
            if id(of: e) == number { return true }
            next = AX.value(e, kAXParentAttribute)
        }
        return false
    }

    /// 窗口在某个桌面上：看得见的、收在程序坞里的、在别的桌面或全屏空间里的都是。
    /// 应用自己藏起来不显示的窗口不在任何桌面上（ego lite 给每个空间都留着这样一份，2026-12-06 实测）。
    static func onSomeDesktop(_ id: Int) -> Bool {
        // 7：当前的和别的桌面都算
        mac.spaces(7, of: id)?.isEmpty == false
    }

    /// 窗口在现在看得见的桌面上。私有接口没了就都当在。
    static func onCurrentDesktop(_ id: Int) -> Bool {
        guard mainConnection != nil, spacesForWindows != nil else { return true }
        // 5：只算各块屏幕上正显示着的桌面
        return mac.spaces(5, of: id)?.isEmpty == false
    }

    static func spaces(_ mask: Int32, of id: Int) -> [Int]? {
        guard let mainConnection, let spacesForWindows else { return nil }
        return spacesForWindows(mainConnection(), mask, [id] as CFArray)?.takeRetainedValue() as? [Int]
    }

    /// 和程序坞图标菜单里的「分配给」一样：这个进程之后新开的窗口直接出现在这块屏上，nil 取消。
    /// 只管这一个进程，不写用户的设置。进程还没连上窗口服务时不起作用，返回值也不说（2026-12-23 虚拟机 27.2 实测）。
    static func assign(_ pid: pid_t, to display: CGDirectDisplayID?) { mac.assign(pid, to: display) }
    static func assignSpace(_ pid: pid_t, of display: CGDirectDisplayID?) {
        guard let mainConnection, let assignProcess else { return }
        var space: UInt64 = 0
        if let display {
            guard let currentSpace, let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
                  let name = CFUUIDCreateString(nil, uuid) else { return }
            space = currentSpace(mainConnection(), name)
            guard space != 0 else { return }
        }
        _ = assignProcess(mainConnection(), pid, space)
    }

    public static func pid(of window: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)
        return pid
    }

    /// 普通窗口（不是面板、浮窗、对话框）。收进程序坞的原生窗口子角色会变成 AXDialog（2026-12-06 macOS 27.2 实测），也算。
    static func isNormal(_ window: AXUIElement) -> Bool {
        switch AX.value(window, kAXSubroleAttribute, as: String.self) {
        case kAXStandardWindowSubrole: true
        case kAXDialogSubrole: AX.value(window, kAXMinimizedAttribute, as: Bool.self) == true
        default: false
        }
    }

    /// 一个进程的普通窗口，包括收在程序坞里的、在别的桌面和全屏空间里的。
    static func standard(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        // 没响应的应用别拖住整张列表（默认要等 6 秒）
        AXUIElementSetMessagingTimeout(app, 1)
        var listed: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &listed) == .success else { return [] }
        var out = ((listed as? [AXUIElement]) ?? []).filter(isNormal)
        // 系统给的窗口列表只有当前桌面上的（2026-12-06 实测：全屏应用在前面时，桌面上的窗口一个都不列）。
        // 别的桌面上的按元素编号挨个试出来（AltTab 的做法）：元素编号随进程开过的窗口数增长，试到 1000；
        // 不存在的编号立刻返回，一个应用试一遍约 30 毫秒。这样会连应用藏起来的窗口一起试出来，只留在某个桌面上的。
        // 这两个私有接口缺了任何一个，就只有当前桌面上的窗口。
        guard let elementForToken, spacesForWindows != nil else { return out }
        var seen = Set(out.map { id(of: $0) })
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f_636f)) { Data($0) })
        for n: UInt64 in 0..<1000 {
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: n) { Data($0) })
            guard let e = elementForToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(e, 1)
            guard AX.role(e) == kAXWindowRole, isNormal(e) else { continue }
            let wid = id(of: e)
            if wid != 0, !seen.contains(wid), onSomeDesktop(wid) {
                seen.insert(wid)
                out.append(e)
            }
        }
        return out
    }

    static func info(_ window: AXUIElement, _ app: NSRunningApplication) -> WindowInfo? {
        let id = id(of: window)
        guard id != 0, let f = AX.frame(window) else { return nil }
        let minimized = AX.value(window, kAXMinimizedAttribute, as: Bool.self) == true
        return WindowInfo(id: id, app: app.localizedName ?? "", bundleId: app.bundleIdentifier, pid: app.processIdentifier,
                          title: AX.title(window), size: "\(Int(f.width))x\(Int(f.height))",
                          minimized: minimized, otherDesktop: !minimized && !onCurrentDesktop(id))
    }

    /// 有程序坞图标的应用，不含 Offstage 自己
    static func apps() -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return mac.apps.filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
    }

    struct VisibleWindow {
        let pid: pid_t
        let frame: CGRect
        var layer = 0
    }

    /// 只比对建屏前后仍在显示的应用窗口，不唤醒最小化和其他桌面的窗口。
    /// A modal dialog is above the normal layer while its app is active.
    static func visibleWindows(dialogs: Bool = false) -> [Int: VisibleWindow] {
        visibleWindowSnapshot(includingPanels: dialogs) ?? [:]
    }

    /// A reservation can only be reused after a successful window census.
    static func visibleWindowSnapshot(includingPanels: Bool = false) -> [Int: VisibleWindow]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]
        else { return nil }
        var out: [Int: VisibleWindow] = [:]
        for row in rows {
            guard includingPanels || row[kCGWindowLayer as String] as? Int == 0,
                  !includingPanels || (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid != ProcessInfo.processInfo.processIdentifier,
                  let id = row[kCGWindowNumber as String] as? Int, let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: data), !frame.isEmpty else { continue }
            out[id] = VisibleWindow(pid: pid, frame: frame, layer: row[kCGWindowLayer as String] as? Int ?? 0)
        }
        return out
    }

    public struct Surface: Sendable {
        public let id: Int
        public let pid: pid_t
        public let frame: CGRect
        public let layer: Int
    }

    public static func surface(_ id: Int) -> Surface? {
        // Unlike the window list, a description also covers windows that are not on screen.
        var number = UnsafeRawPointer(bitPattern: UInt(id))
        guard let list = CFArrayCreate(nil, &number, 1, nil), let row = (CGWindowListCreateDescriptionFromArray(list) as? [[String: Any]])?.first,
              let pid = row[kCGWindowOwnerPID as String] as? pid_t, let data = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: data) else { return nil }
        return Surface(id: id, pid: pid, frame: frame, layer: row[kCGWindowLayer as String] as? Int ?? 0)
    }

    /// Since macOS 26 a dialog shows as a second window around it, with room for its shadow. Only that one is on screen,
    /// while Accessibility and events only know the dialog itself (27.2, 2026-12-25). This finds the dialog of such a window.
    @MainActor static func content(of id: Int, _ row: VisibleWindow) -> Surface? {
        let now = mac.uptime
        var known = glass[id] ?? Glass()
        // While a window animates in, its frame does not fit yet. The list of all windows takes some 30 ms, so look a few times only.
        if known.number == nil, known.tries < 6, now - known.checked > 0.4 {
            known.checked = now
            known.tries += 1
            let rows = CGWindowListCopyWindowInfo([.optionAll], 0) as? [[String: Any]] ?? []
            for other in rows where other[kCGWindowOwnerPID as String] as? pid_t == row.pid && other[kCGWindowIsOnscreen as String] as? Bool != true {
                guard let data = other[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: data),
                      let number = other[kCGWindowNumber as String] as? Int, number != id, !frame.isEmpty,
                      frame.width < row.frame.width, frame.height < row.frame.height,
                      abs(frame.midX - row.frame.midX) <= 1, abs(frame.midY - row.frame.midY) <= 1 else { continue }
                known.number = number
            }
            if glass.count > 1000 { glass.removeAll() }
            glass[id] = known
        }
        guard let inner = known.number.flatMap(surface), inner.pid == row.pid else { return nil }
        return Surface(id: inner.id, pid: row.pid, frame: inner.frame, layer: row.layer)
    }
    private struct Glass {
        var number: Int?
        var checked: TimeInterval = 0
        var tries = 0
    }
    @MainActor private static var glass: [Int: Glass] = [:]

    /// A window in this list, or the dialog that the window `surface` shows.
    @MainActor static func shown(_ number: Int, as surface: Int?, in rows: [Int: VisibleWindow]) -> VisibleWindow? {
        guard let surface else { return rows[number] }
        guard let row = rows[surface], let inner = content(of: surface, row), inner.id == number else { return nil }
        return VisibleWindow(pid: row.pid, frame: inner.frame, layer: row.layer)
    }

    /// 真鼠标点在这里会落到哪扇窗，菜单、弹出层和对话框也算。坐标以主屏左上角为原点。
    @MainActor public static func at(_ p: CGPoint) -> Surface? {
        guard let top = NSScreen.screens.first?.frame.height else { return nil }
        let id = NSWindow.windowNumber(at: NSPoint(x: p.x, y: top - p.y), belowWindowWithWindowNumber: 0)
        guard id > 0, let found = surface(id) else { return nil }
        return content(of: id, VisibleWindow(pid: found.pid, frame: found.frame, layer: found.layer)) ?? found
    }

    /// 按键进应用的当前窗口，不看事件上写的窗口号（2026-12-24 虚拟机实测，写着虚拟屏那扇窗，⌘W 关掉的是主屏那扇）。
    /// 当前窗口不在这块屏上时返回 nil，不能发按键。应用不报当前窗口、但窗口全在这块屏上时返回 0。
    public static func typing(_ pid: pid_t, in area: CGRect) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        if let window = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self), let f = AX.frame(window) {
            return area.contains(CGPoint(x: f.midX, y: f.midY)) ? id(of: window) : nil
        }
        return visibleWindows().values.allSatisfy { $0.pid != pid || area.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) } ? 0 : nil
    }

    /// 应用里光标的位置（全局坐标）。不少应用不报
    public static func caret(_ pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let field = AX.value(app, kAXFocusedUIElementAttribute, as: AXUIElement.self),
              let range = AX.value(field, kAXSelectedTextRangeAttribute, as: AXValue.self) else { return nil }
        var found: CFTypeRef?, rect = CGRect.zero
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXBoundsForRangeParameterizedAttribute as CFString, range, &found) == .success,
              let found, CFGetTypeID(found) == AXValueGetTypeID(), AXValueGetValue(found as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
        return rect
    }

    /// Mission Control and Show Desktop move all windows, on virtual displays too. Meanwhile each display is covered by a window of the
    /// Dock, or since macOS 27 of WindowManager (26.6.2, 27.2).
    static func areSpread(on display: CGDirectDisplayID, _ rows: [Int: VisibleWindow]) -> Bool {
        let bounds = CGDisplayBounds(display)
        return rows.values.contains { [18, 19].contains($0.layer) && $0.frame == bounds && isSystems($0.pid) }
    }
    static func isSystems(_ pid: pid_t) -> Bool { ["com.apple.dock", "com.apple.WindowManager"].contains(mac.app(pid)?.bundleIdentifier ?? "") }

    static func isMenu(_ window: VisibleWindow) -> Bool { window.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) }

    /// Menus, popovers and other extra windows of the same app in front of the target.
    @MainActor static func popups(above target: DesktopTarget, bound: Set<Int>) -> [Int: VisibleWindow] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] else { return [:] }
        var out: [Int: VisibleWindow] = [:]
        let owners = [target.pid] + PanelService.processes
        for row in rows {
            guard let id = row[kCGWindowNumber as String] as? Int, id != target.surface ?? target.number else { break }
            guard let owner = row[kCGWindowOwnerPID as String] as? pid_t, owners.contains(owner), !bound.contains(id),
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0, let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: data), !frame.isEmpty, !SharingIndicator.fits(frame.size) else { continue }
            out[id] = VisibleWindow(pid: owner, frame: frame, layer: row[kCGWindowLayer as String] as? Int ?? 0)
        }
        return out
    }

    /// The frontmost window in this area that can be the active one. Menus, popovers and sheets are not in the app's own list.
    /// `current` was looked up before.
    @MainActor static func front(in area: CGRect, unless current: Int?, where owns: (pid_t) -> Bool) -> (id: Int, pid: pid_t)? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] else { return nil }
        for row in rows where row[kCGWindowLayer as String] as? Int == 0 {
            guard let id = row[kCGWindowNumber as String] as? Int, let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let data = row[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: data),
                  area.intersects(frame), !SharingIndicator.fits(frame.size), owns(pid) else { continue }
            let number = content(of: id, VisibleWindow(pid: pid, frame: frame, layer: 0))?.id ?? id
            if number == current { return (number, pid) }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            if AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self)?.contains(where: { self.id(of: $0) == number }) == true { return (number, pid) }
        }
        return nil
    }

    /// 所有应用的标准窗口：同一个应用的排在一起，屏幕上靠前的排前面，最小化的排最后。
    public static func list() -> [WindowInfo] {
        var out = apps().flatMap { app in standard(app.processIdentifier).compactMap { info($0, app) } }
        let onScreen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var rank: [Int: Int] = [:]
        for (i, w) in onScreen.enumerated() {
            if let n = w[kCGWindowNumber as String] as? Int { rank[n] = i }
        }
        func r(_ w: WindowInfo) -> Int { rank[w.id] ?? Int.max }
        var appRank: [Int32: Int] = [:]
        for w in out { appRank[w.pid] = min(appRank[w.pid] ?? Int.max, r(w)) }
        out.sort { a, b in
            guard a.pid == b.pid else {
                let (x, y) = (appRank[a.pid] ?? Int.max, appRank[b.pid] ?? Int.max)
                return x != y ? x < y : a.pid < b.pid
            }
            return r(a) < r(b)
        }
        return out
    }

    /// Ask the original application to close this exact window. No keystroke,
    /// process termination, or response to a document save sheet is involved.
    package static func closeWindow(_ item: WindowInfo) throws {
        guard AXIsProcessTrusted(), item.pid > 0, item.pid != getpid(),
              let app = mac.app(item.pid),
              app.bundleIdentifier == item.bundleId,
              let window = try? find(WindowQuery(id:item.id)),
              pid(of:window) == item.pid, id(of:window) == item.id else {
            throw OffstageError(L("窗口已变化，请刷新后重试。","The window changed. Refresh before retrying."))
        }
        guard let button: AXUIElement = AX.value(window,kAXCloseButtonAttribute),
              pid(of:button) == item.pid, AX.value(button,kAXEnabledAttribute,as:Bool.self) != false else {
            throw OffstageError(L("此窗口不支持关闭，请在原应用中处理。","This window cannot be closed here. Use the original app."))
        }
        AXUIElementSetMessagingTimeout(button,1)
        guard !app.isTerminated, id(of:window) == item.id, AX.press(button) else {
            throw OffstageError(L("请在原应用中确认窗口是否已关闭或需要存储。","Check the original app for a save request or a closed window."))
        }
    }

    /// 窗口服务器还认得它，不管它的应用这时答不答话。
    static func exists(_ id: Int) -> Bool {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [Any])?.isEmpty == false
    }

    /// 找到恰好一个窗口；没有或不止一个都报错（不止一个时列出候选，不替调用的人猜）。
    public static func find(_ q: WindowQuery) throws -> AXUIElement {
        guard !mac.locked else { throw DesktopError("SCREEN_LOCKED") }
        if let id = q.id {
            let owner = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]])?
                .first?[kCGWindowOwnerPID as String] as? pid_t
            guard let owner, owner != ProcessInfo.processInfo.processIdentifier,
                  let w = standard(owner).first(where: { self.id(of: $0) == id }) else {
                throw OffstageError(L("没有编号为 \(id) 的窗口（用 offstage list 看有哪些）", "No window with id \(id) (run offstage list to see them)"))
            }
            return w
        }
        var pool = apps()
        if let pid = q.pid {
            pool = pool.filter { $0.processIdentifier == pid }
            // 没有程序坞图标的进程不在 apps() 里，点名进程号时也认
            if pool.isEmpty, pid != ProcessInfo.processInfo.processIdentifier, let app = mac.app(pid) { pool = [app] }
        }
        if let name = q.app {
            let exact = pool.filter {
                $0.bundleIdentifier?.caseInsensitiveCompare(name) == .orderedSame || $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame
            }
            pool = exact.isEmpty ? pool.filter { $0.localizedName?.localizedCaseInsensitiveContains(name) == true } : exact
        }
        var found: [(WindowInfo, AXUIElement)] = []
        for app in pool {
            for w in standard(app.processIdentifier) {
                guard let i = info(w, app) else { continue }
                if let t = q.title, !i.title.localizedCaseInsensitiveContains(t) { continue }
                found.append((i, w))
            }
        }
        if found.count == 1 { return found[0].1 }
        if found.isEmpty {
            throw OffstageError(L("没有符合条件的窗口（用 offstage list 看有哪些）", "No window matches (run offstage list to see them)"))
        }
        let some = found.prefix(8).map { "\($0.0.id) \($0.0.app) “\($0.0.title)”" }.joined(separator: "; ")
        throw OffstageError(L("有 \(found.count) 个窗口符合，用 --window-id 指定一个：\(some)",
                           "\(found.count) windows match; pick one with --window-id: \(some)"))
    }
}
