import AppKit
import OffstageKit

/// 弹框等人回答时，Agent 的请求照样要有人答。在主队列的任务里直接弹，主队列就停在那里，所以改从运行循环里弹。
@MainActor
func aside<T: Sendable>(_ ask: @escaping @MainActor () -> T) async -> T {
    await withCheckedContinuation { done in
        RunLoop.main.perform { MainActor.assumeIsolated { done.resume(returning: ask()) } }
    }
}

/// 退出会结束正在跑的任务，更新会停掉录制和少数接不上的任务，先问一句。确认后任务打开的应用不肯退也会强制结束。
@MainActor
enum Ending {
    enum Reason { case quit, update }

    static func ask(_ reason: Reason, _ model: AppModel) -> Bool {
        let tasks = reason == .quit ? model.desktops.taskNames : model.desktops.tasksThatEnd
        let alert = NSAlert()
        alert.messageText = title(tasks: tasks)
        alert.informativeText = detail(reason, tasks: !tasks.isEmpty)
        let go = alert.addButton(withTitle: button(reason, tasks: !tasks.isEmpty))
        go.hasDestructiveAction = !tasks.isEmpty
        let stay = alert.addButton(withTitle: reason == .quit ? L("取消", "Cancel") : L("等结束后更新", "Update When Finished"))
        if !tasks.isEmpty {
            // 回车不能误结束任务
            go.keyEquivalent = ""
            stay.keyEquivalent = "\r"
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func title(tasks: [String]) -> String {
        if tasks.count == 1 { return L("“\(tasks[0])”正在使用虚拟屏", "“\(tasks[0])” is using a virtual display") }
        if tasks.count > 1 { return L("\(tasks.count) 个任务正在使用虚拟屏", "\(tasks.count) tasks are using virtual displays") }
        return L("正在录制", "Recording in progress")
    }

    static func detail(_ reason: Reason, tasks: Bool) -> String {
        if tasks {
            return reason == .quit
                ? L("退出会结束任务，并关闭任务打开的应用。没保存的内容会丢失。", "Quitting ends the task and closes the apps it opened. Unsaved changes are lost.")
                : L("更新要重新打开 Offstage，会结束任务，并关闭任务打开的应用。没保存的内容会丢失。", "Updating reopens Offstage. This ends the task and closes the apps it opened. Unsaved changes are lost.")
        }
        return L("现在更新会停止录制，并保存已录的视频。", "Updating now stops the recording and saves what was recorded.")
    }

    static func button(_ reason: Reason, tasks: Bool) -> String {
        if reason == .quit { return L("结束任务并退出", "End Tasks and Quit") }
        return tasks ? L("结束任务并更新", "End Tasks and Update") : L("停止并更新", "Stop and Update")
    }
}
