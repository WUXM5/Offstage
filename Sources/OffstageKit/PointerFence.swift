import CoreGraphics
import Foundation
import os

/// Only shield the displays owned by this process. Coordinates are global
/// logical points, with the right and bottom edges excluded.
struct PointerLayout: Equatable {
    var visible: [CGRect] = []
    var hidden: [CGDirectDisplayID: CGRect] = [:]

    func correction(for p: CGPoint) -> CGPoint? {
        guard hidden.values.contains(where: { $0.contains(p) }),
              !visible.contains(where: { $0.contains(p) }) else { return nil }

        var distance = CGFloat.infinity
        var result: CGPoint?
        for r in visible where r.width >= 1 && r.height >= 1 {
            let q = CGPoint(x: min(max(p.x, r.minX), r.maxX - 1),
                            y: min(max(p.y, r.minY), r.maxY - 1))
            let dx = q.x - p.x, dy = q.y - p.y
            let d = dx * dx + dy * dy
            if d < distance { result = q; distance = d }
        }
        return result
    }

    @MainActor static func now(owned: Set<CGDirectDisplayID>) -> PointerLayout {
        var layout = PointerLayout()
        for id in VirtualScreen.origins().keys where isConnected(id) {
            let rect = CGDisplayBounds(id)
            if owned.contains(id), CGDisplayIsMain(id) == 0, CGDisplayIsInMirrorSet(id) == 0 { layout.hidden[id] = rect } else { layout.visible.append(rect) }
        }
        return layout
    }
    func hides(_ id: CGDirectDisplayID) -> Bool { !visible.isEmpty && hidden[id] == CGDisplayBounds(id) }

    /// One point further in than `q`, away from `p`.
    static func beside(_ q: CGPoint, from p: CGPoint) -> CGPoint {
        func step(_ d: CGFloat) -> CGFloat { d > 0 ? 1 : d < 0 ? -1 : 0 }
        return CGPoint(x: q.x + step(q.x - p.x), y: q.y + step(q.y - p.y))
    }
}

/// One HID tap per process. The callback has its own run loop and reads
/// only a snapshot. Never wait for AppKit, query displays or post events
/// from the input path. Direct postToPid input bypasses this tap.
final class PointerFence: @unchecked Sendable {
    static let mask = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        .reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }

    @MainActor private static var current: PointerFence?
    private let layout = OSAllocatedUnfairLock(initialState: PointerLayout())
    private var port: CFMachPort?
    private let off = OSAllocatedUnfairLock(initialState: false)
    @MainActor private var checked = -TimeInterval.infinity
    /// Where the last event was held back, and the point next to it.
    private let held = OSAllocatedUnfairLock<(at: CGPoint, beside: CGPoint)?>(initialState: nil)
    private let settling = DispatchQueue(label: "Offstage pointer", qos: .userInteractive)
    private let source = CGEventSource(stateID: .combinedSessionState)

    @MainActor static func start(required: Bool) throws {
        if current == nil, CGPreflightPostEventAccess() { current = PointerFence() }
        if required && current == nil { throw DesktopError("POINTER_GUARD_UNAVAILABLE") }
    }

    @MainActor static func update(owned: Set<CGDirectDisplayID>) {
        guard let current else { return }
        guard !owned.isEmpty else {
            if let port = current.port { CFMachPortInvalidate(port) }
            self.current = nil
            return
        }
        let next = PointerLayout.now(owned: owned)
        current.layout.withLock { $0 = next }
    }

    @MainActor static func protects(_ id: CGDirectDisplayID) -> Bool {
        guard let current, let port = current.port, CFMachPortIsValid(port), current.enabled(port) else { return false }
        return current.layout.withLock { $0 }.hides(id)
    }

    /// WindowServer takes a millisecond or two to answer, and every command asks several times. It also says so when it switches the
    /// tap off, so once a second is enough.
    @MainActor private func enabled(_ port: CFMachPort) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if off.withLock({ $0 }) || now - checked >= 1 {
            checked = now
            // First, so that a notice that arrives during the question stays.
            off.withLock { $0 = false }
            if !CGEvent.tapIsEnabled(tap: port) { off.withLock { $0 = true } }
        }
        return !off.withLock { $0 }
    }

    private init?() {
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: Self.mask, callback: { _, type, event, context in
                let fence = Unmanaged<PointerFence>.fromOpaque(context!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    fence.off.withLock { $0 = true }
                    if type == .tapDisabledByTimeout, let port = fence.port, CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: true) }
                } else {
                    let p = event.location
                    let q = fence.layout.withLock { $0.correction(for: p) }
                    let next = q.map { (at: $0, beside: PointerLayout.beside($0, from: p)) }
                    let waiting = fence.held.withLock { held in defer { held = next }; return held != nil }
                    if let q {
                        event.location = q
                        if !waiting { fence.settling.async { fence.settle() } }
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        self.port = port
        // Otherwise macOS ignores the mouse for a quarter of a second after the pointer is moved.
        source?.localEventsSuppressionInterval = 0
        let thread = Thread { [self] in
            guard let port = self.port else { return }
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            while CFMachPortIsValid(port) { CFRunLoopRunInMode(.defaultMode, 1, true) }
        }
        thread.name = "Offstage pointer boundary"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// The event only says where the pointer is shown. macOS goes on counting from where the mouse had
    /// taken it, and the user would have to pull all of that back before the pointer leaves the edge.
    /// Not on the tap's thread: macOS may be waiting for it to answer the next event.
    private func settle() {
        guard let held = held.withLock({ held in defer { held = nil }; return held }) else { return }
        // The pointer is already shown at `at`, and macOS does nothing when asked to move it there.
        CGWarpMouseCursorPosition(held.beside)
        CGWarpMouseCursorPosition(held.at)
    }
}
