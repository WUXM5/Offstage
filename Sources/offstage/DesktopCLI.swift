import Darwin
import Foundation
import OffstageKit

final class DesktopCLI {
    typealias Grant = DesktopGrant
    let memoryOnly: Bool
    var grants: [String: Grant] = [:]

    init(memoryOnly: Bool) { self.memoryOnly = memoryOnly }

    static let flags: Set<String> = ["save", "cursor", "follow", "strict", "failed", "focused", "acknowledge", "mayHide", "ifIdle", "menuBar", "popups"]
    static let numbers: Set<String> = ["completed","total","width","height","window","previous","wait","ttl","pid","code","generation","steps","x","y","toX","toY","dx","dy","count","fps","after","deadline"]
    static let operations = DesktopRequest.arguments.keys.sorted()
    static let help = L("""
    offstage desktop preflight --app /路径/App.app  检查严格启动支持，不接屏、不启动目标
    offstage desktop open --task 名称 (--app /路径/App.app | --window 窗口号 | --executable 绝对路径)
        [--width 点 --height 点 | --screen 空闲屏] [--ttl 秒] [--follow | --no-follow] [--title 标题片段] [--strict]
      --window 借用户已开着的窗口，关闭会话后放回原处。借用期间应用到不了前台，用户转去点它会马上让开。
        操作后 3 秒内它新开的窗口也放到虚拟屏，结束时放回用户的屏。加 --no-follow 就留在用户的屏上。
      在 offstage run 的命令里用，操作的是命令自己开的窗口和应用，和命令共用一块屏，尺寸不用写。
      --app --strict 仅允许支持的应用，可用 --adapter hidden|chrome 指定方式。普通启动可能抢焦点。
    offstage desktop reserve --task 批次 (--executable 路径 | --app 路径)... [--width 点 --height 点] [--ttl 秒] [--idle 30m|2h|always]
      reserve 可重复或混用两种路径，最多 16 个。共享屏幕，每次只授权一个新实例。
      鼠标边界保护仅处理移动和拖动。接撤屏仍可能短暂影响打字。
      reserve 或 close 常驻屏授权ID 可加 --if-idle。近 3 秒有操作时返回 USER_ACTIVE，不排队。
    offstage desktop acquire 常驻屏授权ID --task 名称 (--executable 已登记路径 | --app 已登记路径) [--follow]
      keep-alive 常驻屏授权ID [--idle 30m|2h|always] 只续空闲屏。用完 close 常驻屏授权ID。
      每次 acquire 后，协作进程用 attach、prepare-exit、退出进程和 close。受管应用用 launch 和 close。
    offstage desktop <操作> 会话ID [--target 窗口引用] [--request 去重ID] [--generation 代次]
      按授权方式使用 launch、bind 或 attach --pid 进程号 --window 窗口号 [--wait 毫秒]。windows 返回引用和坐标。
      launch 可带启动参数和环境变量 [--arg 参数]... [--env 名称=值]...，每个参数写一次 --arg。--strict 启动时不能带。
      Chrome 的 launch 和 new-window 可带 [--url 网址] [--x X --y Y --width W --height H]。新窗口需 --follow。
      任务启动的应用不会到前台，也拿不到键盘，status 的 focusGuard 为 active 时生效。
      应用自己新开的窗口（弹窗、另一个 Profile、第二个文稿）会放到任务的虚拟屏，加 --follow 才能操作。放不进来才暂停。
      一个会话只管一个进程和它的子进程。虚拟屏数量不设上限，同时申请会排队。开得越多，接入和撤走越慢。
      不写尺寸时先用空闲的屏，没有再接一块和笔记本屏一样大的。更大的有 1920 × 1080 和 2560 × 1440，list 的 sizes 会列出来。
      尺寸也可以自定义。现成的放得下时不接屏，返回 USE_PRESET，说明该用哪一档。
      list 列出每块屏：state 为 free 的空着，open 是用上它的参数。有空闲的先用，再考虑新开。
      任务结束后屏默认留 10 分钟，给下个任务用。超过 --ttl 没有消息会暂停，应用再留 10 分钟，可用 resume 继续。
      suspend-window --target 引用，rebind --window 窗口号 [--previous 旧窗口号]，恢复后读取新引用。
      协作进程可用 begin-action --target 引用 [--may-hide] 和 end-action --id 请求ID。
      move --x X --y Y 按屏内点数定位。click、down、up、drag、scroll 也可带 --x --y，省略时用当前位置。截图像素需加 --capture 截图ID。
      click [--button left|right|middle] [--count 1-3]，drag --to-x X --to-y Y，key --code 编码，text --stdin。
      scroll --dx X --dy Y [--phase began|changed|ended|cancelled] [--momentum began|changed|ended]。
      鼠标和按键都可加 --modifiers cmd,shift,alt,ctrl,fn。
      activate 让应用以为窗口在前台（用户的前台和键盘不变），deactivate 相反。点击、按键和选菜单时会自动激活。
      任务应用弹出的对话框也归任务管：独立的会出现在 windows 里（dialog 为 true），附在窗口上的用原来那扇窗的引用，控件、点击、按键、截图都一样用。
      菜单和弹出层开着时，可以用坐标直接点，也可以用 press。
      controls 列出控件和已打开的菜单项，controls --menu-bar 列出菜单栏命令，用 press --control 引用 执行。
      悬停效果、系统拖放、输入法、剪贴板、最小化和全屏在虚拟屏里测不了，请用虚拟机。
      capture [--save] [--popups]（连同菜单和弹出窗），subscribe 或 record [--cursor] [--fps 1-60]，frame [--after 序号]，unsubscribe 或 stop-recording。
      保存的截图在任务结束 1 天后删除，任务录像保留 30 天。keep --movie 路径 永久保留一段录像，路径用 stop-recording 返回的 movie。
      progress SESSION --completed 2 --total 5  在菜单栏和预览中报告实际步骤数。
      status，heartbeat，pause，resume，take-over，give-back，close。list、recovery、keep 无需会话。
      本机请求不再弹窗确认。人工暂停或操作后，请在 Offstage 主窗口里交还控制权。
    offstage desktop rpc 从标准输入读取一条 JSON 请求。offstage mcp 启用 stdio 服务。
    """, """
    offstage desktop preflight --app /path/App.app  Check strict launch support before connecting a display.
    offstage desktop open --task NAME (--app /path/App.app | --window ID | --executable PATH)
        [--width W --height H | --screen ID] [--ttl SECONDS] [--follow | --no-follow] [--title SUBSTRING] [--strict]
      --window borrows a window the user has open and puts it back on close. Meanwhile the app cannot come to the front, and it gives way at once when the user turns to it.
        Windows it opens within 3 seconds of an input come to the display too and go to the user's screen on close. --no-follow leaves them on the user's screen.
      In a command of offstage run it takes the windows and apps that the command started, on the display of the run. Leave out the size.
      With --app use --strict for supported apps only. Optional --adapter hidden|chrome. Ordinary launch may take focus.
    offstage desktop reserve --task BATCH (--executable PATH | --app PATH)... [--width W --height H] [--ttl SECONDS] [--idle 30m|2h|always]
      Repeat or mix up to 16 paths. Each child gets a fresh grant for one registered target.
      The pointer guard handles motion and drags only. Display changes may briefly delay typing.
      Add --if-idle to reserve or close RESERVATION to refuse on recent input (3 seconds, USER_ACTIVE).
    offstage desktop acquire RESERVATION --task NAME (--executable REGISTERED_PATH | --app REGISTERED_PATH) [--follow]
      keep-alive RESERVATION [--idle 30m|2h|always] renews an idle display. Close it after the last session.
      For each peer attach, prepare-exit, quit the peer and close. Use launch and close for a managed app.
    offstage desktop OP SESSION [--target REF] [--request ID] [--generation EPOCH]
      Use launch, bind or attach --pid PID --window ID [--wait MS] to match the grant. windows returns references and frames.
      launch takes arguments and environment variables: [--arg VALUE]... [--env NAME=VALUE]..., one --arg for each. Not with --strict.
      Chrome launch and new-window take [--url URL] [--x X --y Y --width W --height H]. new-window requires --follow.
      Apps a task starts can't take the front or the keyboard while status reports focusGuard active.
      Windows the app opens itself (a popup, another profile, a second document) go to the task's display. Use --follow to control them. Control pauses only if one won't stay there.
      A session covers one process and its children. There is no limit on displays, but the more there are, the longer it takes to connect or remove one. Requests that arrive together wait their turn.
      Without a size a task takes a free display, or else connects one as large as the laptop screen. There are also 1920 × 1080 and 2560 × 1440. sizes in list has them all.
      A custom size works too. If a preset holds it, no display connects, and USE_PRESET says which one to use.
      list shows every display. A free one has state free, and open holds the arguments that take it. Use one before opening another.
      A display stays for 10 minutes after its task by default, for the next task. After --ttl without a command the task pauses. Its app stays open for 10 more minutes, and resume continues.
      suspend-window --target REF, rebind --window ID [--previous OLD_ID]. Read a fresh reference after a return.
      For external peer actions use begin-action --target REF [--may-hide] and end-action --id REQUEST_ID.
      move --x X --y Y uses display points. click, down, up, drag and scroll take --x --y too, or reuse the position. Add --capture ID for image pixels.
      click [--button left|right|middle] [--count 1-3], drag --to-x X --to-y Y, key --code NUMBER, text --stdin.
      scroll --dx X --dy Y [--phase began|changed|ended|cancelled] [--momentum began|changed|ended].
      Pointer and key commands take --modifiers cmd,shift,alt,ctrl,fn.
      activate makes the app treat its window as active while the user keeps the front and the keyboard. deactivate undoes it. Clicks, keys and menu commands do it for you.
      Dialogs of the task's app belong to the task. A separate one appears in windows with dialog true, a sheet answers to the reference of its window. Controls, clicks, keys and capture work as usual.
      Click an open menu or popover by coordinates, or use press.
      controls lists controls and the items of an open menu. controls --menu-bar lists the menu bar commands. Run one with press --control ID.
      Hover effects, system drag and drop, input methods, the clipboard, minimize and full screen need a VM.
      capture [--save] [--popups] (with menus and popovers), subscribe or record [--cursor] [--fps 1-60], frame [--after INDEX], unsubscribe or stop-recording.
      Saved captures are deleted 1 day after the task ends, recordings of tasks after 30 days. keep --movie PATH keeps a recording for good. Use the movie path from stop-recording.
      progress SESSION --completed 2 --total 5  Report actual steps in the menu and preview.
      status, heartbeat, pause, resume, take-over, give-back, close. list, recovery and keep require no session.
      Local requests run without a confirmation dialog. After local input or a human pause, use Hand back in the Offstage window.
    offstage desktop rpc accepts one JSON request on stdin. offstage mcp serves tools over stdio.
    """) + "\n" + operations.joined(separator: " ")

    func url(_ id: String) throws -> URL {
        try Grant.location(id)
    }
    func read(_ id: String) throws -> Grant {
        if let grant = grants[id] { return grant }
        guard !memoryOnly, let file = try? url(id) else { throw DesktopError("NOT_AUTHORIZED") }
        guard let data = try? Data(contentsOf: file) else { throw DesktopError("SESSION_NOT_FOUND") }
        guard let grant = try? JSONDecoder().decode(Grant.self, from: data) else { throw DesktopError("NOT_AUTHORIZED") }
        return grant
    }
    func write(_ id: String, _ grant: Grant?) throws {
        if memoryOnly { grants[id] = grant; return }
        let file = try url(id)
        if let grant {
            try JSONEncoder().encode(grant).write(to: file, options: .atomic)
            guard chmod(file.path, 0o600) == 0 else { throw DesktopError("PRIVATE_DIRECTORY_REQUIRED") }
        } else if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    func parse(_ args: [String]) throws -> DesktopFields {
        guard let op = args.first else { throw DesktopError("INVALID_OPERATION") }
        if op == "rpc", args.count == 1 {
            return try JSONDecoder().decode(DesktopFields.self, from: FileHandle.standardInput.readDataToEndOfFile())
        }
        var out: DesktopFields = ["op":.string(op)], fields: DesktopFields = [:]
        var rest = args.dropFirst()
        if let first = rest.first, !first.hasPrefix("--") { out["session"] = .string(rest.removeFirst()) }
        while let flag = rest.popFirst() {
            guard flag.hasPrefix("--") else { throw DesktopError("INVALID_ARGUMENT") }
            let key = ["--to-x":"toX","--to-y":"toY","--may-hide":"mayHide","--if-idle":"ifIdle","--menu-bar":"menuBar"][flag] ?? String(flag.dropFirst(2))
            let value: DesktopValue
            if key == "stdin" {
                guard ["text","set-value","verify"].contains(op),
                      let data = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else { throw DesktopError("INVALID_ARGUMENT") }
                fields[op == "verify" ? "expected" : "text"] = .string(data)
                continue
            }
            if flag == "--no-follow" { fields["follow"] = false; continue }
            if Self.flags.contains(key) { value = true }
            else {
                guard let word = rest.popFirst(), !["text","expected"].contains(key) else { throw DesktopError("INVALID_ARGUMENT") }
                if Self.numbers.contains(key) {
                    guard let n = Double(word), n.isFinite else { throw DesktopError("INVALID_ARGUMENT") }
                    value = .number(n)
                } else { value = .string(word) }
            }
            if ["request","generation","deadline"].contains(key) { out[key] = value }
            else if ["arg", "env"].contains(key) { fields[key] = .array((fields[key]?.items ?? []) + [value]) }
            else if ["app", "executable"].contains(key), let first = fields[key] {
                guard op == "reserve" else { throw DesktopError("INVALID_SCOPE") }
                var paths = first.items ?? [first]
                guard paths.count < DesktopRequest.maximumReservationTargets else { throw DesktopError("INVALID_SCOPE") }
                paths.append(value)
                fields[key] = .array(paths)
            }
            else { fields[key] = value }
        }
        if op == "open", let run = ProcessInfo.processInfo.environment[RunMark.variable] { fields["inside"] = .string(run) }
        out["args"] = .object(fields)
        return out
    }

    func call(_ input: DesktopFields) throws -> DesktopFields {
        let op = try input.string("op")
        guard Self.operations.contains(op), input.keys.allSatisfy({ ["op","args","request","generation","session","deadline"].contains($0) }),
              input["args"] == nil || input["args"]?.fields != nil,
              input["generation"] == nil || input["generation"]?.integer != nil,
              input["deadline"] == nil || input["deadline"]?.double != nil,
              input["request"] == nil || input["request"]?.text != nil else { throw DesktopError("INVALID_REQUEST") }
        let id = input["session"]?.text
        var grant: Grant?
        let creates = op == "open" || op == "reserve"
        if !creates && !["preflight","list","recovery","recover","keep"].contains(op) {
            guard let id else { throw DesktopError("INVALID_SESSION") }
            grant = try read(id)
        }
        if creates && !memoryOnly { _ = try url(UUID().uuidString) }
        // Displays connect one at a time, so a request can wait behind many others. The client gives up after 180 s.
        let patience: Double = creates ? 170 : 60
        let command = DesktopRequest(op, session:id, credential:grant?.secret, generation:input["generation"]?.integer ?? grant?.generation,
            request:input["request"]?.text ?? UUID().uuidString, deadline:input["deadline"]?.double ?? Date().timeIntervalSince1970 + patience,
            args:input["args"]?.fields ?? [:])
        try command.validate(now: Date().timeIntervalSince1970)
        var req = ControlRequest(cmd:"desktop")
        req.desktop = command
        let response: ControlResponse
        do { response = try ControlClient.send(req) }
        catch is ControlClient.NotRunning where DisplayHolder.waitForReturn(grace: creates ? 0 : 1) { response = try ControlClient.send(req) }
        catch is ControlClient.NotRunning {
            guard !memoryOnly && creates else { throw DesktopError("SERVICE_UNAVAILABLE") }
            launchApp()
            for _ in 0..<60 {
                usleep(250_000)
                if (try? ControlClient.send(ControlRequest(cmd:"status"), timeout: 5)) != nil { break }
            }
            response = try ControlClient.send(req)
        }
        var out = response.desktop ?? [:]
        out["ok"] = .bool(response.ok)
        out["request"] = .string(command.request)
        if let error = response.error { out["error"] = .string(error) }
        if let code = response.code { out["code"] = .string(code) }
        if response.ok, let session = out["session"]?.text, let epoch = out["generation"]?.integer {
            if op == "close" || out["state"] == "closed" { try write(session, nil) }
            else if let secret = response.credential ?? grant?.secret, response.credential != nil || grant?.generation != epoch {
                try write(session, Grant(secret:secret, generation:epoch))
            }
        }
        return out
    }

    func failure(_ error: Error) -> DesktopFields {
        let d = error as? DesktopError ?? DesktopError("CLIENT_ERROR")
        return ["ok":false,"code":.string(d.code),"error":.string(d.localizedDescription)]
    }
    func emit(_ value: DesktopFields) {
        if var data = try? JSONEncoder().encode(value) {
            data.append(10)
            FileHandle.standardOutput.write(data)
        }
    }
    func run(_ args: [String]) -> Never {
        if memoryOnly { serve(); exit(0) }
        if args.isEmpty || ["--help","-h","help"].contains(args.first!) { print(Self.help); exit(0) }
        do {
            let out = try call(parse(args))
            emit(out)
            exit(out["ok"] == true ? 0 : 1)
        } catch { emit(failure(error)); exit(1) }
    }
}
