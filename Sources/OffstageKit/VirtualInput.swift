import AppKit
import ApplicationServices
import Darwin

/// Launch Services can omit launchDate for unbundled AppKit processes. Bind
/// to the kernel's start timestamp, including microseconds, or refuse the target.
struct ProcessBirth: Hashable, Codable {
    private let pid: pid_t
    private let seconds: UInt64
    private let micros: UInt64

    var started: TimeInterval { Double(seconds) + Double(micros) / 1_000_000 }

    init?(_ pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0 else { return nil }
        self.pid = pid
        seconds = info.pbi_start_tvsec
        micros = info.pbi_start_tvusec
    }
}

/// Shared by the viewer and background trials. Neither route posts into the global HID stream.
package enum WindowEvent {
    // A per-process event skips the normal window hit test. On macOS 27 the two
    // window-under-pointer fields alone still give AppKit a windowNumber of 0.
    private static let localPoint = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation")
        .map { unsafeBitCast($0, to: (@convention(c) (CGEvent, CGPoint) -> Void).self) }

    static var supportsLocalPoint: Bool { localPoint != nil }

    @MainActor package static func post(_ event: CGEvent, pid: pid_t, id: Int, frame: CGRect, at point: CGPoint?) {
        if OpenMenu.takes(event, pid: pid, id: id, at: point) { return }
        let service = PanelService.receiver(of: pid, id: id, frame: frame, pointer: point != nil)
        let pid = service?.pid ?? pid, number = Int64(service?.id ?? id)
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: number)
        if let p = point {
            event.location = p
            localPoint?(event, CGPoint(x: p.x - frame.minX, y: p.y - frame.minY))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
        }
        event.postToPid(pid)
        RealMac.forgetWindows()
    }

    /// A key goes to the current window of the app, whatever window the event names.
    @MainActor package static func key(_ event: CGEvent, pid: pid_t) {
        post(event, pid: pid, id: Int(event.getIntegerValueField(CGEventField(rawValue: 51)!)), frame: .zero, at: nil)
    }
}

/// An open menu watches the real pointer. When the user moves it, the menu forgets the item that the arrow keys reached, so
/// Return closes it and nothing is chosen (2026-12-25: 1 of 16 on macOS 26.6.2, 3 of 16 on 27.2). Up to macOS 26 it also takes
/// a click sent to it for one outside, wherever that is (0 of 64). Accessibility can still choose.
@MainActor
enum OpenMenu {
    /// The item that the arrow keys reached, and the menu it is in.
    private static var reached: (menu: Int, item: AXUIElement)?

    static func takes(_ event: CGEvent, pid: pid_t, id: Int, at point: CGPoint?) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            if #available(macOS 27, *) { return false }
            guard let point, Windows.surface(id)?.layer == level, let items = items(pid, at: point) else { return false }
            if event.type == .leftMouseUp, let item = items.first(where: { AX.frame($0)?.contains(point) == true }) { AX.press(item) }
            return true
        case .keyDown, .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode), step = [125: 1, 126: -1][code]
            guard step != nil || [36, 49, 76].contains(code), let menu = front(pid),
                  let items = items(pid, at: CGPoint(x: menu.frame.midX, y: menu.frame.midY)), !items.isEmpty else { return false }
            let now = (reached?.menu == menu.id ? items.firstIndex { CFEqual($0, reached!.item) } : nil)
                ?? items.firstIndex { AX.value($0, kAXSelectedAttribute, as: Bool.self) == true }
            guard let step else {
                guard let now else { return false }
                if event.type == .keyDown { reached = nil; AX.press(items[now]) }
                return true
            }
            if event.type == .keyDown {
                let item = items[now.map { min(max($0 + step, 0), items.count - 1) } ?? (step > 0 ? 0 : items.count - 1)]
                reached = (menu.id, item)
                AX.set(item, kAXSelectedAttribute, kCFBooleanTrue)
            }
            return true
        default: return false
        }
    }

    private static let level = Int(CGWindowLevelForKey(.popUpMenuWindow))

    /// The menu or submenu that opened last.
    private static func front(_ pid: pid_t) -> (id: Int, frame: CGRect)? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == pid && row[kCGWindowLayer as String] as? Int == level {
            guard let id = row[kCGWindowNumber as String] as? Int, let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: data) else { continue }
            return (id, frame)
        }
        return nil
    }

    /// What can be chosen in the menu at this point. Nil when there is no menu that Accessibility knows.
    private static func items(_ pid: pid_t, at point: CGPoint) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit, AX.role(hit) == kAXMenuItemRole,
              let menu = AX.value(hit, kAXParentAttribute, as: AXUIElement.self) else { return nil }
        return AX.children(menu).filter { AX.value($0, kAXEnabledAttribute, as: Bool.self) == true }
    }
}

/// macOS draws the open and save panels in a process of its own, over an empty window of the app in the same place.
/// What is sent to the app goes nowhere (27.2, 2026-12-25), so it has to go to that process.
@MainActor
enum PanelService {
    private static var found: [Int: (pid: pid_t, id: Int)] = [:]
    private static var missed: [Int: (tries: Int, at: TimeInterval)] = [:]
    /// One for each app that has opened a panel. It stays a while after the panel closed.
    static var processes: [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.appkit.xpc.openAndSavePanelService").map(\.processIdentifier)
    }

    static func receiver(of pid: pid_t, id: Int, frame: CGRect, pointer: Bool) -> (pid: pid_t, id: Int)? {
        pointer ? window(over: id, frame: frame) : keyboard(of: pid)
    }

    /// The keyboard belongs to the panel while it is open.
    static func keyboard(of pid: pid_t) -> (pid: pid_t, id: Int)? {
        guard !processes.isEmpty else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let key = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self), let frame = AX.frame(key) else { return nil }
        return window(over: Windows.id(of: key), frame: frame)
    }

    /// The window that the process keeps for this panel is on no display, but it has the panel's frame.
    private static func window(over id: Int, frame: CGRect) -> (pid: pid_t, id: Int)? {
        let running = processes
        guard !running.isEmpty else { found = [:]; missed = [:]; return nil }
        if let known = found[id], running.contains(known.pid) { return known }
        // The list of all windows takes some 30 ms, and an ordinary window never becomes a panel.
        let miss = missed[id] ?? (0, -1)
        guard miss.tries < 5, mac.uptime - miss.at > 0.3 else { return nil }
        let rows = CGWindowListCopyWindowInfo([.optionAll], 0) as? [[String: Any]] ?? []
        let match = rows.compactMap { row -> (pid: pid_t, id: Int)? in
            guard let owner = row[kCGWindowOwnerPID as String] as? pid_t, running.contains(owner), let number = row[kCGWindowNumber as String] as? Int,
                  let data = row[kCGWindowBounds as String] as? NSDictionary, CGRect(dictionaryRepresentation: data) == frame else { return nil }
            return (owner, number)
        }.max { $0.id < $1.id }
        if let match { found[id] = match } else { missed[id] = (miss.tries + 1, mac.uptime) }
        return match
    }
}

/// All points are logical points from the usable display area's top left. A binding
/// lasts for one process incarnation and one window. Changing either requires a new lease.
@MainActor
package final class VirtualInput {
    package enum Refusal: String, Error {
        case staleTarget, staleLease, noPosition, outsideWindow, occluded, focusMismatch
        case invalidSequence, unsupported, interrupted, systemDrag
    }

    package enum Button: String { case left, right, middle }

    /// How an action is delivered: which button, which click of a double click,
    /// the modifier keys, and the phases of a trackpad scroll.
    package struct Manner: Equatable {
        package var button = Button.left
        package var count = 1
        package var modifiers: CGEventFlags = []
        package var phase = 0
        package var momentum = 0
        package init() {}
    }

    package enum Action: Equatable {
        case move(CGPoint), down, up, keyDown(CGKeyCode), keyUp(CGKeyCode), scroll(Int32, Int32), text(String)
    }

    /// A window in front of the bound one.
    struct Cover: Equatable {
        let frame: CGRect
        /// Its number, when it is a menu, a popover or a sheet of the same app. Those take what lands on them, as with a real mouse.
        var window: Int?
        /// The process it belongs to, when it is a menu of an open or save panel.
        var owner: pid_t?
    }

    struct Observation {
        let frame: CGRect
        let frontmost: Bool
        let focused: () -> Bool
        /// Front to back.
        let covers: [Cover]
        /// Whether macOS sends a click at this point to the bound window. A window in front can let it through.
        var falls: (CGPoint) -> Bool = { _ in false }
        /// macOS covers every screen while an app runs a drag and drop session.
        var systemDrag = false
    }

    /// What became of the window that took a press.
    enum Life { case open, windowClosed, exited }

    enum Delivery: Equatable {
        case pointer(CGEventType, CGPoint, Manner = Manner(), into: Cover? = nil)
        case key(CGKeyCode, Bool, CGEventFlags = [])
        case scroll(CGPoint, Int32, Int32, Manner = Manner(), into: Cover? = nil)
        case unicode(String, Bool)
    }

    /// A window can resize while its own edge is dragged.
    package private(set) var frame: CGRect
    /// Its frame when the button went down.
    private(set) var grabbed: CGRect?
    private let area: CGRect
    private let observe: (_ pressed: Bool) throws -> Observation
    private let life: () -> Life
    private let send: (Delivery) throws -> Void
    private var heldKeys: [CGKeyCode] = []
    private var held = Manner()
    /// The menu or sheet that took the press.
    private var taker: Cover?
    private var releaseConfirmed = true
    package private(set) var position: CGPoint?
    package private(set) var pressed = false
    package private(set) var lease: UUID? = UUID()
    package var keysHeld: Int { heldKeys.count }

    init(area: CGRect, frame: CGRect, observe: @escaping (_ pressed: Bool) throws -> Observation, life: @escaping () -> Life = { .open },
         send: @escaping (Delivery) throws -> Void) throws {
        guard !frame.isEmpty, area.contains(frame) else { throw Refusal.outsideWindow }
        self.frame = frame
        self.area = area
        self.observe = observe
        self.life = life
        self.send = send
    }

    /// Bind by an exact window number on a specific live Offstage screen. The caller owns
    /// the target process. Frame drift invalidates the binding, even at the same size.
    /// tasks are the windows of the session, which have targets of their own.
    package convenience init(recorder: Recorder, screen: String, pid: pid_t, window: Int, element: AXUIElement? = nil, surface: Int? = nil,
                             tasks: @escaping @MainActor () -> Set<Int> = { [] }) throws {
        let display = try recorder.managedDisplay(screen)
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Refusal.unsupported }
        guard pid > 0, window > 0, let process = mac.app(pid),
              let started = ProcessBirth(pid),
              let handle = try? element ?? Windows.find(WindowQuery(id: window)), Windows.pid(of: handle) == pid,
              let frame = AX.frame(handle) else { throw Refusal.staleTarget }
        guard WindowEvent.supportsLocalPoint, let source = CGEventSource(stateID: .privateState) else {
            throw Refusal.unsupported
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var latest = frame
        try self.init(area: DesktopSession.reach(display.area, on: display.id), frame: frame, observe: { pressed in
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Refusal.unsupported }
            guard let live = try? recorder.managedDisplay(screen), live.id == display.id,
                  live.area == display.area, isConnected(display.id),
                  !process.isTerminated, ProcessBirth(pid) == started,
                  let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                    as? [[String: Any]],
                  let index = rows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == surface ?? window }),
                  rows[index][kCGWindowOwnerPID as String] as? pid_t == pid,
                  let bounds = rows[index][kCGWindowBounds as String] as? NSDictionary,
                  let outer = CGRect(dictionaryRepresentation: bounds),
                  let rect = surface == nil ? outer : Windows.content(of: surface!, .init(pid: pid, frame: outer))?.frame,
                  // An app that follows the pointer reports its size late. WindowServer has what is on screen.
                  pressed || Windows.id(of: handle) == window && AX.frame(handle) == rect else { throw Refusal.staleTarget }
            latest = rect
            let systemDrag = rows[..<index].contains { $0[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.draggingWindow)) }
            let tasks = tasks(), panels = PanelService.processes
            let above = rows[..<index].compactMap { row -> Cover? in
                guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: bounds), (row[kCGWindowAlpha as String] as? Double) != 0,
                      let id = row[kCGWindowNumber as String] as? Int else { return nil }
                let own = row[kCGWindowOwnerPID as String] as? pid_t == pid && !tasks.contains(id) && !SharingIndicator.fits(r.size)
                if own, let inner = Windows.content(of: id, .init(pid: pid, frame: r)) { return Cover(frame: inner.frame, window: inner.id) }
                if let owner = row[kCGWindowOwnerPID as String] as? pid_t, panels.contains(owner) { return Cover(frame: r, window: id, owner: owner) }
                return own || r.intersects(rect) ? Cover(frame: r, window: own ? id : nil) : nil
            }
            return Observation(frame: rect, frontmost: FrontProcess.holdsFront(pid),
                               focused: { AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self).map { Windows.belongs($0, to: window) } == true },
                               covers: above, falls: { Windows.at($0)?.id == window }, systemDrag: systemDrag)
        }, life: {
            guard !process.isTerminated, ProcessBirth(pid) == started else { return .exited }
            return Windows.visibleWindows(dialogs: true)[surface ?? window]?.pid == pid ? .open : .windowClosed
        }, send: { delivery in
            let event: CGEvent
            var point: CGPoint?, receiver: Cover?
            // The real user's held modifiers must never turn a trial key into a shortcut.
            var flags: CGEventFlags = []
            switch delivery {
            case let .pointer(kind, at, manner, into):
                let button: CGMouseButton = manner.button == .left ? .left : manner.button == .right ? .right : .center
                guard let e = CGEvent(mouseEventSource: source, mouseType: kind,
                                      mouseCursorPosition: at, mouseButton: button) else { throw Refusal.unsupported }
                if kind != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: Int64(manner.count)) }
                flags = manner.modifiers
                event = e
                point = at
                receiver = into
            case let .scroll(at, dx, dy, manner, into):
                guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                      wheel1: dy, wheel2: dx, wheel3: 0) else { throw Refusal.unsupported }
                if manner.phase != 0 || manner.momentum != 0 {
                    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(manner.phase))
                    e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(manner.momentum))
                }
                flags = manner.modifiers
                event = e
                point = at
                receiver = into
            case let .unicode(value, down):
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { throw Refusal.unsupported }
                let units = Array(value.utf16)
                units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress!) }
                event = e
            case let .key(code, down, modifiers):
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                    throw Refusal.unsupported
                }
                flags = modifiers
                event = e
            }
            event.flags = flags
            WindowEvent.post(event, pid: receiver?.owner ?? pid, id: receiver?.window ?? window, frame: receiver?.frame ?? latest, at: point)
        })
    }

    /// The flag a modifier key sets while it is down.
    static func modifier(_ code: CGKeyCode) -> CGEventFlags {
        switch code {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        default: return []
        }
    }
    /// Its window closed or its app quit, for example after ⌘W or ⌘Q.
    var gone: Bool { life() != .open }
    private var heldModifiers: CGEventFlags { heldKeys.reduce(into: []) { $0.formUnion(Self.modifier($1)) } }

    /// The app applies the last step of a drag after the button is up.
    func settle() {
        if let live = try? observe(false), area.contains(live.frame) { frame = live.frame }
    }

    /// The app moved or resized the window by itself. Keys stay down, and the pointer is somewhere else in it now.
    func follow(_ frame: CGRect) {
        self.frame = frame
        position = nil
    }

    private func verify() throws -> Observation {
        let live = try observe(pressed)
        // Only its own gesture may change the frame. The window stays on the display.
        if pressed, live.frame != frame, area.contains(live.frame) { frame = live.frame }
        guard live.frame == frame else { throw Refusal.staleTarget }
        guard !live.frontmost else { throw Refusal.interrupted }
        return live
    }

    /// Successful return means posted, not received. The consumer verifies the effect.
    package func perform(_ action: Action, lease token: UUID, manner: Manner = Manner()) throws {
        // A stale sender cannot cancel a new controller. Once a valid controller
        // loses the target, resuming requires a new binding even if it reappears.
        guard lease == token else { throw Refusal.staleLease }
        do {
            if case .keyUp(let code) = action { return try letGo(code, manner.modifiers) }
            let live = try verify()
            try deliver(action, live: live, manner: manner)
        } catch let error as Refusal where [.invalidSequence, .noPosition, .outsideWindow, .systemDrag, .occluded].contains(error) {
            throw error
        } catch {
            _ = revoke()
            throw error
        }
    }

    /// The app has the key already. Since then it may have opened, moved or closed a window, or quit.
    /// A real keyboard lets go all the same.
    private func letGo(_ code: CGKeyCode, _ modifiers: CGEventFlags) throws {
        guard heldKeys.contains(code) else { throw Refusal.invalidSequence }
        // A modifier key no longer carries its own flag when it is let go.
        if life() != .exited { try send(.key(code, false, modifiers.union(heldModifiers).subtracting(Self.modifier(code)))) }
        heldKeys.removeAll { $0 == code }
    }

    private func deliver(_ action: Action, live: Observation, manner given: Manner) throws {
        var manner = given
        manner.modifiers.formUnion(heldModifiers)
        switch action {
        case let .scroll(dx, dy):
            guard let p = position, !pressed else { throw Refusal.noPosition }
            let global = CGPoint(x: area.minX + p.x, y: area.minY + p.y)
            try send(.scroll(global, dx, dy, manner, into: receiver(at: global, live)))
        case let .text(value):
            guard live.focused() else { throw Refusal.focusMismatch }
            guard !value.isEmpty, value.utf16.count <= 20, heldKeys.isEmpty else { throw Refusal.invalidSequence }
            try send(.unicode(value, true))
            try send(.unicode(value, false))
        case .move, .down, .up:
            let p: CGPoint
            let type: CGEventType
            switch action {
            case .move(let next):
                p = next
                type = pressed ? Self.event(held.button).dragged : .mouseMoved
            default:
                guard let last = position else { throw Refusal.noPosition }
                guard (action == .up) == pressed else { throw Refusal.invalidSequence }
                p = last
                type = pressed ? Self.event(held.button).up : Self.event(manner.button).down
            }
            let global = CGPoint(x: area.minX + p.x, y: area.minY + p.y)
            // Until the button is up, the window that took the press gets every event, wherever
            // the pointer is and whatever opened above it. That is how real drags and menus work.
            guard p.x.isFinite, p.y.isFinite, area.contains(global) else { throw Refusal.outsideWindow }
            var into = taker
            if pressed {
                manner.button = held.button
                manner.count = held.count
                if live.systemDrag, action != .up { throw Refusal.systemDrag }
            } else {
                into = try receiver(at: global, live)
                guard into != nil || frame.contains(global) else { throw Refusal.outsideWindow }
            }
            try send(.pointer(type, global, type == .mouseMoved ? Manner() : manner, into: into))
            position = p
            if action == .down { pressed = true; held = manner; grabbed = frame; taker = into }
            if action == .up { pressed = false; taker = nil }
        case .keyDown(let code):
            guard live.focused() else { throw Refusal.focusMismatch }
            guard !heldKeys.contains(code) else { throw Refusal.invalidSequence }
            // ⌥⌘H hides every other app, the user's own among them.
            guard code != 4 || !manner.modifiers.isSuperset(of: [.maskCommand, .maskAlternate]) else { throw Refusal.unsupported }
            try send(.key(code, true, manner.modifiers.union(Self.modifier(code))))
            heldKeys.append(code)
        case .keyUp: break
        }
    }

    /// nil is the bound window.
    private func receiver(at point: CGPoint, _ live: Observation) throws -> Cover? {
        guard let cover = live.covers.first(where: { $0.frame.contains(point) }), !live.falls(point) else { return nil }
        guard cover.window != nil else { throw Refusal.occluded }
        return cover
    }

    private static func event(_ button: Button) -> (down: CGEventType, dragged: CGEventType, up: CGEventType) {
        switch button {
        case .left: return (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
        case .right: return (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        case .middle: return (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
        }
    }

    /// Revoke first. Release only to the original window; never guess a replacement.
    /// A missed release leaves the outcome unknown, not silently successful.
    package func revoke() -> Bool {
        guard lease != nil else { return releaseConfirmed }
        lease = nil
        defer { position = nil; heldKeys.removeAll(); pressed = false }
        guard pressed || !heldKeys.isEmpty else { return true }
        let life = life()
        // Nothing is held by an app that quit, nor is a button by a window that closed.
        guard life != .exited else { return true }
        if pressed, life == .open, let p = position {
            do {
                _ = try observe(true)
                try send(.pointer(Self.event(held.button).up, CGPoint(x: area.minX + p.x, y: area.minY + p.y), held, into: taker))
            } catch { releaseConfirmed = false }
        }
        for key in heldKeys.reversed() {
            do { try send(.key(key, false)) } catch { releaseConfirmed = false }
        }
        return releaseConfirmed
    }
}
