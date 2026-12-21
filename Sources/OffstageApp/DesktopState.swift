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

enum DesktopPrompt: Identifiable {
    case create(WindowDrag?)
    case rename(String)
    case remove(String)
    case choose(WindowDrag)
    case agent(String, String, WindowDrag?, CGPoint?)

    var id: String {
        switch self {
        case .create: "create"
        case .rename: "rename"
        case .remove: "remove"
        case .choose: "choose"
        case .agent: "agent"
        }
    }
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
    @Published private(set) var local: [WindowInfo] = []
    @Published private(set) var thumbs: [Int: NSImage] = [:]
    @Published private(set) var layout: DesktopLayout?
    @Published private(set) var exposed = true
    private var approval: String?
    private var visible = false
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

    func open(id: String? = nil, create: Bool = false, control: Bool = false) {
        prompt = nil
        select(id ?? current ?? model.desktopIDs.first)
        if create { prompt = .create(nil) }
        else if control { enter() }
    }

    func select(_ id: String?) {
        viewOnly()
        current = id
        syncControl()
        expanded = false
        focused = nil
        updateLayout()
    }

    func enter() {
        guard let id = current else { return }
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
            if let movie = try await self.model.desktops.operate(op,on:item,window:window) {
                self.model.notice = L("已存入 ", "Saved to ") + movie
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
        thumbs.removeAll()
        local.removeAll()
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
        // @Published 即使重复写 nil 也会让整张总览重绘。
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
            let rows = await Task.detached { Windows.list() }.value
            guard !Task.isCancelled else { return }
            let busy = model.unavailableWindows
            let next = rows.filter { !busy.contains($0.id) }
            if local != next { local = next }
            let shots = await Snapshot.windows(next.map(\.id), width: 340)
            guard !Task.isCancelled else { return }
            let ids = Set(local.map(\.id))
            thumbs = thumbs.filter { ids.contains($0.key) }.merging(shots.mapValues {
                NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
            }) { $1 }
        }
    }

    func closeWindow(_ window: WindowInfo) {
        guard current == nil, prompt == nil, !model.busy, !model.unavailableWindows.contains(window.id),
              local.contains(window), closing.insert(window.id).inserted else { return }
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

    func create(size: String, name: String, with item: WindowDrag?) {
        run {
            let (w, h) = try AppModel.parseSize(size)
            let screen = try await self.model.recorder.createScreen(width: w, height: h)
            self.rename(screen.id, name)
            self.select(screen.id)
            self.enter()
            NSApp.activate(ignoringOtherApps: true)
            if let item {
                try await self.model.recorder.transfer(item.id, from: item.source, to: screen.id, at: nil)
                self.focused = item.id
            }
        }
    }

    func move(_ item: WindowDrag, to id: String?, point: CGPoint? = nil, original: CGRect? = nil) {
        guard item.source != id, item.source.flatMap(model.managed) == nil, id.flatMap(model.managed) == nil else { return }
        if let source = item.source, !canControl(source) { return }
        if let id, let session = agent(on: id), !canControl(id) {
            prompt = .agent(id, session, item, point)
            return
        }
        if let id, id == current, visible, !canControl(id), original == nil {
            model.notice = L("先切到「操作」再移入窗口", "Switch to Control to move windows here")
            return
        }
        run {
            try await self.model.recorder.transfer(item.id, from: item.source, to: id, at: point, original: original)
            if self.current == id { self.focused = item.id }
        }
    }

    func insert(_ item: WindowDrag) {
        guard let id = current, model.screens.contains(where: { $0.id == id }) else {
            prompt = .choose(item)
            return
        }
        move(item, to: id)
    }

    func arrange(on id: String, matching plan: DesktopArrangement? = nil, zoom window: Int? = nil) {
        run {
            guard self.canControl(id), self.prompt == nil, !self.model.busy else { return }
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
