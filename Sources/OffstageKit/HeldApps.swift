import AppKit

/// An app of the user's own that is being operated on a virtual screen. If it came to the front,
/// its window on the user's screen would come along, and what the user types next would go there.
struct HeldApp {
    let birth: ProcessBirth
    var window: Int
    var until: TimeInterval
    /// Its window on the user's own screens. It gets that one back, so that the Dock or ⌘Tab leads the user to it.
    var previous: AXUIElement?
}

extension DesktopService {
    /// Keep an app away from the front and tell it that this window is active.
    /// False when the front cannot be protected. The app then stays as it was.
    @discardableResult
    package func hold(_ pid: pid_t, window: Int, for seconds: TimeInterval = .infinity) async -> Bool {
        guard let birth = ProcessBirth(pid), !FrontProcess.holdsFront(pid) else { return false }
        if reach == nil { reach = ReachWatch { [weak self] in self?.reached($0) } }
        // Without it the user could not get back to the app.
        guard reach != nil else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let previous = held[pid].map(\.previous) ?? Self.usersWindow(app)
        held[pid] = HeldApp(birth: birth, window: window, until: now + seconds, previous: previous)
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

    package func holds(_ pid: pid_t, window: Int) -> Bool { held[pid]?.window == window && focus.state == "active" }

    /// The user stopped operating these apps.
    package func letGo() {
        guard !held.isEmpty else { return }
        drop(held.filter { $0.value.until == .infinity }.keys)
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
            let dock = NSRunningApplication(processIdentifier: hit.pid)?.bundleIdentifier == "com.apple.dock"
            guard dock || pids.contains(hit.pid) else { return }
        }
        let apps = held
        drop(pids)
        Task {
            await syncFocus()
            if let hit, pids.contains(hit.pid) { return FrontProcess.bring(hit.pid, window: hit.id) }
            // The Dock and ⌘Tab bring the whole app, and it may still take the window that was operated.
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(75))
                guard held.isEmpty else { return }
                guard let (pid, item) = apps.first(where: { FrontProcess.holdsFront($0.key) }) else { continue }
                guard let previous = item.previous.map(Windows.id), previous != 0, previous != item.window else { return }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                if AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self).map(Windows.id) == item.window { FrontProcess.bring(pid, window: previous) }
                return
            }
        }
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
