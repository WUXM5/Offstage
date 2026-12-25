import CoreGraphics
import Testing
@testable import OffstageKit

struct PointerFenceTests {
    private let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let task = CGRect(x: 1512, y: 982, width: 1920, height: 1160)

    @Test func diagonalIncludingTheMenuBarIsClampedBeforeDelivery() {
        let layout = PointerLayout(visible: [main], hidden: [2: task])
        for p in [task.origin, CGPoint(x: 1512.2, y: 985), CGPoint(x: 2500, y: 1800)] {
            #expect(layout.correction(for: p) == CGPoint(x: 1511, y: 981))
        }
        for p in [CGPoint(x: 1511.9, y: 981.9), CGPoint(x: 1511, y: 990),
                  CGPoint(x: 1550, y: 970), CGPoint(x: 3432, y: 982)] {
            #expect(layout.correction(for: p) == nil)
        }
    }

    @Test func preservesTravelAcrossOtherDisplaysAndChoosesNearestVisiblePixel() {
        let left = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let extra = CGRect(x: -1920, y: 880, width: 1200, height: 960)
        var layout = PointerLayout(visible: [main, left], hidden: [3: task, 4: extra])
        for x in [-1919, -1, 0, 1511] {
            #expect(layout.correction(for: CGPoint(x: x, y: 0)) == nil)
        }
        let p = CGPoint(x: -1530, y: 982)
        #expect(layout.correction(for: p) == CGPoint(x: -1530, y: 879))
        layout.visible.append(extra)
        #expect(layout.correction(for: p) == nil)
        layout.hidden.removeAll()
        #expect(layout.correction(for: task.origin) == nil)
        #expect(PointerLayout(hidden: [2: task]).correction(for: task.origin) == nil)
    }

    @Test func pullsBackThroughAPointOnTheVisibleSide() {
        let above = CGRect(x: 100, y: -600, width: 800, height: 600), left = CGRect(x: -800, y: 0, width: 800, height: 600)
        let layout = PointerLayout(visible: [main], hidden: [2: task, 3: above, 4: left])
        for p in [CGPoint(x: 1600, y: 1400), CGPoint(x: 400, y: -20), CGPoint(x: -300, y: 0)] {
            let q = layout.correction(for: p)!, beside = PointerLayout.beside(q, from: p)
            #expect(beside != q && main.contains(beside))
        }
    }

    @Test func onlyMotionAndDragsSubscribeToTheHIDStream() {
        for e in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            #expect(PointerFence.mask & (1 << e.rawValue) != 0)
        }
        for e in [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .scrollWheel] {
            #expect(PointerFence.mask & (1 << e.rawValue) == 0)
        }
    }

    @Test func screenPreflightIsBoundedWithinOneInputOnly() {
        var checks = InputScreenCheck(now: 0)
        let decisions = [0.049, 0.05, 0.07, 0.11, 1].map { checks.due(at: $0) }
        #expect(decisions == [false, true, false, true, true])
    }
}
