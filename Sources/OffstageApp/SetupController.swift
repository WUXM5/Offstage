import AppKit
import ScreenCaptureKit
import SwiftUI
import OffstageKit

/// 首次使用：一页里两项权限、连接 Agent、看一次演示。
@MainActor
final class SetupController: NSObject, ObservableObject, NSWindowDelegate {
    unowned let model: AppModel
    @Published var busy = false
    @Published var message: String?
    @Published var restartNeeded = false
    /// 这次刚装好：提醒新开一个会话
    @Published var installed = false
    private var window: NSWindow?
    private var ticket = UUID()
    static let pendingKey = "setup.firstManualLaunch"
    private let resumeKey = "setup.resumeTools"
    var resuming: Bool { UserDefaults.standard.bool(forKey:resumeKey) }

    init(model: AppModel) { self.model = model }

    func open() {
        model.refreshPermissions()
        model.refreshAgentStatus()
        ticket = UUID()
        busy = false
        message = nil
        installed = false
        let resumed = resuming
        if !model.locationRequired {
            UserDefaults.standard.removeObject(forKey:Self.pendingKey)
            UserDefaults.standard.removeObject(forKey:resumeKey)
        }
        if window == nil {
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:520,height:620),
                             styleMask:[.titled,.closable,.fullSizeContentView],
                             backing:.buffered,defer:false)
            w.title = L("开始使用 Offstage","Get started with Offstage")
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.isRestorable = false
            w.delegate = self
            TallTitleBar.Probe.apply(w)
            let host = NSHostingView(rootView:QuickSetup(controller:self).environmentObject(model))
            // 内容画到窗口顶，标题栏的高度不再另算
            host.safeAreaRegions = []
            w.contentView = host
            w.setContentSize(host.fittingSize)
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
        if resumed, model.screenOK, model.axOK { verify {} }
        if model.cliInstalled { check() }
    }

    func windowWillClose(_ notification: Notification) {
        ticket = UUID()
        window = nil
        if Installer.temporaryCopy { NSApp.terminate(nil) }
    }

    func close() { window?.close() }

    func refresh() {
        let previous = model.screenOK
        model.refreshPermissions()
        if !previous && model.screenOK { restartNeeded = true }
    }

    func requestScreen() {
        restartNeeded = true
        // 从首次使用里去开的，重开后回到这里接着走
        if window != nil { UserDefaults.standard.set(true,forKey:resumeKey) }
        model.requestScreen()
        refresh()
    }

    /// Ask macOS about the content picker while the person is still setting up.
    /// Use only our own setup window, never the desktop or another app's pixels.
    private func verify(_ done: @escaping @MainActor () -> Void) {
        guard !busy, model.screenOK, model.axOK, let number = window?.windowNumber, number > 0 else { return }
        busy = true
        message = nil
        let request = UUID()
        ticket = request
        Task {
            do {
                // 窗口刚打开时系统的清单里还没有它，等它出现
                var found: SCWindow?
                for _ in 0..<15 where found == nil {
                    let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                    guard ticket == request else { return }
                    found = content.windows.first {
                        $0.windowID == CGWindowID(number) && $0.owningApplication?.processID == getpid()
                    }
                    if found == nil { try? await Task.sleep(for:.milliseconds(200)) }
                }
                guard let own = found else { throw OffstageError("") }
                let filter = SCContentFilter(desktopIndependentWindow:own)
                let config = SCStreamConfiguration()
                config.width = 12
                config.height = 8
                config.showsCursor = false
                _ = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
                guard ticket == request else { return }
                busy = false
                done()
            } catch {
                guard ticket == request else { return }
                busy = false
                message = L("读不到画面，请在系统设置里确认屏幕录制已打开。","Can’t read the screen. Check Screen Recording in System Settings.")
            }
        }
    }

    func demo() {
        verify { [weak self] in
            guard let self else { return }
            close()
            model.activity.tryExample()
        }
    }

    func reopen(_ url: URL) {
        guard model.recorder.restful, !model.desktops.busy, !model.busy, model.tasks.isEmpty else {
            message = L("请先结束任务、录制并移除虚拟屏。","Finish tasks and recordings and remove displays before restarting.")
            return
        }
        guard Bundle(url:url)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
            message = L("请先将 Offstage 拖入「应用程序」。","Drag Offstage to Applications first.")
            return
        }
        // Wait for the old process to relinquish the socket before Launch Services starts the new one.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath:"/bin/sh")
        relaunch.arguments = ["-c", #"i=0; while [ "$i" -lt 150 ]; do i=$((i+1)); if ! kill -0 "$1" 2>/dev/null; then exec /usr/bin/open "$2"; fi; sleep 0.1; done"#,
                              "offstage-reopen",String(getpid()),url.path]
        do {
            if window != nil, !Installer.temporaryCopy { UserDefaults.standard.set(true,forKey:resumeKey) }
            try relaunch.run()
            NSApp.terminate(nil)
        } catch {
            UserDefaults.standard.removeObject(forKey:resumeKey)
            message = error.localizedDescription
        }
    }

    /// 命令行，加上这台 Mac 上找得到的每个 Agent 的说明
    func install() {
        guard !busy else { return }
        do {
            try Installer.install(Installer.targets.filter { model.skillStates[$0.id] == .missing })
            installed = true
            message = nil
            model.refreshAgentStatus()
            check()
        } catch {
            model.refreshAgentStatus()
            message = error.localizedDescription
        }
    }

    func check() {
        Task {
            model.cliConnected = await Installer.connected()
            model.refreshAgentStatus()
        }
    }
}
