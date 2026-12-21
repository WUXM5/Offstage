import AppKit
import SwiftUI
import OffstageKit

@main
struct OffstageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var clock = StatusClock.shared

    @Environment(\.openWindow) private var openWindow

    /// Keep the user's recording timer visible even when an agent is running.
    private var status: StatusIcon.State {
        if let mine = model.recordings.first(where: { !model.byAgent.contains($0.id) }) {
            return .recording(clockText(clock.now.timeIntervalSince(mine.startedAt)),
                              withAgent: !model.tasks.isEmpty || model.showDemo || !model.byAgent.isEmpty)
        }
        if !model.tasks.isEmpty || model.showDemo {
            return .tasks(model.tasks.count + (model.showDemo ? 1 : 0),
                          running: model.showDemo || model.tasks.contains { $0.phase == "running" },
                          recording: !model.recordings.isEmpty || model.tasks.contains(where: \.recording))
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
        .onChange(of: model.destination) {
            guard let destination = model.destination else { return }
            model.destination = nil
            NSApp.activate(ignoringOtherApps: true)
            switch destination {
            case .desktop: openWindow(id:"desktop")
            case .settings: openWindow(id:"settings")
            case .preview(let id): openWindow(id:"preview",value:id)
            }
        }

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
            let model = AppModel.shared
            let fresh = UserDefaults.standard.string(forKey: ChangelogModel.seenKey) == nil &&
                UserDefaults.standard.object(forKey: "SULastCheckTime") == nil
            let background = CommandLine.arguments.contains("--offstage-background")
            // A disk image must never replace the installed app's service or CLI.
            if Installer.temporaryCopy {
                if !background { model.setup.open(.location) }
                return
            }
            if let id = Bundle.main.bundleIdentifier,
               let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
                   $0.processIdentifier != getpid() && !$0.isTerminated && $0.isFinishedLaunching
               }) {
                if !background { running.activate() }
                NSApp.terminate(nil)
                return
            }
            // A CLI cold start must not consume the user's first Quick Setup.
            if fresh && background { UserDefaults.standard.set(true, forKey: SetupController.pendingKey) }
            ChangelogModel.shared.launch()
            model.launch()
            AppUpdater.shared.start()
            if !background && (fresh || model.setup.resuming || UserDefaults.standard.bool(forKey: SetupController.pendingKey)) {
                model.setup.open(model.setup.resuming ? .tools : .permissions)
            }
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

/// Folded O, agent task count, or recording status.
enum StatusIcon {
    enum State: Equatable {
        case idle(warn: Bool)
        case recording(String, withAgent: Bool)
        case agent(Int)
        case tasks(Int, running: Bool, recording: Bool)
    }

    static func image(_ state: State) -> NSImage {
        switch state {
        case .idle(let warn):
            return glyph(warn: warn)
        case .recording(let time, let withAgent):
            let img = pill(text: time, spark: withAgent, personal: true)
            img.accessibilityDescription = withAgent
                ? L("Offstage 正在录制，另有 Agent 任务", "Offstage is recording with agent activity")
                : L("Offstage 正在录制", "Offstage is recording")
            return img
        case .tasks(let n, let running, let recording):
            return taskPill(n, running: running, recording: recording)
        case .agent(let n):
            let img = pill(text: "\(n)", spark: true)
            img.accessibilityDescription = L("agent 正在用 Offstage 录制", "An agent is recording with Offstage")
            return img
        }
    }

    private static func mark(in rect: NSRect, color: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / 20, y: rect.height / 20)
        ctx.setFillColor(color.cgColor)
        for _ in 0..<2 {
            ctx.move(to: CGPoint(x: 2.3, y: 14.2))
            ctx.addQuadCurve(to: CGPoint(x: 1.4,y: 10.7),control: CGPoint(x: 1.4,y: 12.6))
            ctx.addLine(to: CGPoint(x: 1.4,y: 8.9))
            ctx.addCurve(to: CGPoint(x: 8.9,y: 1.4),control1: CGPoint(x: 1.4,y: 4.4),control2: CGPoint(x: 4.4,y: 1.4))
            ctx.addLine(to: CGPoint(x: 11.2,y: 1.4))
            ctx.addQuadCurve(to: CGPoint(x: 17.1,y: 4.5),control: CGPoint(x: 15.2,y: 1.4))
            ctx.addLine(to: CGPoint(x: 12.6,y: 7))
            ctx.addQuadCurve(to: CGPoint(x: 10.7,y: 6.4),control: CGPoint(x: 12,y: 6.4))
            ctx.addLine(to: CGPoint(x: 9.3,y: 6.4))
            ctx.addQuadCurve(to: CGPoint(x: 6.4,y: 9.3),control: CGPoint(x: 6.4,y: 6.4))
            ctx.addLine(to: CGPoint(x: 6.4,y: 11.9))
            ctx.closePath()
            ctx.fillPath()
            ctx.translateBy(x:20,y:20)
            ctx.scaleBy(x:-1,y:-1)
        }
    }

    private static func glyph(warn: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 19, height: 18), flipped: true) { _ in
            mark(in: NSRect(x: 0, y: 0, width: 18, height: 18),color: warn ? .labelColor : .black)
            if warn {
                NSColor(hex: 0xF9AC29).setFill()
                NSBezierPath(ovalIn:NSRect(x:13,y:0,width:6,height:6)).fill()
            }
            return true
        }
        img.isTemplate = !warn
        img.accessibilityDescription = warn ? L("Offstage 缺少权限", "Offstage needs permissions") : "Offstage"
        return img
    }

    private static func taskPill(_ n: Int, running: Bool, recording: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 88, height: 20), flipped: true) { rect in
            NSColor(hex:0x12243A).setFill()
            NSBezierPath(roundedRect:rect,xRadius:7,yRadius:7).fill()
            mark(in: NSRect(x:6,y:3,width:14,height:14),color:NSColor(hex:0xAFE6FF))
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize:11.5,weight:.semibold),.foregroundColor:NSColor.white]
            ("Agent" as NSString).draw(at:CGPoint(x:24,y:3),withAttributes:attrs)
            NSColor(hex:recording ? 0xFA5050 : running ? 0x52E1B5 : 0xFFC56C).setFill()
            NSBezierPath(ovalIn:NSRect(x:64,y:7,width:6,height:6)).fill()
            ("\(n)" as NSString).draw(at:CGPoint(x:74,y:3),withAttributes:attrs)
            return true
        }
        img.accessibilityDescription = L("Offstage · \(n) 个 Agent 任务","Offstage · \(n) agent tasks")
        return img
    }

    private static func pill(text: String, spark: Bool, personal: Bool = false) -> NSImage {
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let star = NSAttributedString(string: "✦", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: personal ? NSColor.white : NSColor(hex: 0x67E8F9)])
        let lead = spark ? star.size().width + 4 : 0
        let width = ceil(7 + lead + 6 + 4 + label.size().width + 8)
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8.5, yRadius: 8.5)
            NSColor(hex: personal ? 0xDC2626 : 0x151B22).setFill()
            shape.fill()
            if !personal {
                NSColor(hex: 0x0897B8).setStroke()
                shape.lineWidth = 1
                shape.stroke()
            }
            if spark {
                star.draw(at: NSPoint(x: 7, y: (18 - star.size().height) / 2))
            }
            (personal ? NSColor.white : NSColor(hex: 0xEF4444)).setFill()
            NSBezierPath(ovalIn: NSRect(x: 7 + lead, y: 6, width: 6, height: 6)).fill()
            label.draw(at: NSPoint(x: 7 + lead + 10, y: (18 - label.size().height) / 2))
            return true
        }
        img.isTemplate = false
        return img
    }
}
