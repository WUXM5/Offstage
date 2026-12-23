import CoreGraphics
import Testing
@testable import OffstageKit

struct DisplayLayoutTests {
    private let main = CGRect(x: 0, y: 0, width: 1470, height: 956)
    private let size = CGSize(width: 1280, height: 800)
    private func touches(_ a: CGRect, _ b: CGRect) -> Bool { a.maxX >= b.minX && b.maxX >= a.minX && a.maxY >= b.minY && b.maxY >= a.minY }

    @Test func avoidsCornersWithAnAction() {
        let one = DisplayLayout(physical: [main], virtual: [:])
        #expect(one.spot(for: size, hot: []) == CGPoint(x: 1470, y: 956))
        #expect(one.spot(for: size, hot: [.bottomRight]) == CGPoint(x: -1280, y: 956))
        #expect(one.spot(for: size, hot: [.bottomRight, .bottomLeft]) == CGPoint(x: 1470, y: -800))
        #expect(one.spot(for: size, hot: [.bottomRight, .bottomLeft, .topRight]) == CGPoint(x: -1280, y: -800))
        #expect(one.spot(for: size, hot: Set(DisplayLayout.Corner.allCases)) == CGPoint(x: 1470, y: 956))
        #expect(DisplayLayout(physical: [], virtual: [:]).spot(for: size, hot: []) == nil)
    }

    @Test func neverSharesAnEdgeOrTouchesAHotCorner() {
        let others = [CGRect(x: 1470, y: 0, width: 1920, height: 1080), CGRect(x: -1920, y: -124, width: 1920, height: 1080),
                      CGRect(x: 100, y: -1080, width: 1920, height: 1080), CGRect(x: 1470, y: 749, width: 1440, height: 2560)]
        for other in others {
            for hot in [Set<DisplayLayout.Corner>(), [.bottomRight], [.bottomLeft], [.bottomRight, .bottomLeft], [.bottomRight, .topRight, .topLeft]] {
                var layout = DisplayLayout(physical: [main, other], virtual: [:])
                for id in 1...4 as ClosedRange<UInt32> {
                    let rect = CGRect(origin: layout.spot(for: size, hot: hot)!, size: size)
                    #expect((layout.physical + layout.virtual.values).allSatisfy { !VirtualScreen.adjoins($0, rect) })
                    for screen in layout.physical {
                        for corner in hot {
                            let p = CGPoint(x: corner.right ? screen.maxX : screen.minX, y: corner.bottom ? screen.maxY : screen.minY)
                            #expect(!touches(rect, CGRect(origin: p, size: .zero)))
                        }
                    }
                    #expect((layout.physical + layout.virtual.values).contains { touches($0, rect) })
                    layout.virtual[id] = rect
                }
            }
        }
    }

    @Test func chainsBehindADisplayAlreadyThere() {
        let first = CGRect(x: 1470, y: 956, width: 1400, height: 980)
        // The corner is taken already, even if it has an action now.
        let layout = DisplayLayout(physical: [main], virtual: [1: first])
        #expect(layout.spot(for: size, hot: [.bottomRight]) == CGPoint(x: 2870, y: 1936))
    }

    @Test func arrivesWhereNothingIsPushed() {
        let small = CGSize(width: 800, height: 600), wide = CGSize(width: 1472, height: 600), large = CGSize(width: 1920, height: 1160)
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080), right = CGRect(x: 1470, y: 0, width: 1920, height: 1080)
        func start(_ physical: [CGRect], _ virtual: [CGDirectDisplayID: CGRect] = [:], _ size: CGSize) -> CGSize? {
            DisplayLayout(physical: physical, virtual: virtual).arrival(for: size, main: main)
        }
        #expect(start([main], large) == nil)
        #expect(start([main, right], size) == nil)
        #expect(start([main, right], large) == small)
        #expect(start([main, left], size) == wide)
        #expect(start([main, left, right], size) == nil)
        let first: [CGDirectDisplayID: CGRect] = [1: CGRect(x: 1470, y: 956, width: 1280, height: 800)]
        #expect(start([main], first, size) == nil)
        #expect(start([main], first, large) == small)
        #expect(start([main, left], first, large) == wide)
        func start(_ physical: [CGRect], _ size: CGSize) -> CGSize? { start(physical, [:], size) }
    }

    @Test func identityFollowsTheArrangement() {
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080), right = CGRect(x: 1470, y: 0, width: 1920, height: 1080)
        let spot = CGPoint(x: 1470, y: 956)
        func id(_ physical: [CGRect], _ p: CGPoint) -> UInt32 { DisplayLayout(physical: physical, virtual: [:]).identity(at: p) }
        #expect(id([main, left], spot) == id([left, main], spot))
        #expect(Set([id([main], spot), id([main, left], spot), id([main, right], spot), id([main], CGPoint(x: -1280, y: 956)),
                     id([main], CGPoint(x: 1470, y: -800)), id([main], CGPoint(x: 2750, y: 1756)), id([main], CGPoint(x: 2870, y: 1936))]).count == 7)
        #expect(id([main], spot) < 1024)
    }
}
