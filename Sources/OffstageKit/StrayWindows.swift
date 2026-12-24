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
    /// An app that keeps moving a window back would flash it on the user's screen forever.
    static let limit = 5

    private var waiting: [Int: Stray] = [:]
    private var returns: [Int: Int] = [:]
    var isEmpty: Bool { waiting.isEmpty }
    func contains(_ window: Int) -> Bool { waiting[window] != nil }

    /// False once the window had its chance.
    mutating func admit(_ window: Int, at frame: CGRect, now: TimeInterval) -> Bool {
        guard returns[window, default: 0] < Self.limit else { return false }
        guard let stray = waiting[window] else {
            waiting[window] = Stray(since: now, from: frame, next: now)
            return true
        }
        return now - stray.since < Self.patience
    }

    func shouldMove(_ window: Int, now: TimeInterval) -> Bool {
        waiting[window].map { now >= $0.next } ?? false
    }

    /// An app needs about 0.1 s to follow a request, and up to a second when the Mac is busy.
    mutating func moved(_ window: Int, now: TimeInterval) {
        waiting[window]?.next = now + 0.3
        waiting[window]?.moved = true
    }

    /// Time spent waiting for the displays does not count.
    mutating func restart() { waiting.removeAll() }

    /// Windows that are no longer outside: back on the display, or closed.
    mutating func settle(outside: Set<Int>, visible: Set<Int>, now: TimeInterval) -> [Return] {
        var done: [Return] = []
        for (window, stray) in waiting where !outside.contains(window) {
            waiting[window] = nil
            guard visible.contains(window) else { continue }
            if stray.moved { returns[window, default: 0] += 1 }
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
