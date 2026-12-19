import AppKit

/// Idle reservations never grant input. Child sessions retain a finite
/// heartbeat even when the display is kept until explicitly released.
enum DesktopIdle: Equatable {
    case seconds(TimeInterval), always

    init(_ value: DesktopValue?, fallback: TimeInterval) throws {
        switch value {
        case nil: self = .seconds(fallback)
        case "30m": self = .seconds(1800)
        case "2h": self = .seconds(7200)
        case "always": self = .always
        default: throw DesktopError("INVALID_ARGUMENT")
        }
    }

    func deadline(from now: Double) -> Double {
        switch self {
        case let .seconds(seconds): return now + seconds
        case .always: return .infinity
        }
    }

    var label: DesktopValue {
        switch self {
        case .seconds(1800): return "30m"
        case .seconds(7200): return "2h"
        case let .seconds(seconds): return .string("\(Int(seconds))s")
        case .always: return "always"
        }
    }

    // Idle checks only use elapsed times and button state. They do not
    // observe events, read keys or require an input monitor.
    static var recentInput: Bool {
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        return events.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < 3 } ||
            [.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    }
}

@MainActor
struct DesktopTransition {
    private let started = ProcessInfo.processInfo.systemUptime
    private let physical = DesktopSession.physical()
    private let displays = VirtualScreen.origins()
    private let windows = Windows.visibleWindowSnapshot()

    func measure(_ operation: String) -> DesktopValue {
        var data: DesktopFields = [
            "operation": .string(operation),
            "elapsedMs": .int(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)),
            "topologyChanged": .bool(displays != VirtualScreen.origins()),
            "physicalLayoutChanged": .bool(physical != DesktopSession.physical()),
            "movedWindows": .null
        ]
        if let windows, let after = Windows.visibleWindowSnapshot() {
            let count = windows.filter { id, old in
                guard let new = after[id], new.pid == old.pid, new.frame != old.frame else { return false }
                return physical.values.contains { $0.intersects(old.frame) }
            }.count
            data["movedWindows"] = .int(count)
        }
        return .object(data)
    }
}
