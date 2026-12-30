import CoreGraphics
import Foundation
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

    @Test func identitiesAreReusedUnlessMacOSWouldMoveADisplay() throws {
        let spot = CGRect(origin: CGPoint(x: 1470, y: 956), size: size), elsewhere = spot.offsetBy(dx: -2750, dy: 0)
        let next = CGRect(origin: CGPoint(x: 2750, y: 1756), size: size), name: (UInt32) -> String = { "v\($0)" }
        var memory = DisplayMemory(), online = ["real": main]
        func pick(_ frame: CGRect, known: Bool = false) -> UInt32? { memory.serial(from: 5, online: online, frame: frame, name: name, known: known) }
        #expect(pick(spot) == 5 && pick(spot, known: true) == nil)
        online["v5"] = spot
        memory.note(online)
        // The one connected keeps its identity to itself.
        #expect(pick(next) == 6)
        online["v6"] = next
        memory.note(online)
        // The same place again, also after a relaunch.
        online = ["real": main]
        memory = try JSONDecoder().decode(DisplayMemory.self, from: JSONEncoder().encode(memory))
        #expect(pick(spot) == 5 && pick(spot, known: true) == 5)
        // While the screens sleep, only one that macOS puts in the right place by itself will do.
        #expect(pick(elsewhere, known: true) == nil)
        // macOS would put it back to the old place, or change its size, or move the real display. Only the last arrangement counts.
        #expect(pick(elsewhere) == 6 && pick(CGRect(origin: spot.origin, size: main.size)) == 6)
        online["real"] = main.offsetBy(dx: 100, dy: 0)
        #expect(pick(spot) == 6)
        // Another set of displays has no arrangement yet.
        online = ["real": main, "second": main.offsetBy(dx: 1470, dy: 0)]
        #expect(pick(elsewhere) == 5)
        online = ["real": main, "v5": elsewhere]
        memory.note(online)
        online["v5"] = nil
        #expect(pick(elsewhere) == 5 && pick(spot) == 6)
    }
}
