import Darwin
import Foundation
import OffstageKit

/// `offstage run`: run a command, and keep every window it opens on a virtual display.
enum RunCLI {
    static let help = L("""
    offstage run [--task 名称] [-s laptop|宽x高 | --screen 空闲屏] [--active] [--app /路径/App.app]… [--] 命令 [参数…]
      运行命令。命令和它启动的应用（包括用 open 启动的、反复重启的）窗口都开在虚拟屏上，到不了前台，也拿不到键盘。
      不用知道应用在哪，不用改测试。输出和退出码是命令自己的，Offstage 的提示写到标准错误。
      命令用 open 启动系统自带应用、Google Chrome 或 ego lite 时，加 --app 写上它。直接运行二进制不用写。
      测试要查应用是不是在前台时加 --active，应用会以为自己在前台，用户的前台和键盘不变。
      命令里可以用 offstage desktop 操作它自己开的窗口，和命令共用这块屏，见 offstage desktop help。
      没写 -s 和 --screen 时先用空闲的屏，没有再新开。-s 有 laptop、1920x1080、2560x1440 三档，自定义的大小现成的放得下时不会运行，会说明该用哪一档。命令结束后，它留下没关的应用会退出。
      Offstage 接不上时命令不会运行，退出码是 125。命令找不到是 127。
      管不到：用户已经开着的应用（open 会把它叫到前面）、要真鼠标或真前台的测试（XCUITest、系统拖放），后者请用虚拟机。
    """, """
    offstage run [--task NAME] [-s laptop|WxH | --screen FREE_DISPLAY] [--active] [--app /path/App.app]… [--] COMMAND [ARGUMENTS…]
      Run a command. Every window it opens goes to a virtual display, including apps it starts with open or restarts.
      They cannot take the front or the keyboard. You need no app path and no change to the tests.
      Add --app when the command uses open to start an app that ships with macOS, Google Chrome or ego lite. Running the binary needs nothing.
      Add --active for tests that check whether the app is in front. The app takes itself for the active one, and the user keeps the front.
      The command can use offstage desktop on the windows it opened. They share this display. See offstage desktop help.
      Output and exit code are the command's own. Offstage writes its notes to standard error.
      Without -s or --screen it takes a free display before connecting another. -s comes as laptop, 1920x1080 and 2560x1440.
      If one of them holds a custom size, the command does not run and the note says which one to use. Apps the command leaves open are quit when it ends.
      If Offstage is unavailable the command does not run and the exit code is 125. A command that is not found gives 127.
      Not covered: an app the user already has open, which open brings forward, and tests that need the real pointer
      or the real front (XCUITest, system drag and drop). Use a VM for those.
    """)

    private static func say(_ text: String) { FileHandle.standardError.write(Data("offstage: \(text)\n".utf8)) }
    private static func stop(_ text: String) -> Never { say(text); exit(125) }

    static func run(_ args: [String]) -> Never {
        if args.isEmpty || ["-h", "--help", "help"].contains(args[0]) { print(help); exit(args.isEmpty ? 125 : 0) }
        var rest = args[...], fields: DesktopFields = ["run": true, "ttl": 60]
        while let flag = rest.first, flag.hasPrefix("-") {
            rest.removeFirst()
            if flag == "--" { break }
            if flag == "--active" { fields["active"] = true; continue }
            guard ["--task", "--screen", "--app", "-s", "--size"].contains(flag), let value = rest.popFirst() else {
                stop(L("不认识 \(flag)，或后面缺参数。命令写在 -- 后面", "Unknown option \(flag), or its value is missing. Put the command after --"))
            }
            switch flag {
            case "--task", "--screen": fields[String(flag.dropFirst(2))] = .string(value)
            case "--app":
                let path = URL(fileURLWithPath: (value as NSString).expandingTildeInPath).standardizedFileURL.path
                guard Bundle(path: path)?.executableURL != nil else { stop(L("找不到应用 \(value)", "There is no app at \(value)")) }
                fields["app"] = .array((fields["app"]?.items ?? []) + [.string(path)])
            default:
                if value == "laptop" { continue }
                let size = value.split(separator: "x").compactMap { Int($0) }
                guard size.count == 2 else { stop(L("尺寸写成 laptop 或 宽x高", "Give the size as laptop or WxH")) }
                fields["width"] = .int(size[0])
                fields["height"] = .int(size[1])
            }
        }
        guard !rest.isEmpty else { stop(L("缺少要运行的命令", "There is no command to run")) }
        if fields["task"] == nil {
            var name = rest.joined(separator: " ").components(separatedBy: .controlCharacters).joined(separator: " ")
            while name.utf8.count > 96 { name.removeLast() }
            fields["task"] = .string(name)
        }
        let cli = DesktopCLI(memoryOnly: false)
        let session: String
        do {
            let out = try cli.call(["op": "open", "args": .object(fields)])
            guard out["ok"] == true, let id = out["session"]?.text else {
                stop(L("命令没有运行：", "The command did not run. ") + (out["error"]?.text ?? ""))
            }
            guard out["focusGuard"] == "active" else {
                _ = try? cli.call(["op": "close", "session": .string(id)])
                stop(L("命令没有运行：现在拦不住应用抢焦点。", "The command did not run. Offstage cannot keep apps from taking the focus now."))
            }
            session = id
            say(L("在虚拟屏 \(out["screen"]?.text ?? "") 上运行", "Running on virtual display \(out["screen"]?.text ?? "")"))
        } catch { stop(L("命令没有运行：", "The command did not run. ") + error.localizedDescription) }

        let child = start(Array(rest), session)
        func attach() -> DesktopFields? { try? cli.call(["op": "attach", "session": .string(session), "args": .object(["pid": .int(Int(child))])]) }
        var attached = attach()
        if attached == nil, DisplayHolder.waitForReturn(grace: 2) { attached = attach() }
        guard attached?["ok"] == true else {
            kill(child, SIGKILL)
            finish(session)
            stop(L("命令没有运行：", "The command did not run. ") + (attached?["error"]?.text ?? ""))
        }
        kill(child, SIGCONT)
        let queue = DispatchQueue.global()
        let sources = signals.map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                // The terminal already sent Ctrl-C to the command as well.
                if [SIGINT, SIGQUIT].contains(number), tcgetpgrp(STDIN_FILENO) == getpgrp() { return }
                kill(child, number)
            }
            source.activate()
            return source
        }
        let beat = DispatchSource.makeTimerSource(queue: queue)
        beat.schedule(deadline: .now() + 10, repeating: 10)
        beat.setEventHandler {
            func report() -> String? {
                do {
                    let out = try DesktopCLI(memoryOnly: false).call(["op": "heartbeat", "session": .string(session)])
                    return out["ok"] == true ? nil : out["code"]?.text
                } catch { return (error as? DesktopError)?.code }
            }
            var code = report()
            // Offstage can be back in a moment, with this display and this run.
            if code == "SERVICE_UNAVAILABLE", DisplayHolder.waitForReturn(grace: 2) { code = report() }
            // Without Offstage the next window would open on the user's screen.
            guard ["SERVICE_UNAVAILABLE", "SESSION_NOT_FOUND"].contains(code) else { return }
            beat.cancel()
            say(L("Offstage 已退出，正在停止命令", "Offstage is no longer running. Stopping the command"))
            for number in [SIGTERM, SIGKILL] {
                for pid in RunMark.processes(session, command: child) { kill(pid, number) }
                sleep(3)
            }
        }
        beat.activate()

        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0, errno == EINTR {}
        beat.cancel()
        withExtendedLifetime(sources) { finish(session) }
        exit(status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + status & 0x7f)
    }

    private static let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]

    /// In the same process group, so that the command keeps the terminal. It waits until Offstage knows it.
    private static func start(_ command: [String], _ session: String) -> pid_t {
        for number in signals { signal(number, SIG_IGN) }
        setenv(RunMark.variable, session, 1)
        var attributes: posix_spawnattr_t?, defaults = sigset_t(), child: pid_t = 0
        posix_spawnattr_init(&attributes)
        sigemptyset(&defaults)
        for number in signals { sigaddset(&defaults, number) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_START_SUSPENDED))
        let code = posix_spawnp(&child, command[0], nil, &attributes, command.map { strdup($0) } + [nil], environ)
        guard code == 0 else {
            say("\(command[0]): \(String(cString: strerror(code)))")
            finish(session)
            exit(code == ENOENT ? 127 : 126)
        }
        return child
    }

    private static func finish(_ session: String) {
        do {
            let out = try DesktopCLI(memoryOnly: false).call(["op": "close", "session": .string(session)])
            if out["ok"] != true, ["closing", "closed"].contains(out["state"]) || out["code"] == "SHUTTING_DOWN" { throw DesktopError("SESSION_NOT_FOUND") }
            if out["ok"] != true { return say(out["error"]?.text ?? "") }
            let apps = (out["quit"]?.items ?? []).compactMap(\.text)
            if !apps.isEmpty { say(L("命令结束后还开着，已退出：", "Still open after the command ended, now quit: ") + apps.joined(separator: ", ")) }
        } catch {
            let ended = (error as? DesktopError)?.code == "SESSION_NOT_FOUND"
            say(ended ? L("这次运行已在 Offstage 里结束", "This run was ended in Offstage") : error.localizedDescription)
        }
    }
}
