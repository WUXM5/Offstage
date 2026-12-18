import AppKit
import ApplicationServices

/// ego 的任务空间（ego-browser 的 listTaskSpaces() 返回的一项）。
public struct EgoSpace: Codable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let createdBy: String?
    public let ownership: String?
}

/// 找 ego lite 的窗口；把藏着的 agent 空间开成独立窗口。
@MainActor
public enum Ego {
    /// 按 App 名找 ego lite（显示名「ego lite」，包名「ego lite.app」）
    public static func app() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.localizedName == "ego lite" || $0.bundleURL?.lastPathComponent == "ego lite.app"
        }
    }

    static func appElement() -> AXUIElement? {
        app().map { AXUIElementCreateApplication($0.processIdentifier) }
    }

    /// 屏幕上的 ego 普通窗口。没人看的 agent 空间是藏着的，不在这里面。
    public static func windows() -> [AXUIElement] {
        guard let ae = appElement() else { return [] }
        return (AX.value(ae, kAXWindowsAttribute, as: [AXUIElement].self) ?? []).filter {
            AX.value($0, kAXSubroleAttribute, as: String.self) == (kAXStandardWindowSubrole as String)
        }
    }

    public static func window(titled name: String) -> AXUIElement? {
        windows().first { AX.title($0) == name }
    }

    // MARK: 任务空间列表（经 ego-browser 命令行）

    static func egoCLI() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/.local/bin/ego-browser",
            "\(home)/.local/share/ego/active_version_dir/Helpers/ego-browser",
            "/opt/homebrew/bin/ego-browser",
            "/usr/local/bin/ego-browser",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func spaces() async throws -> [EgoSpace] {
        guard let cli = egoCLI() else { throw OffstageError(L("找不到 ego-browser 命令行（装 ego lite 时会装到 ~/.local/bin）", "Could not find the ego-browser command (ego lite installs it in ~/.local/bin)")) }
        let (out, err) = try await run(cli, ["nodejs", "-e", "console.log(JSON.stringify(await listTaskSpaces()))"], timeout: 20)
        // 结果有时在 stdout、有时在 stderr（从 App 里调时在 stderr），两个都看
        guard let line = (out + "\n" + err).split(separator: "\n").last(where: { $0.hasPrefix("[") }) else {
            let tail = (out + err).trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)
            throw OffstageError(L("读不到 ego 的空间列表：\(tail)", "Could not read ego's space list: \(tail)"))
        }
        return try JSONDecoder().decode([EgoSpace].self, from: Data(line.utf8))
    }

    static func run(_ path: String, _ args: [String], timeout: Double) async throws -> (String, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        if p.isRunning { p.terminate(); throw OffstageError(L("ego-browser 超过 \(Int(timeout)) 秒没返回", "ego-browser did not return within \(Int(timeout)) s")) }
        return (String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    // MARK: 打开藏着的 agent 空间

    /// 窗口右上角那个打开空间总览的按钮（标题是「Open Space (⌥S)」，各语言都带 ⌥S）。
    static func overviewButton(in window: AXUIElement) -> AXUIElement? {
        AX.first(in: window) { AX.role($0) == "AXButton" && AX.title($0).contains("⌥S") }
    }

    static func labels(_ name: String, in window: AXUIElement) -> [AXUIElement] {
        AX.all(in: window) { AX.role($0) == "AXStaticText" && AX.text($0) == name }
    }

    /// 总览里的卡片（大按钮）。总览关着时没有。
    static func cards(in window: AXUIElement) -> [CGRect] {
        AX.all(in: window) { e in
            guard AX.role(e) == "AXButton", let f = AX.frame(e) else { return false }
            return f.width > 100 && f.height > 60
        }.compactMap { AX.frame($0) }
    }

    static func overviewOpen(_ window: AXUIElement) -> Bool { !cards(in: window).isEmpty }

    /// 这个空间的卡片：名字正上方的大按钮。同名的文字不止一处（藏着的 agent 空间自己的控制条里也有），
    /// 逐个看哪个正上方有卡片。
    static func cardElement(_ name: String, in window: AXUIElement) -> AXUIElement? {
        let cards = AX.all(in: window) { e in
            guard AX.role(e) == "AXButton", let f = AX.frame(e) else { return false }
            return f.width > 100 && f.height > 60
        }
        for l in labels(name, in: window) {
            guard let lf = AX.frame(l) else { continue }
            if let c = cards.first(where: { c in
                guard let f = AX.frame(c) else { return false }
                let gap = lf.minY - f.maxY
                return gap > -4 && gap < 40 && f.minX <= lf.minX + 2 && f.maxX >= lf.maxX - 2
            }) { return c }
        }
        return nil
    }

    /// 合成的指针事件只发给 ego 进程、指定落在哪个窗口：系统指针不动（12-04 用户：指针被挪走有点干扰）。
    /// 每个合成事件都清掉修饰键，免得继承当前按着的键。
    static func post(_ e: CGEvent, to pid: pid_t, window: Int) {
        e.flags = []
        e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
        e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
        e.postToPid(pid)
    }

    /// 真的挪系统指针。每个合成事件都清掉修饰键，免得继承当前按着的键。
    static func moveMouse(to p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
        e.flags = []
        e.post(tap: .cghidEventTap)
    }

    /// 悬停到 p：先落在旁边一点再到 p，保证 ego 看到一次移动；连着发会被合并，中间隔一下
    static func hover(_ p: CGPoint, pid: pid_t, window: Int) async {
        for dx in [-6.0, 0.0] {
            guard let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: CGPoint(x: p.x + dx, y: p.y), mouseButton: .left) else { continue }
            post(e, to: pid, window: window)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// 把应用切到前台。Offstage 是后台的菜单栏应用，它调 activate() 时系统可能不理（macOS 14 起激活是协作式的），
    /// 再用辅助功能把它设成最前面的应用。
    static func bringToFront(_ app: NSRunningApplication) {
        app.activate()
        AX.set(AXUIElementCreateApplication(app.processIdentifier), kAXFrontmostAttribute, kCFBooleanTrue)
    }

    /// 窗口在 WindowServer 里的编号：按进程和位置大小对上
    static func windowNumber(_ frame: CGRect, pid: pid_t) -> Int {
        let list = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if abs((b["X"] ?? 0) - frame.minX) < 2, abs((b["Y"] ?? 0) - frame.minY) < 2,
               abs((b["Width"] ?? 0) - frame.width) < 2, abs((b["Height"] ?? 0) - frame.height) < 2 {
                return w[kCGWindowNumber as String] as? Int ?? 0
            }
        }
        return 0
    }

    /// 把没人在看的 agent 空间开成独立窗口，返回这个窗口。
    /// 做法和人手动一样：在一个 ego 窗口里打开空间总览 → 悬停到这个空间的卡片上 →
    /// 点卡片右上角的「Open Space in new window」→ 关掉总览。ego 是前台应用、真实指针也在它窗口上时才认悬停
    /// （12-04 虚拟机实测）：所以要把它切到前面一下，完了切回去；指针本来就在 ego 窗口上时悬停只发给 ego、指针不动，
    /// 不在时把指针挪到卡片上，按下按钮马上放回。
    public static func reveal(space name: String) async throws -> AXUIElement {
        if let w = window(titled: name) { return w }
        guard let ae = appElement() else { throw OffstageError(L("ego lite 没在运行", "ego lite is not running")) }

        // ego 只在真实指针停在它的窗口上时才认悬停（12-04 虚拟机实测）。你的指针正好停在某个 ego 窗口上，
        // 就用那个窗口：悬停只发给 ego，指针不用动。最小化的窗口不算。
        // agent 正在控制的空间窗口不响应用户的悬停（12-04 虚拟机实测），尽量用用户自己的窗口；
        // agent 空间的窗口标题就是空间名。
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let agentNames = Set(((try? await spaces()) ?? []).filter { $0.ownership == "agent" }.map(\.name))
        func pickHost() -> AXUIElement? {
            let hosts = windows().filter {
                AX.value($0, kAXMinimizedAttribute, as: Bool.self) != true && overviewButton(in: $0) != nil
            }
            let own = hosts.filter { !agentNames.contains(AX.title($0)) }
            let underPointer = { (w: AXUIElement) in AX.frame(w)?.contains(pointer) == true }
            return own.first(where: underPointer) ?? own.first ?? hosts.first(where: underPointer) ?? hosts.first
        }
        var host = pickHost()
        if host == nil {
            // Chromium 默认不暴露原生界面的无障碍树，要先打开
            AX.set(ae, "AXManualAccessibility", kCFBooleanTrue)
            _ = await waitUntil(2) { host = pickHost(); return host != nil }
        }
        guard let host, let toggle = overviewButton(in: host) else {
            throw OffstageError(L("屏幕上要有一个 ego 窗口，才能打开空间总览", "An ego window must be on screen to open the Spaces overview"))
        }

        let previous = NSWorkspace.shared.frontmostApplication
        defer {
            if let previous, previous.processIdentifier != app()?.processIdentifier { bringToFront(previous) }
        }

        // ego 不在前台时不认悬停，先把它和这个窗口提到最前，等它真的到前台
        if let ego = app() {
            bringToFront(ego)
            AXUIElementPerformAction(host, kAXRaiseAction as CFString)
            _ = await waitUntil(1) { NSWorkspace.shared.frontmostApplication?.processIdentifier == ego.processIdentifier }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)

        // 用户可能自己开着总览：开着就直接用、用完不关；关着才打开、用完关上。
        // （按钮是开关，总览开着时再按一下就关了，读到的还是关之前的卡片，悬停落空。12-04 本机实际出过）
        let wasOpen = overviewOpen(host)
        if !wasOpen { AX.press(toggle) }
        func closeOverview() { if !wasOpen, overviewOpen(host) { AX.press(toggle) } }

        // 总览打开时有动画，位置稳定前多找几次
        let notFound = OffstageError(L("ego 的空间总览里找不到「\(name)」的卡片", "Could not find the card for “\(name)” in ego's Spaces overview"))
        guard await waitUntil(3, { cardElement(name, in: host) != nil }) else {
            closeOverview()
            throw notFound
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        // 悬停按钮和卡片挂在同一个父节点下。读整个窗口的无障碍树很慢（空间多时上百个节点，
        // 虚拟机里一遍 6 秒多，12-04 实测），之后只读卡片和这个父节点
        guard let el = cardElement(name, in: host), var cf = AX.frame(el),
              let container = AX.value(el, kAXParentAttribute, as: AXUIElement.self) else {
            closeOverview()
            throw notFound
        }

        // 空间多时卡片排在总览下面，看不见就悬停不到：把焦点放到卡片上，ego 会把它滚进来。
        // （只发给 ego 的滚轮事件它不认，滚动区域也没有辅助功能动作，12-04 虚拟机实测）
        let hostFrame = AX.frame(host) ?? cf
        let pid = app()?.processIdentifier ?? 0
        let wn = windowNumber(hostFrame, pid: pid)
        let top = hostFrame.minY + 60, bottom = hostFrame.maxY - 12
        if cf.minY < top || cf.minY + 70 > bottom {
            AX.set(el, kAXFocusedAttribute, kCFBooleanTrue)
            _ = await waitUntil(1) {
                if let f = AX.frame(el) { cf = f }
                return cf.minY >= top && cf.minY + 70 <= bottom
            }
        }

        // 悬停在卡片上部：按钮在顶上一排，卡片在下一排时下半截可能出了窗口
        let hoverY = max(cf.minY + 12, min(cf.minY + 60, bottom))
        let target = CGPoint(x: cf.midX, y: hoverY)
        // 指针不在宿主窗口上时只能真的挪过去，按下按钮就放回去
        var moved = !hostFrame.contains(pointer)
        if moved { moveMouse(to: target) } else { await hover(target, pid: pid, window: wn) }
        // 悬停后卡片顶上一排出现：固定、在新窗口打开、关闭
        func openInNewWindow() -> AXUIElement? {
            let row = AX.children(container).filter { e in
                guard AX.role(e) == "AXButton", let f = AX.frame(e) else { return false }
                return cf.contains(f) && f.width < 64 && f.minY < cf.minY + 40
            }.sorted { (AX.frame($0)?.minX ?? 0) < (AX.frame($1)?.minX ?? 0) }
            guard row.count >= 2 else { return nil }
            return row.first { AX.title($0).localizedCaseInsensitiveContains("new window") } ?? row[row.count - 2]
        }
        var openButton: AXUIElement?
        for attempt in 0..<2 {
            // 只发给 ego 的悬停没生效（比如指针那里盖着别的浮窗），第二次真的挪过去
            if attempt > 0 { moved = true; moveMouse(to: target) }
            _ = await waitUntil(1.2) { openButton = openInNewWindow(); return openButton != nil }
            if openButton != nil { break }
        }
        guard let openButton else {
            if moved { moveMouse(to: pointer) }
            closeOverview()
            throw OffstageError(L("「\(name)」的卡片上没出现「在新窗口打开」按钮", "The “Open Space in new window” button did not appear on the card for “\(name)”"))
        }

        AX.press(openButton)
        if moved { moveMouse(to: pointer) }
        var revealed: AXUIElement?
        _ = await waitUntil(8) { revealed = window(titled: name); return revealed != nil }
        closeOverview()  // 原窗口里的总览是我们打开的就关上
        guard let revealed else { throw OffstageError(L("「\(name)」没能开成独立窗口", "Could not open “\(name)” in its own window")) }
        return revealed
    }
}
