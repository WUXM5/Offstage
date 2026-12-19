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
        var snapshot = PointerLayout()
        for id in VirtualScreen.origins().keys where CGDisplayIsActive(id) != 0 {
            let rect = CGDisplayBounds(id)
            if owned.contains(id), CGDisplayIsMain(id) == 0, CGDisplayIsInMirrorSet(id) == 0 {
                snapshot.hidden[id] = rect
            } else {
                snapshot.visible.append(rect)
            }
        }
        current.layout.withLock { [snapshot] in $0 = snapshot }
    }

    @MainActor static func protects(_ id: CGDirectDisplayID) -> Bool {
        guard let current, let port = current.port, CFMachPortIsValid(port),
              CGEvent.tapIsEnabled(tap: port) else { return false }
        let bounds = CGDisplayBounds(id)
        return current.layout.withLock { !$0.visible.isEmpty && $0.hidden[id] == bounds }
    }

    private init?() {
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: Self.mask, callback: { _, type, event, context in
                let fence = Unmanaged<PointerFence>.fromOpaque(context!).takeUnretainedValue()
                if type == .tapDisabledByTimeout {
                    if let port = fence.port, CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: true) }
                } else if type != .tapDisabledByUserInput {
                    let p = event.location
                    if let q = fence.layout.withLock({ $0.correction(for: p) }) { event.location = q }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        self.port = port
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
}
