import AppKit
import SwiftUI
import OffstageKit

struct WindowDrag: Hashable {
    let id: Int
    let source: String?
    init(_ id: Int, from source: String? = nil) {
        self.id = id
        self.source = source
    }
}

enum DesktopPrompt {
    case rename(String)
    case remove(String)
    case agent(String, String, WindowDrag?, CGPoint?)
}

/// 屏幕用 s 编号，只有临时录制用 r 编号。常驻屏启停录制时，选择、画面和布局都不重置。
@MainActor
final class DesktopState: ObservableObject {
    unowned let model: AppModel
    @Published private(set) var current: String?
    @Published private(set) var controlling = false
    @Published var prompt: DesktopPrompt?
    @Published var focused: Int?
    @Published var expanded = false
    @Published private(set) var closing: Set<Int> = []
    @Published private(set) var layout: DesktopLayout?
    @Published private(set) var exposed = true
    private var approval: String?
    private(set) var visible = false
    /// 主窗口里那块画面，缩放动画从它出发、落到它上面
    weak var picture: NSView?
    var pictureOnScreen: NSRect? {
        guard let picture, let window = picture.window, window.isVisible, picture.bounds.width > 1 else { return nil }
        return window.convertToScreen(picture.convert(picture.bounds, to: nil))
    }
    private var refresh: Task<Void, Never>?

    init(model: AppModel) { self.model = model }

    func agent(on id: String) -> String? {
        if let task = model.managed(id) { return task.id }
        guard let recording = model.recordingOn(id), model.byAgent.contains(recording.id) else { return nil }
        return recording.id
    }

    func canControl(_ id: String) -> Bool {
        if let task = model.managed(id) { return current == id && task.manual }
        return current == id && controlling && (agent(on: id) == nil || approval == agent(on: id))
    }

    func open(id: String?, control: Bool = false) {
        prompt = nil
        if current != id || id == nil { select(id) }
        if control, let id, !canControl(id) { enter() }
    }

    func select(_ id: String?) {
        viewOnly()
        current = id
        if !model.selected.isEmpty { model.selected = [] }
        syncControl()
        expanded = false
        focused = nil
        updateLayout()
    }

    func enter() {
        guard let id = current, id != AgentActivity.sample else { return }
        if let task = model.managed(id) { operate(.takeOver, on:task); return }
        if let session = agent(on: id) {
            prompt = .agent(id, session, nil, nil)
        } else { controlling = true }
    }

    func approve(_ id: String, session: String, item: WindowDrag?, point: CGPoint?) {
        guard agent(on: id) == session else { return }
        if current != id { select(id) }
        approval = session
        controlling = true
        if let item { move(item, to: id, point: point) }
    }

    func syncControl() {
        if let id = current, let task = model.managed(id), controlling != task.manual {
            controlling = task.manual
        }
    }

    func operate(_ op: DesktopService.OperatorAction, on item: DesktopOverview) {
        let window = focused
        run {
            do {
                if let movie = try await self.model.desktops.operate(op,on:item,window:window) {
                    self.model.say(L("录好了", "Recording saved"), file: URL(fileURLWithPath: movie))
                }
            } catch {
                // 没收干净时这块屏自己会写明原因，不再报一遍
                if op == .stop, self.model.managed(item.id)?.phase == "attention" { return }
                throw error
            }
            if op == .bringHere, let pid = item.layout.windows.first?.pid { self.finish(item.id, after: pid) }
        }
    }

    /// 存完或关掉之后应用一退出就接着收尾，不用再回来点。
    private func finish(_ id: String, after pid: pid_t) {
        Task {
            while let task = model.managed(id), task.needsPerson {
                if NSRunningApplication(processIdentifier: pid)?.isTerminated != false {
                    operate(.stop, on: task)
                    return
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    func viewOnly() {
        if let item = current.flatMap(model.managed), item.manual { model.desktops.leave(item) }
        approval = nil
        controlling = false
    }

    func appear() {
        visible = true
        updateLayout()
        reload()
    }

    // 暂时被遮住时保留选择和控制权。关闭窗口才走 disappear。
    func setExposed(_ value: Bool) {
        guard value != exposed else { return }
        exposed = value
        if value, visible {
            updateLayout()
            reload()
        } else {
            refresh?.cancel()
            refresh = nil
        }
    }

    func disappear() {
        visible = false
        viewOnly()
        refresh?.cancel()
        refresh = nil
        layout = nil
    }

    func sync() {
        if let id = current, !model.desktopIDs.contains(id) {
            prompt = nil
            select(model.desktopIDs.first)
        }
        guard visible else { return }
        syncControl()
        if let id = current, controlling, !canControl(id) { viewOnly() }
        updateLayout()
        reload()
    }

    func updateLayout() {
        let value = current.flatMap { model.managed($0)?.layout ?? model.recorder.layout($0) }
        if layout != value { layout = value }
        // @Published 即使重复写 nil 也会让整个主窗口重绘。
        if let focused, value?.windows.contains(where: { $0.id == focused }) == true { return }
        let next = value?.windows.first?.id
        if focused != next { focused = next }
    }

    func reload() {
        guard visible, exposed else { return }
        refresh?.cancel()
        refresh = Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            await model.refreshTargets()
        }
    }

    func closeWindow(_ window: WindowInfo) {
        guard current == nil, prompt == nil, !model.busy, !model.unavailableWindows.contains(window.id),
              model.targets.contains(where: { $0.window == window }), closing.insert(window.id).inserted else { return }
        let origin = NSApp.keyWindow
        model.notice = nil
        Task {
            defer { closing.remove(window.id); reload() }
            do {
                try await Task.detached(priority:.userInitiated) { try Windows.closeWindow(window) }.value
                // Keep the row until the original app actually closes its window.
                try? await Task.sleep(for:.milliseconds(260))
                guard visible, current == nil, NSApp.isActive, let origin, NSApp.keyWindow === origin,
                      !model.unavailableWindows.contains(window.id),
                      let item = try? Windows.find(WindowQuery(id:window.id)),
                      Windows.pid(of:item) == window.pid,
                      AX.children(item).contains(where: { AX.role($0) == kAXSheetRole }) else { return }
                // Only the user-initiated close can reveal the native save sheet.
                AXUIElementPerformAction(item,kAXRaiseAction as CFString)
                NSRunningApplication(processIdentifier:window.pid)?.activate()
            } catch { model.notice = error.localizedDescription }
        }
    }

    func rename(_ id: String, _ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        model.screenNames[id] = clean.isEmpty ? nil : String(clean.prefix(32))
    }

    /// 新建一块屏，带窗口时一起移进去，多个就排好。屏名先用第一扇窗的标题。
    func create(size: String? = nil, with items: [WindowDrag] = []) {
        guard items.allSatisfy({ $0.source.flatMap(model.managed) == nil }) else { return }
        let name = items.first.flatMap { item in model.targets.first { $0.window?.id == item.id }?.title } ?? ""
        run {
            let (w, h) = try AppModel.parseSize(size ?? self.model.size)
            let screen = try await self.model.recorder.createScreen(width: w, height: h)
            self.rename(screen.id, name)
            self.select(screen.id)
            for item in items {
                try await self.model.recorder.transfer(item.id, from: item.source, to: screen.id, at: nil)
            }
            if items.count > 1 { try await self.model.recorder.arrangeWindows(on: screen.id) }
            self.focused = items.first?.id
            // 多出一块屏时系统会重排前台，主窗口可能被别的应用盖住
            if self.visible { NSApp.activate(ignoringOtherApps: true) }
        }
    }

    /// 选中的窗口移到幕后：只有一块自己的屏、又只选了一扇，就进那块屏；否则新建一块。
    func moveOffstage() {
        let items = model.selectedItems.compactMap(\.window).map { WindowDrag($0.id) }
        guard !items.isEmpty else { return }
        model.selected = []
        if items.count == 1, model.screens.count == 1, let own = model.screens.first?.id, agent(on: own) == nil {
            select(own)
            move(items[0], to: own)
        } else { create(with: items) }
        model.present(.desktop)
    }

    /// 一扇窗放回这台 Mac
    func sendHome(_ window: DesktopWindow, from id: String) {
        guard model.managed(id) == nil, agent(on: id) == nil || canControl(id) else { return }
        run { try await self.model.recorder.transfer(window.id, from: id, to: nil, at: nil) }
    }

    func move(_ item: WindowDrag, to id: String?, point: CGPoint? = nil, original: CGRect? = nil) {
        guard item.source != id, item.source.flatMap(model.managed) == nil, id.flatMap(model.managed) == nil else { return }
        if let source = item.source, !canControl(source) { return }
        if let id, let session = agent(on: id), !canControl(id) {
            prompt = .agent(id, session, item, point)
            return
        }
        run {
            try await self.model.recorder.transfer(item.id, from: item.source, to: id, at: point, original: original)
            guard let id, self.current == id else { return }
            // 刚移进来的放在最前面，不然可能被屏里原来的窗口盖住
            _ = self.model.recorder.adjustWindow(item.id, on: id, raise: true)
            self.focused = item.id
        }
    }

    func arrange(on id: String, matching plan: DesktopArrangement? = nil, zoom window: Int? = nil) {
        run {
            guard self.agent(on: id) == nil || self.canControl(id), self.prompt == nil, !self.model.busy else { return }
            try await self.model.recorder.arrangeWindows(on: id, matching: plan, zoom: window)
        }
    }

    func focus(_ window: DesktopWindow) {
        guard let current, canControl(current) else { return }
        if model.managed(current) != nil { focused = window.id; return }
        if model.recorder.adjustWindow(window.id, on: current, raise: true) {
            focused = window.id
            updateLayout()
        }
    }

    func run(_ action: @escaping @MainActor () async throws -> Void) {
        model.notice = nil
        Task {
            do { try await action() } catch { model.notice = error.localizedDescription }
            updateLayout()
        }
    }
}
