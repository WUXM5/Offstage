import AppKit
import ApplicationServices
import Darwin

/// Launch Services can omit launchDate for unbundled AppKit processes. Bind
/// to the kernel's start timestamp, including microseconds, or refuse the target.
struct ProcessBirth: Equatable, Codable {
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

    package static func post(_ event: CGEvent, pid: pid_t, id: Int, frame: CGRect, at point: CGPoint?) {
        let number = Int64(id)
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: number)
        if let p = point {
            event.location = p
            localPoint?(event, CGPoint(x: p.x - frame.minX, y: p.y - frame.minY))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
        }
        event.postToPid(pid)
    }
}

/// All points are logical points from the usable display area's top left. A binding
/// lasts for one process incarnation and one window. Changing either requires a new lease.
@MainActor
package final class VirtualInput {
    package enum Refusal: String, Error {
        case staleTarget, staleLease, noPosition, outsideWindow, occluded, focusMismatch
        case invalidSequence, unsupported, interrupted
    }

    package enum Action: Equatable {
        case move(CGPoint), down, up, keyDown(CGKeyCode), keyUp(CGKeyCode), scroll(Int32, Int32), text(String)
    }

    struct Observation {
        let frame: CGRect
        let frontmost: Bool
        let focused: Bool
        let obstruction: [CGRect]
    }

    enum Delivery: Equatable {
        case pointer(CGEventType, CGPoint)
        case key(CGKeyCode, Bool)
        case scroll(CGPoint, Int32, Int32)
        case unicode(String, Bool)
    }

    private let frame: CGRect
    private let area: CGRect
    private let observe: () throws -> Observation
    private let send: (Delivery) throws -> Void
    private var heldKeys: [CGKeyCode] = []
    private var releaseConfirmed = true
    package private(set) var position: CGPoint?
    package private(set) var pressed = false
    package private(set) var lease: UUID? = UUID()
    package var keysHeld: Int { heldKeys.count }

    init(area: CGRect, frame: CGRect, observe: @escaping () throws -> Observation,
         send: @escaping (Delivery) throws -> Void) throws {
        guard !frame.isEmpty, area.contains(frame) else { throw Refusal.outsideWindow }
        self.frame = frame
        self.area = area
        self.observe = observe
        self.send = send
    }

    /// Bind by an exact window number on a specific live Offstage screen. The caller owns
    /// the target process. Frame drift invalidates the binding, even at the same size.
    package convenience init(recorder: Recorder, screen: String, pid: pid_t, window: Int) throws {
        let display = try recorder.managedDisplay(screen)
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Refusal.unsupported }
        guard pid > 0, window > 0, let process = NSRunningApplication(processIdentifier: pid),
              let started = ProcessBirth(pid),
              let handle = try? Windows.find(WindowQuery(id: window)), Windows.pid(of: handle) == pid,
              let frame = AX.frame(handle) else { throw Refusal.staleTarget }
        guard WindowEvent.supportsLocalPoint, let source = CGEventSource(stateID: .privateState) else {
            throw Refusal.unsupported
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        try self.init(area: display.area, frame: frame, observe: {
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Refusal.unsupported }
            guard let live = try? recorder.managedDisplay(screen), live.id == display.id,
                  live.area == display.area, CGDisplayIsActive(display.id) != 0,
                  !process.isTerminated, ProcessBirth(pid) == started,
                  Windows.id(of: handle) == window, let rect = AX.frame(handle),
                  let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                    as? [[String: Any]],
                  let index = rows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == window }),
                  rows[index][kCGWindowOwnerPID as String] as? pid_t == pid,
                  let bounds = rows[index][kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: bounds) == rect else { throw Refusal.staleTarget }
            let above = rows[..<index].compactMap { row -> CGRect? in
                guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: bounds),
                      r.intersects(rect), (row[kCGWindowAlpha as String] as? Double) != 0 else { return nil }
                return r
            }
            let focused = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self)
            return Observation(frame: rect, frontmost: process.isActive,
                               focused: focused.map { Windows.id(of: $0) == window } == true, obstruction: above)
        }, send: { delivery in
            let event: CGEvent
            var point: CGPoint?
            switch delivery {
            case let .pointer(kind, at):
                guard let e = CGEvent(mouseEventSource: source, mouseType: kind,
                                      mouseCursorPosition: at, mouseButton: .left) else { throw Refusal.unsupported }
                if kind == .leftMouseDown || kind == .leftMouseUp {
                    e.setIntegerValueField(.mouseEventClickState, value: 1)
                }
                event = e
                point = at
            case let .scroll(at, dx, dy):
                guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                      wheel1: dy, wheel2: dx, wheel3: 0) else { throw Refusal.unsupported }
                event = e
                point = at
            case let .unicode(value, down):
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { throw Refusal.unsupported }
                let units = Array(value.utf16)
                units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress!) }
                event = e
            case let .key(code, down):
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                    throw Refusal.unsupported
                }
                event = e
            }
            // The real user's held modifiers must never turn a trial key into a shortcut.
            event.flags = []
            WindowEvent.post(event, pid: pid, id: window, frame: frame, at: point)
        })
    }

    private func verify() throws -> Observation {
        let live = try observe()
        guard live.frame == frame else { throw Refusal.staleTarget }
        guard !live.frontmost else { throw Refusal.interrupted }
        return live
    }

    /// Successful return means posted, not received. The consumer verifies the effect.
    package func perform(_ action: Action, lease token: UUID) throws {
        // A stale sender cannot cancel a new controller. Once a valid controller
        // loses the target, resuming requires a new binding even if it reappears.
        guard lease == token else { throw Refusal.staleLease }
        do {
            let live = try verify()
            try deliver(action, live: live)
        } catch let error as Refusal where [.invalidSequence, .noPosition, .outsideWindow].contains(error) {
            throw error
        } catch {
            _ = revoke()
            throw error
        }
    }

    private func deliver(_ action: Action, live: Observation) throws {
        switch action {
        case let .scroll(dx, dy):
            guard let p = position, !pressed else { throw Refusal.noPosition }
            let global = CGPoint(x: area.minX + p.x, y: area.minY + p.y)
            guard !live.obstruction.contains(where: { $0.contains(global) }) else { throw Refusal.occluded }
            try send(.scroll(global, dx, dy))
        case let .text(value):
            guard live.focused else { throw Refusal.focusMismatch }
            guard !value.isEmpty, value.utf16.count <= 20, heldKeys.isEmpty else { throw Refusal.invalidSequence }
            try send(.unicode(value, true))
            try send(.unicode(value, false))
        case .move, .down, .up:
            let p: CGPoint
            let type: CGEventType
            switch action {
            case .move(let next):
                p = next
                type = pressed ? .leftMouseDragged : .mouseMoved
            default:
                guard let last = position else { throw Refusal.noPosition }
                guard (action == .up) == pressed else { throw Refusal.invalidSequence }
                p = last
                type = pressed ? .leftMouseUp : .leftMouseDown
            }
            let global = CGPoint(x: area.minX + p.x, y: area.minY + p.y)
            guard p.x.isFinite, p.y.isFinite, frame.contains(global) else { throw Refusal.outsideWindow }
            guard !live.obstruction.contains(where: { $0.contains(global) }) else { throw Refusal.occluded }
            try send(.pointer(type, global))
            position = p
            if action == .down { pressed = true }
            if action == .up { pressed = false }
        case .keyDown(let code), .keyUp(let code):
            guard live.focused else { throw Refusal.focusMismatch }
            let down = action == .keyDown(code)
            guard heldKeys.contains(code) != down else { throw Refusal.invalidSequence }
            try send(.key(code, down))
            if down { heldKeys.append(code) } else { heldKeys.removeAll { $0 == code } }
        }
    }

    /// Revoke first. Release only to the original window; never guess a replacement.
    /// A missed release leaves the outcome unknown, not silently successful.
    package func revoke() -> Bool {
        guard lease != nil else { return releaseConfirmed }
        lease = nil
        defer { position = nil; heldKeys.removeAll(); pressed = false }
        guard pressed || !heldKeys.isEmpty else { return true }
        guard let current = try? observe(), current.frame == frame else {
            releaseConfirmed = false
            return false
        }
        if pressed, let p = position {
            do { try send(.pointer(.leftMouseUp, CGPoint(x: area.minX + p.x, y: area.minY + p.y))) }
            catch { releaseConfirmed = false }
        }
        for key in heldKeys.reversed() {
            guard current.focused else { releaseConfirmed = false; continue }
            do { try send(.key(key, false)) } catch { releaseConfirmed = false }
        }
        return releaseConfirmed
    }
}
