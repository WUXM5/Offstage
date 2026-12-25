import AppKit
import OffstageKit

/// 退出或更新会结束正在跑的任务，先问一句。确认后任务打开的应用不肯退也会强制结束。
@MainActor
enum Ending {
    enum Reason { case quit, update }
    /// 更新时已经问过，随后的退出不再问
    private(set) static var confirmed = false

    static func ask(_ reason: Reason, _ model: AppModel) -> Bool {
        let tasks = model.desktops.taskNames
        let alert = NSAlert()
        alert.messageText = title(tasks: tasks, recordings: model.recordings.count, screens: model.screens.count)
        alert.informativeText = detail(reason, tasks: !tasks.isEmpty, recordings: !model.recordings.isEmpty)
        let go = alert.addButton(withTitle: button(reason, tasks: !tasks.isEmpty, recordings: !model.recordings.isEmpty))
        go.hasDestructiveAction = !tasks.isEmpty
        let stay = alert.addButton(withTitle: reason == .quit ? L("取消", "Cancel") : L("等结束后更新", "Update When Finished"))
        if !tasks.isEmpty {
            // 回车不能误结束任务
            go.keyEquivalent = ""
            stay.keyEquivalent = "\r"
        }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        confirmed = reason == .update
        return true
    }

    static func title(tasks: [String], recordings: Int, screens: Int) -> String {
        if tasks.count == 1 { return L("“\(tasks[0])”正在使用虚拟屏", "“\(tasks[0])” is using a virtual display") }
        if tasks.count > 1 { return L("\(tasks.count) 个任务正在使用虚拟屏", "\(tasks.count) tasks are using virtual displays") }
        if recordings > 0 { return L("正在录制", "Recording in progress") }
        return L("还有 \(screens) 块常驻虚拟屏", screens == 1 ? "A standing display is connected" : "\(screens) standing displays are connected")
    }

    static func detail(_ reason: Reason, tasks: Bool, recordings: Bool) -> String {
        if tasks {
            return reason == .quit
                ? L("退出会结束任务，并关闭任务打开的应用。没保存的内容会丢失。", "Quitting ends the task and closes the apps it opened. Unsaved changes are lost.")
                : L("更新要重新打开 Offstage，会结束任务，并关闭任务打开的应用。没保存的内容会丢失。", "Updating reopens Offstage. This ends the task and closes the apps it opened. Unsaved changes are lost.")
        }
        return recordings ? L("现在更新会停止录制，并保存已录的视频。", "Updating now stops the recording and saves what was recorded.")
            : L("现在更新会移除虚拟屏，上面的窗口放回原处。", "Updating now removes them and puts their windows back.")
    }

    static func button(_ reason: Reason, tasks: Bool, recordings: Bool) -> String {
        if reason == .quit { return L("结束任务并退出", "End Tasks and Quit") }
        return tasks ? L("结束任务并更新", "End Tasks and Update") : recordings ? L("停止并更新", "Stop and Update") : L("更新", "Update")
    }
}
