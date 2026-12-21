import AppKit
import ScreenCaptureKit
import SwiftUI
import OffstageKit

@MainActor
final class SetupController: NSObject, ObservableObject, NSWindowDelegate {
    enum Page: Int { case location, permissions, tools, connection, learn, about }
    unowned let model: AppModel
    @Published var page = Page.permissions
    @Published var selection = Set<String>()
    @Published var busy = false
    @Published var message: String?
    @Published var restartNeeded = false
    @Published var agentLesson = false
    @Published var copied = false
    private var window: NSWindow?
    private var returnPage: Page?
    private var ticket = UUID()
    static let pendingKey = "setup.firstManualLaunch"
    private let resumeKey = "setup.resumeTools"
    var resuming: Bool { UserDefaults.standard.bool(forKey:resumeKey) }

    init(model: AppModel) { self.model = model }

    func open(_ requested: Page) {
        model.refreshPermissions()
        model.refreshAgentStatus()
        ticket = UUID()
        busy = false
        message = nil
        agentLesson = false
        returnPage = nil
        selectedDefaults()
        let requested = model.locationRequired ? Page.location : requested
        let resume = resuming
        page = resume && !model.locationRequired ? .permissions : requested
        if page == .permissions || page == .tools {
            UserDefaults.standard.removeObject(forKey:Self.pendingKey)
            UserDefaults.standard.removeObject(forKey:resumeKey)
        }
        if window == nil {
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:702,height:470),
                             styleMask:[.titled,.closable,.fullSizeContentView],
                             backing:.buffered,defer:false)
            w.title = L("Offstage 快速设置","Offstage Quick Setup")
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.isRestorable = false
            w.delegate = self
            let host = NSHostingView(rootView:QuickSetup(controller:self).environmentObject(model))
            host.sizingOptions = []
            w.contentView = host
            w.center()
            window = w
        }
        resize()
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
        if resume && page == .permissions && model.screenOK && model.axOK {
            continueSetup()
        } else if page == .tools && model.cliInstalled { check(showResult:false) }
    }

    func selectedDefaults() {
        selection = Set(Installer.targets.filter { model.skillStates[$0.id] == .missing }.map(\.id))
    }

    func windowWillClose(_ notification: Notification) {
        if let panel = notification.object as? SetupMenuPanel, panel === launcher {
            launcher = nil
            model.panelVisible = false
            return
        }
        ticket = UUID()
        window = nil
        if Installer.temporaryCopy { NSApp.terminate(nil) }
    }

    func close() { window?.close() }

    func go(_ next: Page) {
        ticket = UUID()
        busy = false
        copied = false
        message = nil
        if next == .about { returnPage = page }
        page = next
        if next == .tools { model.refreshAgentStatus(); selectedDefaults() }
        resize()
    }

    func backFromAbout() {
        if let returnPage { go(returnPage) } else { close() }
    }

    private func resize() {
        guard let w = window else { return }
        let size = page == .about ? CGSize(width:345,height:380) : CGSize(width:702,height:470)
        w.setFrame(NSRect(x:w.frame.midX-size.width/2,y:w.frame.midY-size.height/2,width:size.width,height:size.height),
                   display:true,animate:w.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func refresh() {
        guard page == .permissions else { return }
        let previous = model.screenOK
        model.refreshPermissions()
        if !previous && model.screenOK { restartNeeded = true }
    }

    func requestScreen() {
        restartNeeded = true
        UserDefaults.standard.set(true,forKey:resumeKey)
        model.requestScreen()
        refresh()
    }

    func continueSetup() {
        refresh()
        guard !busy else { return }
        if restartNeeded { reopen(Bundle.main.bundleURL); return }
        guard model.screenOK && model.axOK, let number = window?.windowNumber, number > 0 else { return }
        // Ask macOS about the content picker while the person is still setting up.
        // Use only our own setup window, never the desktop or another app's pixels.
        busy = true
        let request = UUID()
        ticket = request
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                guard ticket == request else { return }
                guard let own = content.windows.first(where:{
                    $0.windowID == CGWindowID(number) && $0.owningApplication?.processID == getpid()
                }) else { throw OffstageError(L("未找到设置窗口，请重试。","Setup window unavailable. Try again.")) }
                let filter = SCContentFilter(desktopIndependentWindow:own)
                let config = SCStreamConfiguration()
                config.width = 12
                config.height = 8
                config.showsCursor = false
                _ = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
                guard ticket == request else { return }
                go(.tools)
            } catch {
                guard ticket == request else { return }
                busy = false
                message = L("未能预览设置窗口，请确认屏幕录制权限。","Check Screen Recording permission and try the setup preview again.")
            }
        }
    }

    func reopen(_ url: URL) {
        guard model.recorder.idle, !model.desktops.busy, !model.busy, model.tasks.isEmpty else {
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
            if !Installer.temporaryCopy { UserDefaults.standard.set(true,forKey:resumeKey) }
            try relaunch.run()
            NSApp.terminate(nil)
        } catch {
            UserDefaults.standard.removeObject(forKey:resumeKey)
            message = error.localizedDescription
        }
    }

    func install() {
        guard !busy else { return }
        let selected = Installer.targets.filter { selection.contains($0.id) && model.skillStates[$0.id] == .missing }
        do {
            try Installer.install(selected)
            model.refreshAgentStatus()
            check(showResult:true)
        } catch {
            model.refreshAgentStatus()
            message = error.localizedDescription
        }
    }

    func check(showResult: Bool) {
        let current = UUID()
        ticket = current
        busy = true
        message = nil
        Task {
            let connected = await Installer.connected()
            guard ticket == current else { return }
            model.refreshAgentStatus()
            model.cliConnected = connected
            busy = false
            if showResult { go(.connection) }
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text,forType:.string)
    }

    private var launcher: SetupMenuPanel?

    func dismissMenu() { launcher?.close() }

    func openMenu() {
        func statusButton(_ view: NSView) -> NSStatusBarButton? {
            if let button = view as? NSStatusBarButton { return button }
            for child in view.subviews {
                if let button = statusButton(child) { return button }
            }
            return nil
        }
        guard let screen = NSScreen.screens.first(where: { !VirtualScreen.owns($0) }) else { return }
        let visible = screen.visibleFrame
        let button = NSApp.windows.compactMap(\.contentView).compactMap(statusButton).first
        let anchor = button?.window?.frame.midX ?? visible.maxX
        close()
        // MenuBarExtra has no programmatic presentation API. On an explicit click
        // place the same MenuView under its status item, without global input.
        let host = NSHostingView(rootView:MenuView().environmentObject(model)
            .clipShape(RoundedRectangle(cornerRadius:12)))
        let size = host.fittingSize
        host.sizingOptions = []
        let h = min(visible.height - 10, max(116, size.height))
        let x = max(visible.minX + 6, min(visible.maxX - 350, anchor - 172))
        let panel = SetupMenuPanel(contentRect:NSRect(x:x,y:visible.maxY-h-2,width:344,height:h),
                                   styleMask:.borderless,backing:.buffered,defer:false)
        panel.isOpaque = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.delegate = self
        panel.contentView = host
        launcher = panel
        panel.makeKeyAndOrderFront(nil)
    }
}

private final class SetupMenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        if isVisible { close() }
    }
    override func cancelOperation(_ sender: Any?) { close() }
}
