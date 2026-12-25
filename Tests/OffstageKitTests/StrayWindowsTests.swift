import CoreGraphics
import Testing
@testable import OffstageKit

struct StrayWindowsTests {
    private let area = CGRect(x: 1920, y: 1110, width: 1512, height: 982)
    private let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test func keepsThePositionTheAppChoseOnItsScreen() {
        let frame = CGRect(x: 80, y: 120, width: 490, height: 320)
        #expect(StrayWindows.destination(for: frame, on: main, in: area) == CGRect(x: 2000, y: 1230, width: 490, height: 320))
        let left = CGRect(x: -1500, y: 60, width: 490, height: 320)
        #expect(StrayWindows.destination(for: left, on: CGRect(x: -1600, y: 0, width: 1600, height: 900), in: area)
            == CGRect(x: 2020, y: 1170, width: 490, height: 320))
    }

    @Test func staysInsideTheArea() {
        for frame in [CGRect(x: 1500, y: 900, width: 700, height: 500), CGRect(x: 0, y: 0, width: 3000, height: 2000),
                      CGRect(x: 1800, y: 1000, width: 400, height: 300), CGRect(x: 3300, y: 2000, width: 400, height: 300),
                      CGRect(x: -9000, y: -9000, width: 10, height: 10)] {
            for screen in [main, nil] { #expect(area.contains(StrayWindows.destination(for: frame, on: screen, in: area))) }
        }
        // Partly inside: the nearest place, without a jump.
        #expect(StrayWindows.destination(for: CGRect(x: 3300, y: 1500, width: 400, height: 300), on: nil, in: area)
            == CGRect(x: 3032, y: 1500, width: 400, height: 300))
    }

    @Test func theMarginOfAMenuMayReachPastTheEdge() {
        // Measured with a pop-up button near the left edge in Chrome.
        let menu = CGRect(x: 1893, y: 1400, width: 350, height: 232)
        #expect(StrayWindows.isHome(menu, layer: 101, in: area, physical: [main]))
        #expect(!StrayWindows.isHome(menu, layer: 0, in: area, physical: [main]))
        #expect(!StrayWindows.isHome(menu.offsetBy(dx: -200, dy: 0), layer: 101, in: area, physical: [main]))
        #expect(!StrayWindows.isHome(menu, layer: 101, in: area, physical: [main, CGRect(x: 0, y: 1080, width: 1920, height: 1080)]))
    }

    @Test func escapesOnlyAfterItsChance() {
        var strays = StrayWindows()
        let frame = CGRect(x: 80, y: 120, width: 490, height: 320)
        func admit(_ id: Int, _ now: Double) -> Bool { strays.admit(id, at: frame, now: now) }
        func settle(_ outside: Set<Int>, _ visible: Set<Int>, _ now: Double) -> [StrayWindows.Return] {
            strays.settle(outside: outside, visible: visible, now: now)
        }
        func shouldMove(_ now: Double) -> Bool { strays.shouldMove(7, now: now) }
        #expect(admit(7, 10))
        #expect(shouldMove(10))
        strays.moved(7, now: 10)
        #expect(admit(7, 10.2))
        #expect(!shouldMove(10.2))
        #expect(admit(7, 10.4))
        #expect(shouldMove(10.4))
        #expect(!admit(7, 12))
        // It does not stay there for want of trying.
        #expect(shouldMove(12))
        strays.moved(7, now: 12)
        #expect(!shouldMove(13.9))
        #expect(shouldMove(14))
        #expect(settle([7], [7], 12).isEmpty)
        #expect(strays.contains(7))
        #expect(settle([], [7], 12.5) == [.init(window: 7, from: frame, elapsed: 2.5)])
        #expect(strays.isEmpty)
        // Closing a window is not a return.
        #expect(admit(8, 20))
        #expect(settle([], [], 21).isEmpty)
        #expect(strays.isEmpty)
    }

    /// Returns every second or so are no fight. The user's own test moved a window away every 2, 3 and 5 seconds.
    @Test(arguments: [(0.4, false), (2, true), (3, true), (5, true)])
    func pausesOnlyWhenAWindowLeavesAtOnce(gap: Double, fine: Bool) {
        var strays = StrayWindows(), now = 0.0
        for _ in 0..<StrayWindows.limit {
            let admitted = strays.admit(7, at: main, now: now)
            #expect(admitted)
            strays.moved(7, now: now)
            _ = strays.settle(outside: [], visible: [7], now: now + 0.1)
            now += gap
        }
        let again = strays.admit(7, at: main, now: now), other = strays.admit(8, at: main, now: now), move = strays.shouldMove(7, now: now)
        #expect(again == fine)
        #expect(other)
        #expect(move)
        strays.forgive()
        let forgiven = strays.admit(7, at: main, now: now)
        #expect(forgiven)
    }

    /// A window at the edge grows past it by a pixel each time it fades in.
    @Test func fadingInDoesNotCountAsLeaving() {
        var strays = StrayWindows()
        for round in 0..<20 {
            let admitted = strays.admit(7, at: main, now: Double(round))
            #expect(admitted)
            _ = strays.settle(outside: [], visible: [7], now: Double(round) + 0.2)
        }
    }

    @Test func displayChangesDoNotUseUpTheChance() {
        var strays = StrayWindows()
        _ = strays.admit(7, at: main, now: 1)
        strays.restart()
        let admitted = strays.admit(7, at: main, now: 5)
        #expect(admitted)
    }
}
