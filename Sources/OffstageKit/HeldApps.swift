import AppKit

/// An app of the user's own that is being operated on a virtual screen. If it came to the front,
/// its window on the user's screen would come along, and what the user types next would go there.
struct HeldApp {
    let birth: ProcessBirth
    var window: Int
    /// The task that borrowed it, or nil when the user operates it in the Offstage window.
    let task: UUID?
    /// Its window on the user's own screens. It gets that one back, so that the Dock or ⌘Tab leads the user to it.
    var previous: AXUIElement?
}

extension DesktopService {
    /// Keep an app away from the front and tell it that this window is active.
    /// False when the front cannot be protected. The app then stays as it was.
    @discardableResult
    package func hold(_ pid: pid_t, window: Int, for task: UUID? = nil) async -> Bool {
        guard let birth = ProcessBirth(pid), !FrontProcess.holdsFront(pid) else { return false }
        if reach == nil { reach = ReachWatch { [weak self] in self?.reached($0) } }
        // Without it the user could not get back to the app.
        guard reach != nil else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let previous = held[pid].map(\.previous) ?? Self.usersWindow(app)
        held[pid] = HeldApp(birth: birth, window: window, task: task, previous: previous)
        await syncFocus()
        guard held[pid] != nil else { return false }
        guard focus.state == "active", FrontProcess.tell(pid, active: true, window: window) else { drop([pid]); await syncFocus(); return false }
        for step in 0..<20 {
            try? await Task.sleep(for: .milliseconds(15))
            guard let key = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self), Windows.id(of: key) != window else { break }
            // The app took the window it used last, which can be the one on the user's screen.
            if step == 5, let target = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self)?.first(where: { Windows.id(of: $0) == window }) {
                AX.set(target, kAXMainAttribute, kCFBooleanTrue)
            }
        }
        return held[pid] != nil
    }

    /// The one in use, or else the frontmost.
    private static func usersWindow(_ app: AXUIElement) -> AXUIElement? {
        let virtual = NSScreen.screens.filter(VirtualScreen.owns).compactMap(VirtualScreen.id).map(CGDisplayBounds)
        let focused = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self)
        return ((focused.map { [$0] } ?? []) + (AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self) ?? [])).first { window in
            guard Windows.isNormal(window), !AX.isMinimized(window), let f = AX.frame(window) else { return false }
            return !virtual.contains { $0.contains(CGPoint(x: f.midX, y: f.midY)) }
        }
    }

    /// As long as a task has it. An app can ask for the front seconds after a click, for example with a sheet, and what the
    /// user is typing would go there (0.10.1, reported 2026-12-25).
    func holdBorrowed(_ s: DesktopSession) async {
        guard !s.owned, s.gate.phase == .running, let target = s.targets.values.first(where: { !$0.dialog }),
              held[target.pid]?.task != s.id else { return }
        await hold(target.pid, window: target.number, for: s.id)
    }

    package func holds(_ pid: pid_t, window: Int) -> Bool { held[pid]?.window == window && focus.state == "active" }

    /// The user stopped operating these apps.
    package func letGo() {
        guard !held.isEmpty else { return }
        drop(held.filter { $0.value.task == nil }.keys)
        Task { await syncFocus() }
    }

    func drop(_ pids: some Sequence<pid_t>) {
        for pid in Array(pids) {
            guard let item = held.removeValue(forKey: pid), ProcessBirth(pid) == item.birth, !FrontProcess.holdsFront(pid) else { continue }
            if let previous = item.previous, Windows.id(of: previous) != item.window { AX.set(previous, kAXMainAttribute, kCFBooleanTrue) }
            _ = FrontProcess.tell(pid, active: false, window: item.window)
        }
        if held.isEmpty { reach?.stop(); reach = nil }
    }

    /// The user turns to a held app. Let go of it, and finish the click that was refused.
    private func reached(_ point: CGPoint?) {
        let hit = point.flatMap(Windows.at), pids = Set(held.keys)
        if let hit {
            let dock = mac.app(hit.pid)?.bundleIdentifier == "com.apple.dock"
            guard dock || pids.contains(hit.pid) else { return }
        }
        let apps = held
        drop(pids)
        Task {
            await syncFocus()
            var chosen = hit.flatMap { pids.contains($0.pid) ? $0.pid : nil }
            if let hit, chosen != nil { FrontProcess.bring(hit.pid, window: hit.id) } else { chosen = await lead(apps) }
            // The user went to another app. The tasks go on, and so does their protection.
            for s in sessions.values where s.scopePID != chosen { await holdBorrowed(s) }
        }
    }

    /// The Dock and ⌘Tab bring the whole app, and it may still take the window that was operated.
    /// Returns the app that came to the front.
    private func lead(_ apps: [pid_t: HeldApp]) async -> pid_t? {
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(75))
            guard held.isEmpty else { return nil }
            guard let (pid, item) = apps.first(where: { FrontProcess.holdsFront($0.key) }) else { continue }
            guard let previous = item.previous.map(Windows.id), previous != 0, previous != item.window else { return pid }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            if AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self).map(Windows.id) == item.window { FrontProcess.bring(pid, window: previous) }
            return pid
        }
        return nil
    }
}

/// Listens for the user's clicks, and for ⌘Tab, which no app hears about.
@MainActor
final class ReachWatch {
    private let found: (CGPoint?) -> Void
    private var port: CFMachPort?

    init?(_ found: @escaping (CGPoint?) -> Void) {
        self.found = found
        let mask = [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, context in
                MainActor.assumeIsolated { Unmanaged<ReachWatch>.fromOpaque(context!).takeUnretainedValue().hear(type, event) }
                return nil
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        self.port = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    private func hear(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout: if let port { CGEvent.tapEnable(tap: port, enable: true) }
        case .leftMouseDown, .rightMouseDown: found(event.location)
        case .keyDown where event.getIntegerValueField(.keyboardEventKeycode) == 48 && event.flags.contains(.maskCommand): found(nil)
        default: break
        }
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        port = nil
    }
}
