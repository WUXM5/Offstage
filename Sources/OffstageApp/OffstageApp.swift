import AppKit
import SwiftUI
import OffstageKit

@main
struct OffstageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var clock = StatusClock.shared

    @Environment(\.openWindow) private var openWindow

    /// 自己在录的那段优先，菜单栏上一直看得到时间。
    private var status: StatusIcon.State {
        let mine = model.recordings.first { !model.byAgent.contains($0.id) } ?? model.recordings.first
        return StatusIcon.State(clock: mine.map { clockText(clock.now.timeIntervalSince($0.startedAt)) },
                                recording: mine != nil || model.tasks.contains(where: \.recording),
                                running: model.showDemo || model.tasks.contains { $0.phase == "running" },
                                tasks: model.tasks.count + (model.showDemo ? 1 : 0),
                                warn: !(model.axOK && model.screenOK) || model.tasks.contains { $0.phase == "attention" })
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
            }
        }

        Window("Offstage", id: "desktop") {
            StageView(state: model.desktop).environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1140, height: 752)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window(L("Offstage 设置", "Offstage Settings"), id: "settings") {
            SettingsView().environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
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
                if !background { model.setup.open() }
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
            // A CLI cold start must not consume the user's first setup window.
            if fresh && background { UserDefaults.standard.set(true, forKey: SetupController.pendingKey) }
            ChangelogModel.shared.launch()
            model.launch()
            AppUpdater.shared.start()
            if !background && (fresh || model.setup.resuming || UserDefaults.standard.bool(forKey: SetupController.pendingKey)) {
                model.setup.open()
            }
            for event in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeScreenNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keepControlsVisible(_:)), name: event, object: nil)
            }
        }
    }

    // 操作后台应用后，系统可能把新开的窗口放进它自己正在监看的屏。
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

/// 菜单栏图标。Agent 在操作时图形发光，在录时旁边是红色的时间，缺权限或等你处理时角上有个琥珀色的点。
enum StatusIcon {
    struct State: Equatable {
        var clock: String?
        var recording = false
        var running = false
        var tasks = 0
        var warn = false
    }

    static func image(_ state: State) -> NSImage {
        // 只有图形和数字时交给系统上色，跟着菜单栏深浅变
        let plain = !state.running && !state.recording && !state.warn
        let text = state.clock ?? (state.tasks > 1 ? "\(state.tasks)" : nil)
        let ink = NSColor.labelColor, red = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: 0xFF6A68) : NSColor(hex: 0xD02C32) }
        let label = text.map { NSAttributedString(string: $0, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: plain ? .black : state.clock == nil ? ink : red,
        ]) }
        // 光要留出边，图形的位置不变
        let edge: CGFloat = state.running ? 4 : 0
        let dot = state.recording && state.clock == nil
        let width = edge * 2 + 19 + (label.map { ceil($0.size().width) + 5 } ?? 0) + (dot ? 10 : 0)
        let img = NSImage(size: NSSize(width: width, height: 22), flipped: true) { _ in
            let glyph = NSRect(x: edge, y: 3, width: 19, height: 16)
            if state.running, let ctx = NSGraphicsContext.current?.cgContext {
                for blur in [7.0, 3.0] {
                    ctx.saveGState()
                    ctx.setShadow(offset: .zero, blur: blur, color: NSColor(hex: 0x5C96FF, alpha: 1).cgColor)
                    mark(in: glyph, color: ink, trimPadding: true)
                    ctx.restoreGState()
                }
            }
            mark(in: glyph, color: plain ? .black : ink, trimPadding: true)
            if state.warn {
                NSColor(hex: 0xFFAE28).setFill()
                NSBezierPath(ovalIn: NSRect(x: edge + 13.5, y: 2, width: 5.5, height: 5.5)).fill()
            }
            var x = edge * 2 + 19
            if dot {
                red.setFill()
                NSBezierPath(ovalIn: NSRect(x: x + 3, y: 8, width: 6, height: 6)).fill()
                x += 10
            }
            label?.draw(at: NSPoint(x: x + 4, y: (22 - (label?.size().height ?? 0)) / 2))
            return true
        }
        img.isTemplate = plain
        img.accessibilityDescription = describe(state)
        return img
    }

    private static func describe(_ s: State) -> String {
        var parts = ["Offstage"]
        if s.recording { parts.append(L("正在录制", "recording")) }
        if s.tasks > 0 { parts.append(L("\(s.tasks) 个 Agent 任务", s.tasks == 1 ? "1 agent task" : "\(s.tasks) agent tasks")) }
        if s.warn { parts.append(L("需要你看一下", "needs your attention")) }
        return parts.joined(separator: L("，", ", "))
    }

    private static func mark(in rect: NSRect, color: NSColor, trimPadding: Bool = false) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // Leave a transparent gap where the window crosses the disc.
        let disc = NSBezierPath()
        disc.appendArc(withCenter: NSPoint(x: 8.296, y: 11.598), radius: 6.5,
                       startAngle: -91.28, endAngle: -7.5, clockwise: true)
        disc.line(to: NSPoint(x: 11.1, y: 10.75))
        disc.appendArc(withCenter: NSPoint(x: 11.1, y: 7.8), radius: 2.95,
                       startAngle: 90, endAngle: 180)
        disc.close()

        let window = NSBezierPath(roundedRect: NSRect(x: 10, y: 3.3, width: 7.8, height: 5.6),
                                  xRadius: 1.3, yRadius: 1.3)
        window.lineWidth = 1.4

        // The standalone icon aligns by visible height. The compact task and
        // recording badges keep the padding of the original 20-point template.
        let outset = window.lineWidth / 2
        let source = trimPadding
            ? disc.bounds.union(window.bounds.insetBy(dx: -outset, dy: -outset))
            : NSRect(x: 0, y: 0, width: 20, height: 20)
        let scale = min(rect.width / source.width, rect.height / source.height)
        ctx.translateBy(x: rect.midX - source.midX * scale, y: rect.midY - source.midY * scale)
        ctx.scaleBy(x: scale, y: scale)
        color.setFill()
        disc.fill()
        color.setStroke()
        window.stroke()
    }
}
