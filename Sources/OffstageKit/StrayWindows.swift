import CoreGraphics
import Foundation

/// The app decides where its own new windows open: a second document, another
/// browser profile, a page popup. macOS often puts them on the user's screen.
/// Each one gets a short time to reach the task's display before it counts as
/// an escape.
struct StrayWindows {
    private struct Stray {
        let since: TimeInterval
        let from: CGRect
        var next: TimeInterval
        var moved = false
    }
    struct Return: Equatable {
        let window: Int
        let from: CGRect
        let elapsed: TimeInterval
    }
    static let patience: TimeInterval = 2
    /// An app that takes its window away again at once flashes it on the user's screen. After this many
    /// returns within `restless` the task pauses. The window still comes back every time.
    static let limit = 5
    static let restless: TimeInterval = 5

    private var waiting: [Int: Stray] = [:]
    private var returns: [Int: [TimeInterval]] = [:]
    var isEmpty: Bool { waiting.isEmpty }
    func contains(_ window: Int) -> Bool { waiting[window] != nil }

    /// False once the window had its chance.
    mutating func admit(_ window: Int, at frame: CGRect, now: TimeInterval) -> Bool {
        let stray = waiting[window] ?? Stray(since: now, from: frame, next: now)
        waiting[window] = stray
        return now - stray.since < Self.patience && returns[window, default: []].filter { now - $0 < Self.restless }.count < Self.limit
    }

    mutating func shouldMove(_ window: Int, now: TimeInterval) -> Bool {
        guard let stray = waiting[window], now >= stray.next else { return false }
        // The user should not be left with it, but asking the app takes time on the main thread.
        if now - stray.since >= Self.patience { waiting[window]?.next = now + 2 }
        return true
    }

    /// An app needs about 0.1 s to follow a request, and up to a second when the Mac is busy.
    mutating func moved(_ window: Int, now: TimeInterval) {
        guard let next = waiting[window]?.next else { return }
        waiting[window]?.next = max(next, now + 0.3)
        waiting[window]?.moved = true
    }

    /// The task goes on, and so does the count from zero.
    mutating func forgive() { returns.removeAll() }

    /// Time spent waiting for the displays does not count.
    mutating func restart() { waiting.removeAll() }

    /// Windows that are no longer outside: back on the display, or closed.
    mutating func settle(outside: Set<Int>, visible: Set<Int>, now: TimeInterval) -> [Return] {
        var done: [Return] = []
        for (window, stray) in waiting where !outside.contains(window) {
            waiting[window] = nil
            guard visible.contains(window) else { returns[window] = nil; continue }
            if stray.moved { returns[window] = returns[window, default: []].suffix(Self.limit - 1) + [now] }
            done.append(Return(window: window, from: stray.from, elapsed: now - stray.since))
        }
        return done
    }

    /// The window of a menu has a clear margin for its shadow, which can reach past the edge of the
    /// display. Nothing of it shows elsewhere unless it touches a real screen.
    static func isHome(_ frame: CGRect, layer: Int, in area: CGRect, physical: [CGRect]) -> Bool {
        area.contains(frame) || layer > 0 && area.contains(CGPoint(x: frame.midX, y: frame.midY)) && !physical.contains { $0.intersects(frame) }
    }

    /// Keep the position the app chose, relative to the screen it chose.
    static func destination(for frame: CGRect, on screen: CGRect?, in area: CGRect) -> CGRect {
        var result = frame
        if !area.intersects(frame) {
            let origin = screen?.origin ?? frame.origin
            result.origin = CGPoint(x: area.minX + frame.minX - origin.x, y: area.minY + frame.minY - origin.y)
        }
        result.size = CGSize(width: min(frame.width, area.width), height: min(frame.height, area.height))
        result.origin.x = floor(max(area.minX, min(result.minX, area.maxX - result.width)))
        result.origin.y = floor(max(area.minY, min(result.minY, area.maxY - result.height)))
        return result
    }
}
