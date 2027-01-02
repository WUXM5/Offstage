import Foundation
import CryptoKit

package typealias DesktopFields = [String: DesktopValue]

/// The same value space is used for the local protocol, CLI and stdio adapter.
package enum DesktopValue: Equatable, Codable, Sendable, ExpressibleByStringLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    case string(String), number(Double), bool(Bool), object(DesktopFields), array([DesktopValue]), null
    package init(stringLiteral value: String) { self = .string(value) }
    package init(booleanLiteral value: Bool) { self = .bool(value) }
    package init(integerLiteral value: Int) { self = .number(Double(value)) }
    package static func int<T: BinaryInteger>(_ n: T) -> Self { .number(Double(n)) }
    package var text: String? { if case .string(let s) = self { return s }; return nil }
    package var double: Double? { if case .number(let n) = self { return n }; return nil }
    package var integer: Int? { double.flatMap(Int.init(exactly:)) }
    package var fields: DesktopFields? { if case .object(let o) = self { return o }; return nil }
    package var items: [Self]? { if case .array(let a) = self { return a }; return nil }
    package init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let list = try? c.decode([Self].self) { self = .array(list) }
        else { self = .object(try c.decode(DesktopFields.self)) }
    }
    package func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

package struct DesktopRequest: Codable, Sendable {
    package static let maximumReservationTargets = 16
    package var version: Int = 1
    package var op: String
    package var session: String?
    package var credential: String?
    package var generation: Int?
    package var request: String
    package var deadline: Double
    package var args: DesktopFields
    package init(_ op: String, session: String? = nil, credential: String? = nil, generation: Int? = nil,
                 request: String = UUID().uuidString, deadline: Double = Date().timeIntervalSince1970 + 30,
                 args: DesktopFields = [:]) {
        self.op = op
        self.session = session
        self.credential = credential
        self.generation = generation
        self.request = request
        self.deadline = deadline
        self.args = args
    }

    package func validate(now: Double) throws {
        guard version == 1, Self.identifier(request), op.utf8.count < 60,
              args.count <= 32, session.map({ UUID(uuidString: $0) != nil }) ?? true else { throw DesktopError("INVALID_REQUEST") }
        guard deadline.isFinite, deadline > now, deadline <= now + 300 else { throw DesktopError("DEADLINE") }
        guard let allowed = Self.arguments[op] else { throw DesktopError("INVALID_OPERATION") }
        guard args.keys.allSatisfy(allowed.contains) else { throw DesktopError("INVALID_ARGUMENT") }
        if op != "reserve", args["run"] != true, args["app"]?.items != nil || args["executable"]?.items != nil {
            throw DesktopError("INVALID_SCOPE")
        }
        if ["move","click","drag","down","up","scroll"].contains(op) {
            guard (args["x"] == nil) == (args["y"] == nil), args["capture"] == nil || args["x"] != nil
            else { throw DesktopError("INVALID_POINT") }
        }
    }

    // Prevent misspelled flags from turning an explicit click into a click at the previous pointer.
    package static let arguments: [String: Set<String>] = [
        "preflight":["app","adapter"],
        "open":["task","window","app","executable","run","active","inside","screen","follow","title","strict","width","height","ttl","adapter"],
        "reserve":["task","executable","app","width","height","ttl","idle","ifIdle"],
        "acquire":["task","executable","app","follow"], "keep-alive":["idle"],
        "status":[],"position":[],"list":[],"recovery":[],"recover":["acknowledge"],"keep":["movie"],"action":["id"],
        "launch":["url","x","y","width","height","arg","env"],"new-window":["url","x","y","width","height"],
        "bind":[],"attach":["pid","window","wait"],"detach":[],"prepare-exit":[],"progress":["completed","total"],"heartbeat":[],"close":["ifIdle"],
        "suspend-window":["target"],"rebind":["window","previous"],
        "windows":[],"pause":[],"resume":[],"take-over":[],"give-back":[],
        "begin-action":["target","mayHide"],"end-action":["id","failed"],
        "move":["target","x","y","capture"],"relative":["target","x","y"],
        "activate":["target"],"deactivate":["target"],
        "down":["target","x","y","capture","button","count","modifiers"],"up":["target","x","y","capture","modifiers"],
        "click":["target","x","y","capture","button","count","modifiers"],
        "drag":["target","x","y","capture","toX","toY","steps","button","modifiers"],
        "scroll":["target","dx","dy","x","y","capture","modifiers","phase","momentum"],
        "key":["target","code","modifiers"],"key-down":["target","code","modifiers"],"key-up":["target","code","modifiers"],"text":["target","text"],
        "press":["target","control"],"set-value":["target","control","text"],
        "controls":["target","menuBar"],"capabilities":["target"],"verify":["id","target","control","expected","focused"],
        "capture":["target","save","popups"],"subscribe":["target","cursor","fps"],"record":["target","cursor","fps"],
        "unsubscribe":[],"stop-recording":[],"frame":["target","after"]
    ]

    package static func identifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 100 && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0)
        }
    }

    func fingerprint() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(DesktopValue.object(["op": .string(op), "args": .object(args)]))))
    }
}

package struct DesktopError: LocalizedError, Equatable {
    package let code: String
    /// What to say when the code alone does not tell enough.
    private let text: String?
    package init(_ code: String, _ text: String? = nil) { self.code = code; self.text = text }
    package static func == (a: Self, b: Self) -> Bool { a.code == b.code }
    package var errorDescription: String? {
        if let text { return text }
        switch code {
        case "NOT_AUTHORIZED": return L("会话凭证无效或缺失。", "The session credential is missing or invalid.")
        case "UNSAFE_DIALOG": return L("应用弹出了对话框，要由用户处理。已暂停。", "The app opened a dialog that the user has to answer. Control is paused.")
        case "PLACEMENT_FAILED": return L("这扇窗一直在移动或变大小，没法确定位置。等它停下来再试。", "This window keeps moving or resizing. Try again when it has settled.")
        case "PERMISSION_REQUIRED": return L("请先确认屏幕录制和辅助功能权限。", "Check Screen Recording and Accessibility permissions first.")
        case "POINTER_GUARD_UNAVAILABLE": return L("无法阻止鼠标进入虚拟屏，请检查辅助功能权限并重新开启任务。", "Cannot protect the virtual display from the system pointer. Check Accessibility access and reopen the task.")
        case "USER_ACTIVE": return L("用户最近在使用键鼠，未更改常驻屏。请等用户空闲后重试。", "Recent input detected. The reservation is unchanged. Retry when the user is idle.")
        case "OCCUPIED": return L("屏幕、进程或控制权已被占用。", "The display, process or controller is already in use.")
        case "CONTROL_REVOKED": return L("控制权已变化，请重新读取会话状态。", "Control changed. Refresh the session state.")
        case "STALE_CAPTURE", "STALE_TARGET": return L("目标或画面已失效，请重新观察。", "The target or image expired. Observe again.")
        case "SYSTEM_DRAG": return L("系统拖放只跟着真鼠标走，虚拟指针拖不动。换一种方式放入内容。", "macOS drag and drop follows the real pointer, so the virtual pointer cannot carry it. Deliver the content another way.")
        case "OCCLUDED_MIDWAY": return L("只点了一部分，之后别的窗口盖住了这里，剩下的没有点。任务没有停，先重新截图看看。", "Some of the clicks were sent. Then another window covered this place, and the rest were not. The task keeps running. Capture again before you go on.")
        case "OCCLUDED": return L("另一个应用的窗口盖住了这里，这一步没有做。任务没有停，稍后再试。", "A window of another app covers this place, so nothing was sent. The task keeps running. Try again in a moment.")
        case "WINDOW_MOVED": return L("应用把窗口挪了位置，原来的坐标已经不准。没有点下去，任务没有停。新位置在这次返回的 windows 里，按它重新算坐标再试。", "The app moved its window, so these coordinates are out of date. Nothing was sent, and the task keeps running. The windows in this reply have the new place. Calculate again from there.")
        case "MENU_CLOSED": return L("这里的菜单已经关了，多半是用户点了一下鼠标。没有点下去，任务没有停。重新打开菜单，看到后马上选。", "The menu that was here has closed, most likely because the user clicked somewhere. No button was pressed, and the task keeps running. Open the menu again and choose right away.")
        case "WINDOWS_ASIDE": return L("用户打开了调度中心，或者在看桌面，macOS 这时把所有窗口都挪开了。没有发出任何操作，任务没有停。等用户关掉再做这一步，窗口编号不变。", "The user opened Mission Control or looks at the desktop, and macOS moves all windows aside then. Nothing was sent, and the task keeps running. Repeat the step when that is over. Its targets stay valid.")
        case "WINDOWS_ASIDE_MIDWAY": return L("做到一半时用户打开了调度中心，或者看了桌面，可能只做了一部分。任务没有停，先重新截图看看。", "The user opened Mission Control or looked at the desktop in the middle of this, and part of it may be done. The task keeps running. Capture again before you go on.")
        case "DISPLAYS_ASLEEP": return L("用户的屏幕睡着了，macOS 这时不给画面。任务没有停，亮屏后再截图。", "The user's screens are asleep, and macOS gives no pictures then. The task keeps running. Capture again when the screens are awake.")
        case "SCREEN_LOCKED": return L("用户锁了屏，macOS 这时把所有窗口都藏了起来，没法操作。任务没有停，解锁后接着做，窗口编号不变。", "The user's screen is locked, and macOS hides all windows until it is unlocked. The task keeps running, and its targets stay valid. Go on after that.")
        case "SCREEN_LOCKED_MIDWAY": return L("做到一半时用户锁了屏，可能只做了一部分。任务没有停，解锁后先重新截图看看。", "The user locked the screen in the middle of this, and part of it may be done. The task keeps running. Capture again after the screen is unlocked, before you go on.")
        case "NO_RECORDING": return L("找不到这段任务录像。路径用 stop-recording 返回的 movie。", "There is no such recording of a task. Use the movie path that stop-recording returned.")
        case "APP_BUSY": return L("应用正忙，暂时没有回应。任务没有停，稍后再试。", "The app is busy and did not answer. The task keeps running. Try again in a moment.")
        case "SESSION_NOT_FOUND": return L("找不到这个会话。它可能已经结束、Offstage 重启过，或是由别的客户端开启的。", "No such session here. It ended, Offstage restarted, or another client opened it.")
        case "FOCUS_MISMATCH": return L("键盘焦点与目标窗口不一致。", "The target window does not have keyboard focus.")
        case "NOT_POSITIONED": return L("请先移动虚拟指针。", "Position the virtual pointer first.")
        case "DISPLAY_BUDGET": return L("macOS 没有接上新的虚拟屏，可能是接得太多了。先关掉用完的再试。", "macOS did not connect another virtual display. Too many may be connected. Close the ones you no longer need and retry.")
        case "ON_DISPLAY": return L("这扇窗已经在一块虚拟屏上。先把它移回自己的屏幕（offstage screen remove，或在 Offstage 主窗口里移出），再借。",
                                    "This window is on a virtual display already. Move it back first, with offstage screen remove or in the Offstage window, and then borrow it.")
        case "NEEDS_APP": return L("这个任务是用 --executable 开的，应用要你自己启动，再用 attach 接入。要由 Offstage 启动，开任务时改用 --app。",
                                   "This task was opened with --executable, so start the app yourself and use attach. To have Offstage start it, open the task with --app.")
        case "RESTART_NEEDED": return L("macOS 的窗口服务攒了太多收不回的端口，再多会突然注销用户，所以没有开始新任务。请让用户重启 Mac，注销没有用。",
                                         "WindowServer has kept too many ports, and more could end the user's login session without warning, so no task was started. Ask the user to restart the Mac. Logging out does not help.")
        case "DISPLAY_OVERLOAD": return L("macOS 处理不过来，再接一块屏可能让整个桌面重启，所以没有接。先用已有的空闲屏。要恢复，在终端运行 offstage screen clean，按提示清掉旧屏的记录。有显示器接在 HDMI 口时，也可以先断开全部虚拟屏，再把它拔掉约 10 秒。",
                                          "macOS cannot keep up, and one more display could restart the whole desktop, so none was connected. Use a free one. To recover, run offstage screen clean in Terminal and clear the old displays as it says. If a monitor is on the HDMI port, you can also disconnect every virtual display and then unplug that monitor for about 10 seconds.")
        case "ISOLATION_BREACH": return L("任务应用抢到了前台或键盘，或鼠标进了虚拟屏，已暂停。", "Paused. The task's app took the front or the keyboard, or the pointer entered its display.")
        case "CLEANUP_PENDING": return L("仍有待处理的资源，请检查恢复记录。", "Some resources still need attention. Check recovery records.")
        case "RESTARTING": return L("Offstage 正在更新，马上回来。请稍后再试。", "Offstage is being updated and will be back in a moment. Try again then.")
        case "RESTARTED": return L("Offstage 重新打开了，屏和窗口都还在。恢复后重新列出窗口就能接着做。", "Offstage was reopened. The display and its windows are still there. Resume, then list the windows again.")
        case "DISPLAY_CHANGED": return L("屏幕配置已变，输入已暂停。", "Display configuration changed. Input is paused.")
        case "RESERVATION_REVOKED": return L("常驻屏授权已失效，请关闭后重新申请。", "The display reservation expired or was revoked. Close it before requesting a new one.")
        case "INSTANCE_MISMATCH": return L("测试实例与指定的可执行文件不匹配。", "The test instance does not match the specified executable.")
        case "DEADLINE": return L("请求已过期。", "The request expired.")
        case "UNSUPPORTED_BACKGROUND": return L("此动作不支持后台操作。", "Background delivery is unavailable for this action.")
        case "INSTANCE_NOT_READY": return L("等待应用或窗口就绪超时，请查看绑定阶段。", "The app or window was not ready in time. Check the attachment stage.")
        case "WINDOW_UNAVAILABLE": return L("窗口暂不可用。重新绑定或等待窗口恢复。", "Window unavailable. Rebind or wait for the window to return.")
        case "WINDOW_ESCAPED": return L("检测到任务窗口越界，控制已暂停。", "A task window left the workspace. Control is paused.")
        case "WINDOW_CENSUS_FAILED": return L("无法确认窗口位置，控制已暂停。", "Cannot confirm window placement. Control is paused.")
        case "BACKGROUND_LAUNCH_FAILED": return L("无法确认后台启动，已停止操作。", "Background launch could not be verified. Control stopped.")
        case "BROWSER_PIPE_FAILED": return L("独立浏览器连接失败。", "The isolated browser connection failed.")
        case "STILL_RUNNING": return L("测试进程或辅助窗口仍在运行。", "The test process or one of its helper windows is still running.")
        case "APP_STILL_OPEN": return L("应用尚未退出，请检查未保存的文稿。", "The app is still open. Check for unsaved documents.")
        case "OUT_OF_SCOPE": return L("窗口超出了授权范围。", "The window is outside the authorized area.")
        case "INVALID_ARGUMENT": return L("缺少参数，或参数不对。写法见 offstage desktop help。", "An argument is missing or invalid. See offstage desktop help.")
        case "INVALID_SIZE": return L("工作区尺寸不符合要求。", "This workspace size is unsupported.")
        default: return L("虚拟桌面请求被拒绝（\(code)）。", "Desktop request refused (\(code)).")
        }
    }
}

package extension Dictionary where Key == String, Value == DesktopValue {
    func string(_ key: String, limit: Int = 1024) throws -> String {
        guard let value = self[key]?.text, !value.isEmpty, value.utf8.count <= limit, !value.contains("\0") else { throw DesktopError("INVALID_ARGUMENT") }
        return value
    }
    /// One text or several.
    func strings(_ key: String, limit: Int = 4096) throws -> [String] {
        guard let value = self[key] else { return [] }
        let items = (value.items ?? [value]).compactMap(\.text)
        guard items.count == value.items?.count ?? 1, items.count <= 256,
              items.allSatisfy({ $0.utf8.count <= limit && !$0.contains("\0") }) else { throw DesktopError("INVALID_ARGUMENT") }
        return items
    }
    func int(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
        guard let value = self[key]?.integer, range.contains(value) else { throw DesktopError("INVALID_ARGUMENT") }
        return value
    }
    func flag(_ key: String) throws -> Bool {
        guard let value = self[key] else { return false }
        guard case .bool(let b) = value else { throw DesktopError("INVALID_ARGUMENT") }
        return b
    }
    func point() throws -> CGPoint {
        guard let x = self["x"]?.double, let y = self["y"]?.double, x.isFinite, y.isFinite else { throw DesktopError("INVALID_POINT") }
        return CGPoint(x: x, y: y)
    }
}

extension CGRect {
    var desktopValue: DesktopValue {
        .object(["x": .number(minX), "y": .number(minY), "width": .number(width), "height": .number(height)])
    }
}

struct ImageTicket {
    let id = UUID().uuidString
    let target: String
    let layout: Int
    let generation: Int
    let rect: CGRect
    let size: CGSize
    let expires: TimeInterval
    func project(_ point: CGPoint, target: String, layout: Int, generation: Int, now: TimeInterval) throws -> CGPoint {
        guard now <= expires, target == self.target, layout == self.layout, generation == self.generation,
              point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height else { throw DesktopError("STALE_CAPTURE") }
        return CGPoint(x: rect.minX + point.x * rect.width / size.width, y: rect.minY + point.y * rect.height / size.height)
    }
}

struct DesktopGate {
    enum Phase: String { case running, paused, manual, retiring, closing, attention, closed }
    private(set) var phase: Phase = .running
    private(set) var generation = 1
    private(set) var reason: String?
    private(set) var human = false
    private(set) var layout = 1
    var ticket: ImageTicket?
    var pending: String?
    var external: String?
    private var receipts: [String: (Data, DesktopFields)] = [:]
    var count: Int { receipts.count }

    init() {}
    /// A task that the last run of Offstage had. What was sent then is not known any more.
    init(generation: Int, layout: Int, phase: Phase, reason: String?, human: Bool, external: String?) {
        (self.generation, self.layout, self.phase, self.reason, self.human, self.external) = (generation, layout, phase, reason, human, external)
        if let external { receipts[external] = (Data(), ["delivery":"unknown","effect":"unknown","interference":"unknown"]) }
    }

    mutating func invalidateLayout() {
        layout += 1
        ticket = nil
    }
    mutating func interrupt(_ state: Phase, reason: String, byHuman: Bool = false) {
        phase = state
        self.reason = reason
        human = human || byHuman
        generation += 1
        invalidateLayout()
    }
    mutating func resume(generation: Int?, byHuman: Bool) throws {
        guard generation == self.generation, phase == .paused || phase == .manual, !human || byHuman,
              pending == nil, external == nil else { throw DesktopError("CONTROL_REVOKED") }
        phase = .running
        human = false
        reason = nil
        self.generation += 1
        invalidateLayout()
    }
    func check(_ epoch: Int?) throws {
        guard phase == .running, generation == epoch else { throw DesktopError(phase == .paused && reason == "RESTARTED" ? "RESTARTED" : "CONTROL_REVOKED") }
    }
    func receipt(_ id: String) -> DesktopFields? { receipts[id]?.1 }

    /// The ID is reserved before dispatch. A retry can only inspect that reservation.
    mutating func begin(_ command: DesktopRequest) throws -> DesktopFields? {
        try check(command.generation)
        let digest = try command.fingerprint()
        if let old = receipts[command.request] {
            guard old.0 == digest else { throw DesktopError("REQUEST_CONFLICT") }
            return old.1
        }
        guard pending == nil && external == nil else { throw DesktopError("OCCUPIED") }
        guard receipts.count < 100_000 else { throw DesktopError("ACTION_LIMIT") }
        pending = command.request
        receipts[command.request] = (digest, ["delivery":"unknown","effect":"unknown","interference":"unknown"])
        return nil
    }
    mutating func finish(_ id: String, result: DesktopFields) {
        guard pending == id, let saved = receipts[id] else { return }
        receipts[id] = (saved.0, result)
        pending = nil
    }
    mutating func endExternal(_ id: String, failed: Bool) {
        guard external == id, var item = receipts[id] else { return }
        external = nil
        item.1["delivery"] = failed ? "unknown" : "completed"
        item.1["effect"] = "unknown"
        receipts[id] = item
    }
    mutating func verify(_ id: String, effect: String) throws {
        guard var item = receipts[id], item.1["delivery"] == "posted" else { throw DesktopError("UNKNOWN_ACTION") }
        item.1["effect"] = .string(effect)
        receipts[id] = item
    }
}
