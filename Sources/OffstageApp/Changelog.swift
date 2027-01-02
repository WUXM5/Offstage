import AppKit
import SwiftUI
import OffstageKit

/// 更新说明：每一版改了什么，几句大白话。照 AuthBaton 的做法：更新后菜单栏面板顶上提示一行、打开设置时弹出，
/// 关掉才算看过；全新安装不弹；设置里「更新记录…」随时看全部。
struct ReleaseNote: Identifiable {
    struct Item: Identifiable {
        let title: String
        let detail: String
        var id: String { title }
    }
    let version: String
    let month: Int
    let day: Int
    let items: [Item]
    var id: String { version }
    var date: String {
        L("\(month)月\(day)日", "\(["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][month - 1]) \(day)")
    }
}

enum Changelog {
    /// 新的在前。每版一到三条：先说改了什么，再说对你有什么用，不写技术细节。
    static let notes: [ReleaseNote] = [
        ReleaseNote(version: "0.10.10", month: 1, day: 3, items: [
            .init(title: L("窗口自己动了，任务接着做", "Tasks go on when a window moves by itself"),
                  detail: L("有的应用会自己挪动窗口或改大小。Agent 借你的窗口干活时，碰到这种情况以前会停下来，再也接不上。现在接着做，你接管的时候也不会断。",
                            "Some apps move or resize their own windows. That used to stop an agent working in a window of yours, for good. Now it goes on, and so do you when you have taken over.")),
            .init(title: L("录像不再变短", "Recordings keep their full length"),
                  detail: L("录 Agent 的任务时，窗口一动或改了大小，录像以前就停在那一刻。现在会录到最后。",
                            "A recording of an agent's task used to end when its window moved or changed size. Now it goes on to the end.")),
            .init(title: L("插拔显示器后能接着做", "Plug in a monitor, and go on"),
                  detail: L("在 macOS 27 上，任务暂停时插拔显示器，Agent 借的窗口会跑回你的屏，任务接不上。现在窗口会回到虚拟屏。你自己拿回来的窗口不会动。",
                            "On macOS 27, a window that an agent had borrowed went back to your screen when you plugged in a monitor during a pause, and the task couldn't go on. Now it returns to the virtual display. A window that you took back yourself stays with you.")),
        ]),
        ReleaseNote(version: "0.10.9", month: 1, day: 2, items: [
            .init(title: L("看桌面、开调度中心，任务不会停", "Look at the desktop, and tasks go on"),
                  detail: L("你点一下墙纸看桌面，或者打开调度中心，Agent 的任务以前会停下来。现在它等你收回，再接着做。",
                            "When you clicked the wallpaper to see the desktop, or opened Mission Control, tasks used to pause. Now they wait until you're done, and go on.")),
            .init(title: L("借走的窗口用完会还回来", "Borrowed windows come back"),
                  detail: L("Agent 借你的窗口时，如果拖动过它或改了大小，以前用完可能留在看不见的屏上。现在会回到原来的位置，大小也变回去。",
                            "A window that an agent borrowed from you and then moved or resized could stay on a display you can't see. Now it goes back to its old place and size.")),
            .init(title: L("菜单收起后不会点错", "No wrong clicks after a menu closes"),
                  detail: L("你点一下鼠标，打开着的菜单都会收起。Agent 这时再点菜单，以前会点到下面的东西，现在会先停手，重新打开菜单再选。",
                            "Your click anywhere closes every open menu. An agent that was about to choose from one could hit what is under it. Now it holds back and opens the menu again.")),
        ]),
        ReleaseNote(version: "0.10.8", month: 12, day: 30, items: [
            .init(title: L("锁屏后任务接着跑", "Tasks go on after you lock the screen"),
                  detail: L("锁屏或屏幕睡着后，Agent 跑的命令不会停，新的也能开。要点击和截图的，等你回来再接着做。只锁屏、屏还亮着时，录制也不会断。",
                            "When your screen locks or goes to sleep, commands that agents run go on, and new ones can start. Agents that click or take screenshots go on when you're back. A recording goes on too, as long as the screen is only locked and still on.")),
            .init(title: L("意外退出后更会自己回来", "Comes back more reliably"),
                  detail: L("Offstage 短时间里连着意外退出，也会重新打开，虚拟屏和任务都留着。",
                            "Offstage also opens again when it quits unexpectedly several times in a row, and your virtual displays and tasks stay.")),
            .init(title: L("窗口更少闪过你的屏", "Fewer windows flash on your screen"),
                  detail: L("有程序启动很慢时，别的任务的窗口以前会在你的屏上停大半秒，现在几乎看不到。",
                            "While one program was slow to start, windows of other tasks could stay on your screen for over half a second. Now you hardly see them.")),
        ]),
        ReleaseNote(version: "0.10.7", month: 12, day: 30, items: [
            .init(title: L("快被 macOS 注销时会提醒", "A warning before macOS logs you out"),
                  detail: L("Mac 连着跑几十万次应用后，macOS 可能突然退出登录，没保存的内容会丢。现在离得还远就会提醒你重启，太近了就先不接新任务。",
                            "After a few hundred thousand app launches, macOS can suddenly log you out, and unsaved work is lost. Offstage now asks you to restart long before that, and starts no new tasks when it gets close.")),
            .init(title: L("Mac 很忙时也更稳", "Steadier on a busy Mac"),
                  detail: L("上一版没修干净的注销问题补上了。Offstage 意外退出后没能重新打开时，会再试几次，虚拟屏一直留着。",
                            "The last version didn't fully fix those logouts when the Mac was busy. This one does its part. And if Offstage can't reopen after it quits unexpectedly, it keeps trying while your virtual displays stay.")),
            .init(title: L("更多应用留在虚拟屏上", "More apps stay on the virtual display"),
                  detail: L("Agent 跑命令时打开的系统应用、Chrome 和网页小程序，不会再跑到你的屏上抢键盘。几秒就结束的命令也不再弹提示。",
                            "System apps, Chrome and web apps that an agent's command opens no longer show up on your screen or take the keyboard. Commands that end right away no longer show a notification.")),
        ]),
        ReleaseNote(version: "0.10.6", month: 12, day: 29, items: [
            .init(title: L("更新时任务不用停", "Tasks keep going through updates"),
                  detail: L("从下一次更新起，虚拟屏和上面的窗口都会留着，几秒后 Agent 接着做。Offstage 意外退出时也一样，会自己重新打开。",
                            "From the next update on, virtual displays and their windows stay, and agents go on a few seconds later. The same happens if Offstage quits unexpectedly. It opens again by itself.")),
            .init(title: L("大量跑测试更稳", "Steadier when agents run many tests"),
                  detail: L("Agent 连着跑很多测试后，macOS 可能突然退出登录。Offstage 引起的那部分修好了。接虚拟屏前也会先看系统撑不撑得住，接不了会说明现在的屏都给谁用着。",
                            "After an agent had run a great many tests, macOS could suddenly log you out. The part Offstage caused is fixed. It also checks first whether macOS can take another display, and if not, says who is using the ones you have.")),
            .init(title: L("旧虚拟屏可以自动清理", "Old displays can clear themselves"),
                  detail: L("点「清理」时选「以后自动清理」，输一次密码，以后就不用再管了。",
                            "Click Clear, choose Clear Automatically and enter your password once. After that you can forget about it.")),
        ]),
        ReleaseNote(version: "0.10.5", month: 12, day: 28, items: [
            .init(title: L("窗口不会再突然变小", "Windows no longer shrink"),
                  detail: L("开着台前调度时，虚拟屏接上或撤掉的那几秒里，从侧栏切到一个窗口，它可能一下缩得很小。现在不会了。",
                            "With Stage Manager on, a window you picked from the side while a virtual display was connecting or disconnecting could shrink to a tiny size. That no longer happens.")),
        ]),
        ReleaseNote(version: "0.10.4", month: 12, day: 26, items: [
            .init(title: L("旧截图会自动清理", "Old screenshots clear themselves"),
                  detail: L("Agent 测试时会存不少截图，以前一直留着，多了能占十几 GB。现在任务结束一天后自动删掉，任务录像保留 30 天。你自己录的视频一直都在。",
                            "Agents save a lot of screenshots while they test. These used to stay and could fill many gigabytes. Now they go a day after the task ends, and an agent's recordings after 30 days. Videos you record yourself stay.")),
            .init(title: L("任务不容易被打断", "Tasks keep going"),
                  detail: L("你截图时会盖住虚拟屏一小会儿，以前任务会因此停下，现在等一下就继续。某个应用卡住时，也不会再拖慢别的任务。",
                            "Taking a screenshot covers the virtual display for a moment, and that used to pause the task. Now it waits and goes on. An app that hangs no longer slows down the other tasks.")),
            .init(title: L("更轻，窗口也不乱闪", "Lighter, with fewer flashes"),
                  detail: L("Agent 操作时，Offstage 占用的处理器少了三成左右。应用自己挪动窗口时，基本不会再在你的屏幕上闪一下。",
                            "While an agent works, Offstage uses about a third less processor time. When an app moves its own window, you should hardly ever see it flash on your screen.")),
        ]),
        ReleaseNote(version: "0.10.3", month: 12, day: 26, items: [
            .init(title: L("虚拟屏固定成几档大小", "Displays now come in a few sizes"),
                  detail: L("有笔记本屏大小、1920 × 1080 和 2560 × 1440。以前 Agent 要多大就建多大，系统记下的旧屏越攒越多，接屏也越来越慢。现在现成的放得下就用现成的，任务之间也更容易接着用同一块屏。",
                            "They are the size of your laptop screen, 1920 × 1080 and 2560 × 1440. Agents used to get any size they asked for, so macOS kept collecting old displays and connecting got slower. Now a task takes a size that fits, and tasks can share a display more often.")),
            .init(title: L("最大化刚好铺满", "Maximized windows fit exactly"),
                  detail: L("应用在虚拟屏上最大化后，大小和你选的那一档完全一样，不会再高出一截。",
                            "An app you maximize on a virtual display is now exactly the size you picked, not a little taller.")),
        ]),
        ReleaseNote(version: "0.10.2", month: 12, day: 26, items: [
            .init(title: L("鼠标不会再不见", "Your pointer no longer gets lost"),
                  detail: L("接着虚拟屏时，鼠标推到屏幕角落后会卡在那里，看着像消失了，要往回拉很远才出来。现在一拉就回来。",
                            "With a virtual display connected, pushing the pointer into the corner could leave it stuck there, almost out of sight, until you pulled it back a long way. Now it comes back at once.")),
            .init(title: L("Agent 借用窗口时不抢前台", "Borrowed apps stay out of your way"),
                  detail: L("你把开着的窗口交给 Agent 后，整个过程它都不会跳到前台，它新开的窗口也留在虚拟屏上。你点一下这个应用，它就马上让给你。菜单和存储、打开文件的面板，Agent 也能用了。",
                            "Hand an agent a window you have open and the app stays in the background until it's done, new windows included. Click the app and it's yours at once. Agents can now use menus and the open and save panels too.")),
            .init(title: L("一键清理旧虚拟屏", "Clear old displays in one click"),
                  detail: L("系统会记着每一块用过的虚拟屏，记多了接屏会变慢。攒到 30 块时会提醒你，点「清理」、输一次密码就好。",
                            "macOS remembers every virtual display it has seen, and connecting slows down as they pile up. Offstage tells you at 30. Click Clear and enter your password once.")),
        ]),
        ReleaseNote(version: "0.10.1", month: 12, day: 25, items: [
            .init(title: L("更轻，画面更清楚", "Lighter, with a clearer picture"),
                  detail: L("看 Agent 干活时，画面里动的东西不再有重影，电脑的负担也小了。录任务录像时，Offstage 占用的处理器只有原来的三成左右。",
                            "Things that move in the picture no longer leave a ghost, and watching an agent asks less of your Mac. While it records a task, Offstage uses about a third of the processor time it did.")),
            .init(title: L("画面更干净", "A cleaner view"),
                  detail: L("Agent 在操作时，画面外不再发蓝光，看名字旁边的蓝色指针就知道。画面里的背景也换成了虚拟屏自己的壁纸，默认和你的桌面一样。",
                            "No more blue glow while an agent works. A blue pointer beside the name says so. The picture now also shows the display's own wallpaper, by default the same as your desktop.")),
            .init(title: L("少了误提醒", "Fewer false warnings"),
                  detail: L("只接了几块屏就提示「虚拟屏太多」的问题修好了，现在系统真忙不过来时才提醒。",
                            "Offstage warned about too many displays with only a few connected. Now it does so only when macOS really can't keep up.")),
        ]),
        ReleaseNote(version: "0.10.0", month: 12, day: 25, items: [
            .init(title: L("Agent 跑测试不再打扰你", "Tests no longer interrupt you"),
                  detail: L("Agent 用一条命令跑测试，打开的窗口都留在虚拟屏上，不抢你的前台和键盘。面板里能看到它在跑什么，也能随时结束。应用弹出的对话框，Agent 也能自己处理。",
                            "An agent runs its tests with one command, and the windows they open stay on a virtual display, away from your front and keyboard. The panel shows what runs and lets you end it. Agents can answer an app's dialogs too.")),
            .init(title: L("有任务时也能退出和更新", "Quit and update while tasks run"),
                  detail: L("会先问你一句。确认后，任务打开的应用会关掉，没保存的内容不会保留。更新也可以等任务结束再装。",
                            "Offstage asks first. If you go ahead, the apps of the tasks close and unsaved work in them is lost. An update can also wait until the tasks end.")),
            .init(title: L("接很多块屏更稳", "Steadier with many displays"),
                  detail: L("反复接上、撤掉很多块虚拟屏时，系统可能会重启桌面。现在会重复使用撤下的屏，系统忙不过来时先不接新的。有的应用移到虚拟屏后会崩溃，也修好了。",
                            "Connecting and removing many virtual displays could make macOS restart the desktop. Offstage now reuses displays, and connects no more while the system is behind. Some apps crashed after moving to a virtual display. That's fixed too.")),
        ]),
        ReleaseNote(version: "0.9.0", month: 12, day: 24, items: [
            .init(title: L("「操作」像远程桌面一样能用", "Control works like a remote desktop"),
                  detail: L("点「操作」后，能在画面里点击、滚动、打字、用快捷键和拼音，应用不会跳到你的主屏，Cmd + Return 也不会再跑到主屏的窗口里。短按 Esc 归应用，长按才退出。",
                            "Click, scroll, type, use shortcuts and input methods right in the picture. The app stays off your screen, and Command-Return no longer goes to its window there. A short Esc goes to the app. Hold it to leave.")),
            .init(title: L("Agent 能用你已经开着的应用", "Agents can use apps you already have open"),
                  detail: L("把窗口交给 Agent 后，它能操作应用自己的界面，比如切换空间，不会抢你的前台。你一点这个应用，它就让给你。",
                            "Hand an agent a window and it can work the app's own interface, such as switching spaces, without taking the front. Turn to that app and it's yours at once.")),
            .init(title: L("虚拟屏能换背景", "Choose a display's background"),
                  detail: L("在「⋯」里选颜色或图片，录屏时更干净。你自己的壁纸不变。另外，铺满后窗口没占满的问题修好了。",
                            "Pick a color or an image from the ⋯ menu for cleaner recordings. Your own wallpaper stays as it is. Fill also fills the whole display now.")),
        ]),
        ReleaseNote(version: "0.8.3", month: 12, day: 24, items: [
            .init(title: L("快捷键、菜单和第一次点击都能用了", "Shortcuts, menus and first clicks work"),
                  detail: L("Agent 打开的应用会当自己在前台，Cmd 快捷键、弹出菜单、双击和右键都能测。你的前台和键盘不受影响。",
                            "Apps an agent opens now act as if they were in front, so it can test Command shortcuts, menus, double clicks and right clicks. You keep the front and your keyboard.")),
            .init(title: L("任务少停几次", "Tasks pause less often"),
                  detail: L("应用卡住几秒、想跳到前台但没成功、窗口被 Agent 拖大拖小，都不再让任务暂停。真的暂停时会说清原因。",
                            "A task no longer pauses when its app hangs for a few seconds, tries to come forward and fails, or when the agent resizes a window. When it does pause, it says why.")),
            .init(title: L("虚拟屏不再限 16 块", "No more 16-display limit"),
                  detail: L("想开多少块都行，测试中连开 60 块没问题。用完的记得关，很多块一起撤走时打字会卡几秒。",
                            "Open as many as you like. 60 worked in our tests. Close the ones you no longer need. When many go away at once, typing can stall for a few seconds.")),
        ]),
        ReleaseNote(version: "0.8.2", month: 12, day: 24, items: [
            .init(title: L("触发角恢复正常", "Hot corners work again"),
                  detail: L("虚拟屏会避开你设了触发角的屏幕角，鼠标滑到右下角可以照常息屏。",
                            "Virtual displays now stay away from the screen corners you gave an action, so moving the pointer there works as usual.")),
            .init(title: L("在用的虚拟屏不再跳动", "Displays in use stay put"),
                  detail: L("别的任务接入或撤走虚拟屏时，正在用的那块位置和坐标都不变，测试不受影响。",
                            "When another task connects or removes a virtual display, the ones in use keep their place and coordinates, so running tests aren't affected.")),
            .init(title: L("录像不再变黑", "No more black recordings"),
                  detail: L("先后用过几块虚拟屏后，录像可能全黑，也不报错。这个问题修好了。",
                            "After several virtual displays had come and gone, recordings could turn out black without an error. That's fixed.")),
        ]),
        ReleaseNote(version: "0.8.1", month: 12, day: 23, items: [
            .init(title: L("启动 Chrome 不再崩溃", "No more crash when Chrome starts"),
                  detail: L("Agent 打开 Chrome 时，Offstage 不会再意外退出。虚拟屏接入或撤走后，你的窗口也会回到原位。",
                            "Offstage no longer quits when an agent opens Chrome. Your windows also return to their places after a virtual display comes or goes.")),
            .init(title: L("新窗口跟着任务走", "New windows stay with the task"),
                  detail: L("应用自己打开的弹窗、新文稿和另一个 Profile 会进到虚拟屏，任务不用因此暂停。",
                            "Popups, new documents and extra browser profiles go to the task's display, so the task doesn't have to pause.")),
            .init(title: L("屏幕少闪几次", "Your screens flicker less"),
                  detail: L("任务结束后，虚拟屏留 10 分钟给下一个任务用，设置里可以改。同时能开的虚拟屏从 3 块增加到 16 块。",
                            "A virtual display stays for 10 minutes so the next task can reuse it. You can change that in Settings. Up to 16 displays can run at once, instead of 3.")),
        ]),
        ReleaseNote(version: "0.8.0", month: 12, day: 22, items: [
            .init(title: L("Agent 抢不走你的键盘", "Your keyboard stays yours"),
                  detail: L("任务运行时，它打开的应用跳不到前台，也收不到你打的字。任务结束后恢复正常。",
                            "While a task runs, the apps it opens can't jump to the front or receive what you type. They work normally again when it ends.")),
            .init(title: L("所有画面都在一个窗口里", "Everything in one window"),
                  detail: L("虚拟屏和 Agent 任务放在一起看。点画面放大，也能缩成小窗放在一边，不影响你打字。",
                            "Watch your virtual displays and agent tasks side by side. Click a picture to enlarge it, or shrink it to a small window that never takes your keyboard.")),
            .init(title: L("任务结束时停顿更短", "Shorter pauses when a task ends"),
                  detail: L("虚拟屏撤走时，打字的停顿比以前短。接入虚拟屏时仍可能停顿一下。",
                            "Typing pauses for less time when a virtual display goes away. You may still notice a short pause when one connects.")),
        ]),
        ReleaseNote(version: "0.7.2", month: 12, day: 21, items: [
            .init(title: L("拖动只读预览", "Move the read-only preview"),
                  detail: L("拖动标题栏、画面或底栏就能移开预览窗，同时还能在原窗口打字。",
                            "Drag the title, picture or bottom bar to move the preview while you keep typing in your app.")),
            .init(title: L("减少预览时的误暂停", "Fewer unexpected pauses"),
                  detail: L("Offstage 会等系统共享标记显示完整，遇到应用对话框时仍会暂停自动操作。",
                            "Offstage gives the macOS sharing indicator time to appear and still pauses automation for app dialogs.")),
        ]),
        ReleaseNote(version: "0.7.1", month: 12, day: 21, items: [
            .init(title: L("全新柔光图标", "A new app icon"),
                  detail: L("深蓝底上的光圈托起一扇小窗，在访达、快速设置和任务提醒中都能认出 Offstage。",
                            "Look for a small window over a soft glow on deep blue in Finder, Quick Setup and task banners.")),
            .init(title: L("菜单栏图标更醒目", "Easier to spot in the menu bar"),
                  detail: L("圆形和小窗放大后与旁边的图标更齐整，菜单栏占用的空间不变。",
                            "The circle and window now line up with nearby icons without taking up more menu bar space.")),
        ]),
        ReleaseNote(version: "0.7.0", month: 12, day: 21, items: [
            .init(title: L("快速设置", "Quick Setup"),
                  detail: L("检查系统权限，一键安装命令行和所选的 Skill，再确认 Agent 能连上 Offstage。",
                            "Check permissions, install the CLI and selected skills in one click, and verify the connection to Offstage.")),
            .init(title: L("查看 Agent 正在做什么", "See what your agent is doing"),
                  detail: L("点击任务提醒即可只读预览，继续在原窗口打字。也可以在设置里选择仅菜单栏提醒。",
                            "Click the task banner to watch while you keep typing in your app. Choose Menu bar only in Settings to hide banners.")),
            .init(title: L("从总览关闭窗口", "Close windows from Overview"),
                  detail: L("在「这台 Mac」中点窗口右上角的 ×。有未存储的修改时，由原应用询问如何处理。",
                            "Click × on a window in This Mac. Its app handles any unsaved changes.")),
        ]),
        ReleaseNote(version: "0.6.0", month: 12, day: 19, items: [
            .init(title: L("鼠标留在看得见的屏幕上", "Keep your pointer in view"),
                  detail: L("移动或拖动鼠标经过屏幕角落时，Offstage 会挡住通往虚拟屏的路径。",
                            "Offstage keeps your pointer on a visible screen when you move or drag across a corner next to a virtual display.")),
            .init(title: L("多个应用共用一块虚拟屏", "Reuse a display across apps"),
                  detail: L("连续测试多个应用时可以少接几次屏，还能等你停下打字再接入或移除虚拟屏。",
                            "Run several apps in sequence on one display and let your agent connect or disconnect it when you pause typing.")),
            .init(title: L("在后台打开应用", "Open apps in the background"),
                  detail: L("Agent 可以先检查应用是否支持后台启动，再把计算器、文本编辑或 Chrome 窗口打开到虚拟屏上。",
                            "Your agent can check for background launch support before opening Calculator, TextEdit or Chrome on a virtual display.")),
        ]),
        ReleaseNote(version: "0.5.2", month: 12, day: 18, items: [
            .init(title: L("虚拟桌面不再逐次确认", "No more prompts for desktop tasks"),
                  detail: L("同一 macOS 账户下的程序可直接请求查看、操作和录制指定窗口。请只运行你信任的程序。",
                            "Any app running under your macOS account can request to view, control and record a selected window. Run only apps you trust.")),
            .init(title: L("预览和录制不再误停", "More reliable previews and recordings"),
                  detail: L("Offstage 能识别 macOS 的屏幕共享指示器，遇到应用对话框时仍会暂停自动操作。",
                            "Offstage recognizes the macOS sharing indicator and still pauses automation for app dialogs.")),
            .init(title: L("由你交还控制权", "You decide when to hand back control"),
                  detail: L("手动暂停、接管或按 Esc 后，任务会等你在虚拟屏总览中点「交还 Agent」再继续。",
                            "After you pause a task, take over or press Esc, automation waits until you select Hand back in Display Overview.")),
        ]),
        ReleaseNote(version: "0.5.1", month: 12, day: 18, items: [
            .init(title: L("总览空闲时更省资源", "Lower CPU use in Display Overview"),
                  detail: L("窗口没变化时减少重复刷新。把总览最小化后，只读预览会暂停，录制和后台任务照常继续。",
                            "Display Overview refreshes less when windows stay still. Minimize it to pause read-only previews while recordings and background tasks continue.")),
            .init(title: L("从 VDRec 升级", "Upgrading from VDRec"),
                  detail: L("请在设置的「给 AI Agent 用」里安装新的命令行和技能，并把脚本里的命令改为 offstage。",
                            "Install the new command and skill in Settings → For AI Agents, then update your scripts to use offstage.")),
        ]),
        ReleaseNote(version: "0.5.0", month: 12, day: 18, items: [
            .init(title: L("你好，Offstage", "Meet Offstage"),
                  detail: L("把后台任务放到独立的虚拟桌面。原有录屏功能还在，命令行现在用 offstage。",
                            "Give background tasks a dedicated virtual desktop. Keep recording as before and use offstage for the command line.")),
            .init(title: L("随时接管，再交还", "Take over when needed"),
                  detail: L("在总览底部暂停任务、接管或交还。按 Esc 退出操作后，任务会等你确认再继续。",
                            "Pause, take over or hand back control in Display Overview. Press Esc to leave the task paused until you hand it back.")),
            .init(title: L("多轮测试共用一块屏", "Reuse one display"),
                  detail: L("同一程序的多轮测试可以连续使用一块虚拟屏，减少反复连接显示器时的闪动。",
                            "Run successive tests of one app on the same display to reduce desktop flashes between launches.")),
        ]),
        ReleaseNote(version: "0.4.1", month: 12, day: 14, items: [
            .init(title: L("一键铺满或分屏", "Fill or split a display"),
                  detail: L("在「操作」模式下，右下角的按钮能将单个窗口铺满虚拟屏，或将两个窗口左右等分。鼠标停在按钮上可以预览位置。",
                            "In Control, use the bottom-right button to fill the display with one window or split it between two. Hover to preview where each window will go.")),
            .init(title: L("一键还原布局", "Restore your layout"),
                  detail: L("点「还原」回到上一次排列前的位置和大小。单个窗口也可以双击标题栏来回切换。",
                            "Click Restore to bring back the previous window sizes and positions. You can also double-click a title bar to fill or restore a window.")),
        ]),
        ReleaseNote(version: "0.4.0", month: 12, day: 14, items: [
            .init(title: L("先建虚拟屏，随时再录", "Create a display and record when ready"),
                  detail: L("从菜单栏新建虚拟屏，先把窗口摆好。点「录制」才开始录，停止后桌面和窗口都保留。",
                            "Create a virtual display from the menu bar and arrange your windows. Click Record when ready. Stop keeps the display and its windows in place.")),
            .init(title: L("把窗口拖进虚拟屏", "Drag windows between displays"),
                  detail: L("在「虚拟屏总览」里拖动窗口、调整大小或平铺。也可以把本机窗口的标题栏拖到置顶监视窗里，随时移回本机。",
                            "Move, resize, or tile windows in Display Overview. You can also drag a window by its title bar onto a pinned monitor and send it back to your Mac later.")),
            .init(title: L("双击预览进入操作", "Double-click a preview to take control"),
                  detail: L("点进画面就能操作应用，按 Esc 回到预览。操作 Agent 正在录制的屏幕前会请你确认，Agent 会继续运行。",
                            "Click and type in the app, then press Esc to return to View. Offstage asks before you control an Agent recording. The agent keeps running.")),
        ]),
        ReleaseNote(version: "0.3.1", month: 12, day: 12, items: [
            .init(title: L("接外接显示器时不再挡鼠标", "No more lost pointer with external displays"),
                  detail: L("录制用的虚拟屏以前可能插到你两台显示器中间、把一台挤开，指针过去时会消失在看不见的屏上。现在它放在所有屏幕的右下角外面，你的显示器排列保持原样。",
                            "The virtual screen used for recording could land between two of your displays and push one aside, so the pointer vanished on its way across. It now sits outside the bottom-right corner of your screens, and your display arrangement stays as it was.")),
        ]),
        ReleaseNote(version: "0.3.0", month: 12, day: 7, items: [
            .init(title: L("任何应用的窗口都能录", "Record a window of any app"),
                  detail: L("不再只认 ego lite：菜单栏里列出所有应用的窗口，agent 也能用 offstage 按应用、标题或窗口编号来录。",
                            "No longer just ego lite: the menu bar panel lists the windows of every app, and agents can pick one with offstage by app, title or window id.")),
            .init(title: L("几个窗口一起录，几段同时录，边录边看", "Several windows at once, several recordings at once, and a live view"),
                  detail: L("点行首的圆环多选窗口，会并排摆在一块虚拟屏上一起录；可以同时录好几段；面板里直接看得到每段正在录的画面，点一下开成浮在上面的监视窗。",
                            "Click the rings to pick several windows and record them side by side on one virtual screen. Recordings can run at the same time. The panel shows each one live; click the picture for a floating monitor window.")),
            .init(title: L("文件更小、能录声音、英文界面", "Smaller files, sound, and English"),
                  detail: L("设置里可选 HEVC 或 1 倍像素，文件小很多；能把应用的声音录进去；系统语言不是中文时界面显示英文。",
                            "Settings has HEVC or 1× pixels for much smaller files, and can record the app's sound. The interface is in English unless your system language is Chinese.")),
        ]),
        ReleaseNote(version: "0.2.2", month: 12, day: 4, items: [
            .init(title: L("更新后告诉你改了什么", "See what changed after an update"),
                  detail: L("装好新版本后，菜单栏面板顶上会提示，点开就能看这一版改了什么；设置里的「更新记录」随时能看全部。",
                            "After an update, the menu bar panel shows a line at the top; click it to see what's new. Release Notes in Settings lists every version.")),
            .init(title: L("录藏着的空间时少动你的指针", "Less pointer movement when opening a hidden space"),
                  detail: L("你的指针停在 ego 窗口上时一点不动；不在的话只借半秒左右，马上放回原处。",
                            "If your pointer is over an ego window it doesn't move at all; otherwise it is borrowed for about half a second and put back.")),
        ]),
        ReleaseNote(version: "0.2.1", month: 12, day: 4, items: [
            .init(title: L("ego 的空间总览开着时也能录", "Works while ego's Spaces overview is open"),
                  detail: L("以前总览开着，agent 空间开不成窗口、录不了；现在直接用开着的总览，用完也不替你关。",
                            "An open overview used to stop agent spaces from opening in a window. Offstage now uses the open overview and leaves it open.")),
            .init(title: L("空间多也找得到", "Finds spaces further down the overview"),
                  detail: L("要录的空间排在总览下面时，会先滚过去再打开。",
                            "When the space is below the visible part of the overview, Offstage scrolls to it first.")),
        ]),
        ReleaseNote(version: "0.2.0", month: 12, day: 4, items: [
            .init(title: L("自动更新", "Automatic updates"),
                  detail: L("每小时检查一次，新版本先在后台下好，装之前问你；录制中不会打扰。",
                            "Offstage checks every hour, downloads a new version in the background and asks before installing. It never interrupts a recording.")),
            .init(title: L("更新后不用重新授权", "Permissions survive updates"),
                  detail: L("换成固定的签名，以后更新，「屏幕录制」「辅助功能」都还在。",
                            "Releases are now signed with one fixed certificate, so Screen Recording and Accessibility stay granted after an update.")),
        ]),
        ReleaseNote(version: "0.1.2", month: 12, day: 4, items: [
            .init(title: L("看得到 agent 装好没有", "See which agents are set up"),
                  detail: L("设置里逐行显示命令行和每个 agent 的说明装好没有。",
                            "Settings shows, line by line, whether the command and each agent's instructions are installed.")),
        ]),
        ReleaseNote(version: "0.1.1", month: 12, day: 4, items: [
            .init(title: L("按笔记本屏幕的大小录", "Record at the laptop screen's size"),
                  detail: L("窗口默认和这台 Mac 的笔记本屏幕一样大，合盖接外接屏时也一样。",
                            "By default the window is as large as this Mac's built-in screen, even with the lid closed and an external display.")),
        ]),
        ReleaseNote(version: "0.1.0", month: 12, day: 3, items: [
            .init(title: L("第一版", "First version"),
                  detail: L("在菜单栏里选 ego 窗口或 agent 空间就能录，ego 画的蒙层和 agent 鼠标都录得到；agent 也能用 offstage 命令自己录。",
                            "Pick an ego window or agent space in the menu bar and record it, including ego's overlay and agent cursor. Agents can record on their own with the offstage command.")),
        ]),
    ]

    /// 按版本号逐段比，"0.10.0" 在 "0.9.3" 之后
    static func compare(_ a: String, _ b: String) -> Int {
        func parts(_ v: String) -> [Int] {
            let n = v.split(separator: ".").prefix(3).map { Int($0.prefix { $0.isNumber }) ?? 0 }
            return n + Array(repeating: 0, count: 3 - n.count)
        }
        for (x, y) in zip(parts(a), parts(b)) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    static func note(_ version: String) -> ReleaseNote? { notes.first { compare($0.version, version) == 0 } }

    /// from 之后、到 to 为止的版本，新的在前；from 不知道时只给 to 这一版
    static func between(_ from: String?, _ to: String) -> [ReleaseNote] {
        notes.filter { n in
            guard compare(n.version, to) <= 0 else { return false }
            guard let from else { return compare(n.version, to) == 0 }
            return compare(n.version, from) > 0
        }
    }
}

@MainActor
final class ChangelogModel: ObservableObject {
    static let shared = ChangelogModel()
    /// 看过的最新版本
    static let seenKey = "changelog.seen"

    enum Shown: Equatable {
        /// 从 from 升上来之后改了什么；from 为 nil：从还没有更新说明的版本（0.2.0、0.2.1）升上来
        case update(from: String?)
        case all
    }
    struct Pending: Equatable { let from: String? }

    let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? Changelog.notes[0].version
    /// 更新了、还没看过
    @Published var pending: Pending?
    /// 更新记录页里放什么
    @Published var shown: Shown = .all

    func launch() {
        let d = UserDefaults.standard
        if let seen = d.string(forKey: Self.seenKey) {
            settle(from: seen)
        } else if d.object(forKey: "SULastCheckTime") != nil {
            // 还没记过版本、但 Sparkle 查过更新：是从 0.2.0、0.2.1 升上来的，只说这一版
            settle(from: nil)
        } else {
            record()  // 全新安装（或本机自己打的包）只记下版本
        }
    }

    private func settle(from seen: String?) {
        if let seen, Changelog.compare(current, seen) <= 0 { return }  // 重装同一版或降级
        guard !Changelog.between(seen, current).isEmpty else { record(); return }
        pending = Pending(from: seen)
    }

    func showUpdate() {
        if let pending { shown = .update(from: pending.from) }
    }

    func showAll() { shown = .all }

    /// 有人关掉了更新说明，或点了提示条上的 ×：这一版算看过
    func record() {
        pending = nil
        let d = UserDefaults.standard
        if let seen = d.string(forKey: Self.seenKey), Changelog.compare(current, seen) <= 0 { return }
        d.set(current, forKey: Self.seenKey)
    }
}

/// 设置里的更新记录。刚更新完时先只看这一版，看过就不再提醒。
struct ChangelogPage: View {
    @ObservedObject private var model = ChangelogModel.shared
    let back: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Key(symbol: "chevron.left", kind: .quiet, label: L("返回", "Back"), text: L("返回", "Back"), id: "changelog.back") { model.record(); back() }.padding(.leading, -12)
                Spacer()
                if isUpdate { Key(symbol: nil, kind: .quiet, label: L("全部更新记录", "All release notes"), text: L("全部更新记录", "All release notes")) { model.record(); model.showAll() } }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { ForEach(notes) { section($0) } }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: isUpdate ? 220 : 380)
        }
    }

    private var isUpdate: Bool { if case .update = model.shown { true } else { false } }

    private var notes: [ReleaseNote] {
        switch model.shown {
        case .update(let from): Changelog.between(from, model.current)
        case .all: Changelog.notes
        }
    }

    private func section(_ n: ReleaseNote) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(n.version).font(.system(size: 14, weight: .semibold))
                Text(n.date).font(.system(size: 12)).foregroundStyle(Theme.text3)
            }.monospacedDigit().accessibilityAddTraits(.isHeader)
            ForEach(n.items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).fontWeight(.medium)
                    Text(item.detail).foregroundStyle(Theme.text2)
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
