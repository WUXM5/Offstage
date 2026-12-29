// offstage：命令行入口。把请求转给 Offstage App，由 App 去录（录屏权限记在 App 名下，不是终端）。
import Foundation
import OffstageKit

let usage = L("""
offstage：在独立虚拟桌面上运行后台任务、管理窗口和录屏

  offstage run [选项] [--] 命令…    运行一条命令，它打开的窗口都放到虚拟屏，不抢前台。跑界面测试用它，详见 offstage run --help
  offstage desktop help           后台启动预检、跨应用复用常驻屏、鼠标边界保护、输入、取图和恢复
  offstage mcp                    仅通过标准输入输出提供桌面工具
  offstage list [--app 名字]      可以录的窗口；ego lite 在运行时还有它的任务空间
  offstage start <录谁> [-o 输出.mp4] [-s laptop|宽x高] [-r 60] [-t 秒] [--cursor] [--audio] [--codec h264|hevc] [--scale 1|2] [--background 背景]
  offstage stop [--id r1]         停止，返回视频路径、时长、大小；同时录着几段时要写 --id
  offstage status [--no-launch]   在录的各段、常驻的虚拟屏。--no-launch 只检查运行中的应用

录谁（选一种）：
  --window-id N                        list 给的窗口编号（最准）
  --app 名字或BundleID [--title 片段]    某个应用的窗口；--title 也可以单独用
  --pid N                              这个进程的窗口
  --space 名字 | --space-id N          ego lite 的任务空间；没人在看时 Offstage 会把它开成独立窗口
  --screen s1                          一块常驻虚拟屏的整块画面
符合的窗口不止一个时报错并列出候选，不会替你挑。

常驻虚拟屏（创建时不录制，停录后仍保留，移除时放回窗口）：
  offstage screen create [-s laptop|宽x高] [--background 背景]  建一块常驻的虚拟屏，返回 id 和画面左上角的全局坐标
  offstage screen place s1 <哪个窗口> [--frame x,y,宽,高]   把窗口摆上去（相对画面左上角，点）；不写 --frame 就占满
  offstage screen background s1 背景                       换背景
  offstage screen remove s1                               移除，上面的窗口放回原处。写 spare 就撤掉所有留着备用的空屏
  offstage screen list
  offstage screen clean                                   看 macOS 还记着多少块已经撤掉的虚拟屏。前面加 sudo 就清掉它们，记得越多，接屏越慢
                                                          加 sudo 和 --always：以后由 Offstage 自动清，不再问密码。--never 收回

背景可以是 #RRGGBB、一张图片（铺满画面，多出的裁掉）或 default（和主屏一样，默认）。只影响这块虚拟屏，不改系统壁纸。

在 Offstage 主窗口里点「排列窗口」，可铺满单个窗口、左右分屏、平铺或还原布局。脚本用 --frame 指定位置。

结果是一行 JSON，ok 为 false 时退出码是 1。Offstage 没开会自动打开。
如需手动在后台启动，请用 open -g /Applications/Offstage.app --args --offstage-background，省略隐藏参数 -j。
不写 -o 时存到 Offstage 设置里的文件夹（默认 ~/Movies/Offstage）。
-s 是窗口大小（点）。-s laptop 和这台 Mac 的笔记本屏幕一样大，合盖时也按笔记本屏幕算，没有内建屏的 Mac 用 1920x1080。
screen create 的 -s 有 laptop、1920x1080、2560x1440 三档。自定义的大小现成的放得下时不接屏，会说明该用哪一档。
固定大小的窗口按它自己的大小录。没写的选项用 Offstage 设置里的。
--scale 2 时视频像素是窗口点数的 2 倍，--scale 1 是 1 倍。--codec hevc 或 --scale 1 都能让文件小很多，两个一起用不会更小。
--audio 把被录应用的声音录进去（录虚拟屏的整块画面时是整台电脑的声音）。
--space 指的空间没人在看时，ego 会被切到前面一秒左右；指针不在 ego 窗口上时会被借去半秒左右再放回。
""", """
offstage: run background tasks, manage windows and record on a dedicated virtual desktop

  offstage run [options] [--] COMMAND…  run a command with every window it opens on a virtual display, away from the front. For UI tests. See offstage run --help
  offstage desktop help           launch preflight, cross-app display reuse, pointer protection, input, capture and recovery
  offstage mcp                    serve desktop tools over stdio
  offstage list [--app NAME]      windows that can be recorded; ego lite task spaces too when ego lite is running
  offstage start <what> [-o out.mp4] [-s laptop|WxH] [-r 60] [-t seconds] [--cursor] [--audio] [--codec h264|hevc] [--scale 1|2] [--background BG]
  offstage stop [--id r1]         stop; prints the video path, duration and size. --id is needed when several are running
  offstage status [--no-launch]   recordings and screens. --no-launch only checks the running app

What to record (pick one):
  --window-id N                        a window id from list (the most exact)
  --app NAME_OR_BUNDLE_ID [--title T]  a window of that app; --title also works alone
  --pid N                              a window of that process
  --space NAME | --space-id N          an ego lite task space; Offstage opens it in its own window if nobody is watching it
  --screen s1                          everything on a standing virtual screen
If more than one window matches, the command fails and lists them; it never picks for you.

Standing displays (create without recording, keep after stop, remove to return windows):
  offstage screen create [-s laptop|WxH] [--background BG] make a standing virtual screen; prints its id and the global position of its top-left corner
  offstage screen place s1 <a window> [--frame x,y,w,h]   put a window on it (points, from the top-left corner); fills the screen without --frame
  offstage screen background s1 BG                        change its background
  offstage screen remove s1                               remove it and put its windows back. spare removes all displays kept for the next task
  offstage screen list
  offstage screen clean                                   count the removed virtual screens macOS still remembers. With sudo, clear them: the more there are, the slower a display connects
                                                          with sudo and --always, Offstage clears them by itself from then on, without a password. --never takes that back

BG is #RRGGBB, an image (it fills the screen and is cropped) or default (same as the main display, the default). It applies to that virtual screen only and leaves the system wallpaper alone.

In the Offstage window, choose Arrange windows to fill, split, tile, or restore them. Use --frame for scripted placement.

Every command prints one line of JSON; when ok is false the exit code is 1. Offstage is opened if it is not running.
To start the app in the background, use open -g /Applications/Offstage.app --args --offstage-background and omit the -j flag.
Without -o the file goes to the folder set in Offstage (by default ~/Movies/Offstage).
-s is the window size in points. -s laptop is the size of this Mac's built-in screen, also with the lid closed; a Mac without one gets 1920x1080.
For screen create, -s comes as laptop, 1920x1080 and 2560x1440. If one of them holds a custom size, no display connects and the answer says which one to use.
A window that cannot be resized is recorded at its own size. Options you leave out come from Offstage's settings.
With --scale 2 the video has twice the window's points in pixels, with --scale 1 the same number. Either --codec hevc or --scale 1 makes files much smaller; using both does not shrink them further.
--audio records the sound of the recorded app (of the whole Mac when recording a whole virtual screen).
When --space names a space nobody is watching, ego lite comes to the front for about a second; if the pointer is not over an ego window it is borrowed for about half a second.
""")

func json(_ r: ControlResponse) -> String {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: (try? e.encode(r)) ?? Data(), as: UTF8.self)
}

func fail(_ msg: String) -> Never {
    print(json(ControlResponse(ok: false, error: msg)))
    exit(1)
}

/// 清掉 macOS 记着的旧虚拟屏。root 直接能清，别的用户调用时系统会弹密码框
/// always：以后由 Offstage 自己清，不再问密码。never：收回
func cleanDisplays(always: Bool = false, never: Bool = false) -> Never {
    do {
        var done = ControlResponse(ok: true)
        if geteuid() == 0 {
            let user = getuid() != 0 ? getuid() : ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(uid_t.init) ?? 0
            // App 里的「清理」只给有效身份，系统查的是真实身份，不换就每块屏再问一次密码
            setuid(0)
            if never {
                try CleanPermission.revoke()
                done.note = L("以后不再自动清理旧屏", "Old displays are no longer cleared by themselves")
                print(json(done))
                exit(0)
            }
            if always { try CleanPermission.grant(to: user) }
            let n = try DisplayRegistry.clean(), left = try DisplayRegistry.gone().displays.count
            guard left == 0 else { fail(L("清掉了 \(n) 块，还有 \(left) 块清不掉", "Cleared \(n). \(left) could not be cleared")) }
            done.note = L("清掉了 \(n) 块旧虚拟屏", "Old virtual displays cleared: \(n)")
        } else if always || never {
            fail(L("前面要加 sudo", "This needs sudo"))
        } else {
            let n = try DisplayRegistry.gone().displays.count
            done.note = n == 0 ? L("没有要清的旧虚拟屏", "No old virtual displays to clear")
                : L("macOS 还记着 \(n) 块旧虚拟屏。要清掉它们，请运行 sudo ", "macOS still remembers old virtual displays: \(n). To clear them, run sudo ")
                    + "\(Bundle.main.executableURL!.resolvingSymlinksInPath().path) screen clean"
        }
        print(json(done))
        exit(0)
    } catch { fail(error.localizedDescription) }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "desktop" || args.first == "mcp" {
    DesktopCLI(memoryOnly: args.first == "mcp").run(Array(args.dropFirst()))
}
if args.first == "run" { RunCLI.run(Array(args.dropFirst())) }
// Started by the app while a task is running. See FocusGuard.
if args.first == "focus-guard" { MainActor.assumeIsolated { FocusWarden.run() } }
if args.first == "hold-displays" { MainActor.assumeIsolated { DisplayHolder.run() } }
if args.starts(with: ["screen", "clean"]), args.count == 2 || args.count == 3 && ["--always", "--never"].contains(args[2]) {
    cleanDisplays(always: args.last == "--always", never: args.last == "--never")
}
guard let cmd = args.first, ["start", "stop", "status", "list", "screen"].contains(cmd) else {
    print(usage)
    exit(["-h", "--help", "help"].contains(args.first ?? "") ? 0 : 2)
}

var noLaunch = false
var req = ControlRequest(cmd: cmd)
var i = 1
if cmd == "screen" {
    guard args.count > 1, ["create", "place", "background", "remove", "list"].contains(args[1]) else {
        fail(L("offstage screen 后面要跟 create、place、background、remove、list 或 clean", "offstage screen needs create, place, background, remove, list or clean"))
    }
    req.action = args[1]
    i = 2
    if ["place", "background", "remove"].contains(args[1]) {
        guard args.count > 2, !args[2].hasPrefix("-") else { fail(L("要写虚拟屏的 id（比如 s1）", "Give the screen id (for example s1)")) }
        req.screen = args[2]
        i = 3
    }
    if args[1] == "background" {
        guard args.count == 4 else { fail(L("要写背景：#RRGGBB、图片或 default", "Give a background: #RRGGBB, an image or default")) }
        req.background = background(args[3])
        i = 4
    }
}

func value(_ flag: String) -> String {
    i += 1
    guard i < args.count else { fail(L("\(flag) 后面缺参数", "\(flag) needs a value")) }
    return args[i]
}
/// 图片可以写相对路径，App 那边只认绝对路径
func background(_ text: String) -> String {
    text == "default" || text.hasPrefix("#") ? text : URL(fileURLWithPath: (text as NSString).expandingTildeInPath).absoluteURL.standardizedFileURL.path
}
func int(_ flag: String) -> Int {
    guard let n = Int(value(flag)) else { fail(L("\(flag) 要是整数", "\(flag) must be a whole number")) }
    return n
}
while i < args.count {
    let a = args[i]
    switch a {
    case "--no-launch" where cmd == "status": noLaunch = true
    case "--window-id": req.windowId = int(a)
    case "--app": req.app = value(a)
    case "--title", "--window", "-w": req.title = value(a)
    case "--pid": req.pid = Int32(int(a))
    case "--space": req.space = value(a)
    case "--space-id": req.spaceId = int(a)
    case "--screen": req.screen = value(a)
    case "-o", "--output":
        req.output = URL(fileURLWithPath: (value(a) as NSString).expandingTildeInPath).absoluteURL.standardizedFileURL.path
    case "-s", "--size": req.size = value(a)
    case "-r", "--fps": req.fps = int(a)
    case "-t", "--duration":
        guard let d = Double(value(a)), d > 0 else { fail(L("-t 要是正数", "-t must be a positive number")) }
        req.duration = d
    case "--cursor": req.cursor = true
    case "--audio": req.audio = true
    case "--codec": req.codec = value(a)
    case "--scale": req.scale = int(a)
    case "--id": req.id = value(a)
    case "--frame": req.frame = value(a)
    case "--background": req.background = background(value(a))
    default: fail(L("不认识的参数 \(a)", "Unknown option \(a)"))
    }
    i += 1
}

/// 自己所在的 Offstage.app（命令行在 Offstage.app/Contents/Helpers/offstage，可能经 ~/.local/bin 的链接调用）
func appBundle() -> URL? {
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
    let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return app.pathExtension == "app" ? app : nil
}

func launchApp() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = appBundle().map { ["-g", $0.path] } ?? ["-g", "-b", Control.bundleID]
    p.arguments?.append(contentsOf: ["--args", "--offstage-background"])
    do { try p.run(); p.waitUntilExit() } catch { return }
}

func send(_ req: ControlRequest) -> ControlResponse {
    do {
        return try ControlClient.send(req, timeout: noLaunch ? 3 : 180)
    } catch is ControlClient.NotRunning {
        if DisplayHolder.waitForReturn(), let answer = try? ControlClient.send(req) { return answer }
        if noLaunch { fail(L("无法连接运行中的 Offstage", "Cannot reach the running Offstage app")) }
        launchApp()
        for _ in 0..<60 {
            usleep(250_000)
            if (try? ControlClient.send(ControlRequest(cmd: "status"), timeout: 5)) != nil { break }
        }
        do { return try ControlClient.send(req) } catch is ControlClient.NotRunning {
            fail(L("打不开 Offstage（装在「应用程序」里了吗？）", "Could not open Offstage (is it in Applications?)"))
        } catch {
            fail(error.localizedDescription)
        }
    } catch {
        fail(error.localizedDescription)
    }
}

let resp = send(req)
print(json(resp))
exit(resp.ok ? 0 : 1)
