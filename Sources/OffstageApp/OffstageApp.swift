import AppKit
import SwiftUI
import OffstageKit

@main
struct OffstageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var clock = StatusClock.shared

    /// 菜单栏上显示什么：人自己在录优先（红底计时），其次是 agent 在录（深色底、几路），平时是一块小屏
    private var status: StatusIcon.State {
        if let mine = model.recordings.first(where: { !model.byAgent.contains($0.id) }) {
            return .recording(clockText(clock.now.timeIntervalSince(mine.startedAt)))
        }
        if !model.recordings.isEmpty { return .agent(model.recordings.count) }
        return .idle(warn: !(model.axOK && model.screenOK))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(model)
        } label: {
            Image(nsImage: StatusIcon.image(status))
        }
        .menuBarExtraStyle(.window)

        Window(L("虚拟屏总览", "Display Overview"), id: "desktop") {
            DesktopView(state: model.desktop).environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1060, height: 670)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window(L("Offstage 设置", "Offstage Settings"), id: "settings") {
            SettingsView().environmentObject(model)
        }
        .windowResizability(.contentSize)

        Window(L("更新说明", "What’s New"), id: "changelog") {
            ChangelogView()
        }
        .windowResizability(.contentSize)

        // 监视窗：每段录制、每块虚拟屏各开各的；只在点了小画面时开，下次启动不恢复
        WindowGroup(id: "preview", for: String.self) { $id in
            if let id { PreviewView(id: id).environmentObject(model) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 720, height: 435)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.stopControl() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            ChangelogModel.shared.launch()
            AppModel.shared.launch()
            AppUpdater.shared.start()
            for event in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeScreenNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keepControlsVisible(_:)), name: event, object: nil)
            }
        }
    }

    // 操作后台应用后，系统可能把新开的监视窗放进它自己正在监看的屏。
    @MainActor @objc private func keepControlsVisible(_ note: Notification) {
        guard let window = note.object as? NSWindow, window.canBecomeKey, window.sheetParent == nil,
              let screen = window.screen, VirtualScreen.owns(screen) else { return }
        let real = NSScreen.screens.filter { !VirtualScreen.owns($0) }
        guard let target = real.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? real.first else { return }
        let frame = target.visibleFrame
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
    }

    /// 退出前把在录的停好（视频存完整）、窗口放回原处；不然窗口会被系统随手挪到别的屏上。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let recorder = AppModel.shared.recorder
            guard !recorder.idle || AppModel.shared.desktops.busy else { return .terminateNow }
            Task {
                guard await AppModel.shared.desktops.shutdown() else {
                    AppModel.shared.notice = L("虚拟屏上仍有未退出的任务。请先处理未保存的文稿或结束测试进程，再退出。",
                                               "A task still needs its display. Resolve unsaved documents or stop its test process before quitting.")
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
                await recorder.shutdown()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }
}

/// 菜单栏上的图标。平时是前后两块小屏（模板图，跟着菜单栏的明暗走；缺权限时右上角多一个琥珀色的点）；
/// 人自己在录是红底胶囊带计时；只有 agent 在录是深色胶囊：✦、红点、几路。
enum StatusIcon {
    enum State: Equatable {
        case idle(warn: Bool)
        case recording(String)
        case agent(Int)
    }

    static func image(_ state: State) -> NSImage {
        switch state {
        case .idle(let warn):
            return glyph(warn: warn)
        case .recording(let time):
            let img = pill(text: time, spark: false)
            img.accessibilityDescription = L("Offstage 正在录制", "Offstage is recording")
            return img
        case .agent(let n):
            let img = pill(text: "\(n)", spark: true)
            img.accessibilityDescription = L("agent 正在用 Offstage 录制", "An agent is recording with Offstage")
            return img
        }
    }

    /// 和 App 图标同一个图形的最简形态：后面一块空心的屏（左上角一个录制点），前面一块实心的屏。右上角空着，留给缺权限时的琥珀色点。
    private static func glyph(warn: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 19, height: 16), flipped: true) { _ in
            // 不是模板图时自己上色：画的时候取当时菜单栏的前景色
            let ink = warn ? NSColor.labelColor : NSColor.black
            ink.setStroke()
            ink.setFill()
            let back = NSBezierPath()
            back.move(to: NSPoint(x: 3.45, y: 10.3))
            back.line(to: NSPoint(x: 3.3, y: 10.3))
            back.curve(to: NSPoint(x: 1.45, y: 8.45), controlPoint1: NSPoint(x: 2.28, y: 10.3), controlPoint2: NSPoint(x: 1.45, y: 9.47))
            back.line(to: NSPoint(x: 1.45, y: 3.35))
            back.curve(to: NSPoint(x: 3.3, y: 1.5), controlPoint1: NSPoint(x: 1.45, y: 2.33), controlPoint2: NSPoint(x: 2.28, y: 1.5))
            back.line(to: NSPoint(x: 10.8, y: 1.5))
            back.curve(to: NSPoint(x: 12.65, y: 3.35), controlPoint1: NSPoint(x: 11.82, y: 1.5), controlPoint2: NSPoint(x: 12.65, y: 2.33))
            back.line(to: NSPoint(x: 12.65, y: 4.65))
            back.lineWidth = 1.65
            back.lineCapStyle = .round
            back.lineJoinStyle = .round
            back.stroke()
            NSBezierPath(ovalIn: NSRect(x: 3.35, y: 3.25, width: 3, height: 3)).fill()
            NSBezierPath(roundedRect: NSRect(x: 5.95, y: 7.15, width: 11.4, height: 8.15), xRadius: 2.15, yRadius: 2.15).fill()
            if warn {
                NSColor(hex: 0xD97706).setFill()
                NSBezierPath(ovalIn: NSRect(x: 12.5, y: 0, width: 6.5, height: 6.5)).fill()
            }
            return true
        }
        img.isTemplate = !warn
        img.accessibilityDescription = warn ? L("Offstage 缺少权限", "Offstage needs permissions") : "Offstage"
        return img
    }

    private static func pill(text: String, spark: Bool) -> NSImage {
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let star = NSAttributedString(string: "✦", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor(hex: 0x67E8F9)])
        let lead = spark ? star.size().width + 4 : 0
        let width = ceil(7 + lead + 6 + 4 + label.size().width + 8)
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8.5, yRadius: 8.5)
            NSColor(hex: spark ? 0x151B22 : 0xDC2626).setFill()
            shape.fill()
            if spark {
                NSColor(hex: 0x0897B8).setStroke()
                shape.lineWidth = 1
                shape.stroke()
                star.draw(at: NSPoint(x: 7, y: (18 - star.size().height) / 2))
            }
            (spark ? NSColor(hex: 0xEF4444) : NSColor.white).setFill()
            NSBezierPath(ovalIn: NSRect(x: 7 + lead, y: 6, width: 6, height: 6)).fill()
            label.draw(at: NSPoint(x: 7 + lead + 10, y: (18 - label.size().height) / 2))
            return true
        }
        img.isTemplate = false
        return img
    }
}
