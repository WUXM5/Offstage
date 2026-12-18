import CoreGraphics
import Testing
@testable import OffstageKit

struct DesktopGeometryTests {
    let desktop = DesktopGeometry(CGSize(width: 1280, height: 720))

    @Test func aspectFitAndBlackBars() {
        let view = CGSize(width: 640, height: 480)
        #expect(desktop.image(in: view) == CGRect(x: 0, y: 60, width: 640, height: 360))
        #expect(desktop.point(CGPoint(x: 160, y: 150), in: view) == CGPoint(x: 320, y: 180))
        #expect(desktop.point(CGPoint(x: 2, y: 59), in: view) == nil)
        #expect(desktop.point(CGPoint(x: 1, y: 420), in: view) == nil)
        #expect(desktop.point(.zero, in: .zero) == nil)
        let wide = CGSize(width: 900, height: 360)
        #expect(desktop.point(CGPoint(x: 130, y: 0), in: wide) == .zero)
        #expect(desktop.point(CGPoint(x: 128, y: 180), in: wide) == nil)
    }

    @Test func dropAndMoveInsideDisplay() {
        let calc = CGSize(width: 230, height: 408)
        let bottom = desktop.placement(at: CGPoint(x: 1280, y: 720), window: calc, index: 0, fixed: true)
        #expect(bottom == CGRect(x: 1050, y: 312, width: 230, height: 408))
        let moved = desktop.adjust(bottom, delta: CGPoint(x: -1200, y: -340), edges: [])
        #expect(moved == CGRect(origin: .zero, size: calc))
        let large = desktop.placement(at: nil, window: CGSize(width: 2000, height: 1000), index: 2, fixed: false)
        #expect(CGRect(origin: .zero, size: desktop.size).contains(large))
        #expect(large.width == large.height * 2)
    }

    @Test func resizePreservesOppositeCorner() {
        let r = CGRect(x: 80, y: 200, width: 600, height: 460)
        let bigger = desktop.adjust(r, delta: CGPoint(x: -500, y: -120), edges: [.top, .left])
        #expect(bigger == CGRect(x: 0, y: 80, width: 680, height: 580))
        let smaller = desktop.adjust(r, delta: CGPoint(x: -900, y: -900), edges: [.right, .bottom])
        #expect(smaller == CGRect(x: 80, y: 200, width: 160, height: 96))
        let clamped = desktop.adjust(r, delta: CGPoint(x: 900, y: 900), edges: [.right, .bottom])
        #expect(clamped == CGRect(x: 80, y: 200, width: 1200, height: 520))
    }

    @Test func titleBarCanReachMonitorAfterDockStopsWindow() {
        let start = CGRect(x: 189, y: 114, width: 586, height: 488)
        let delta = CGPoint(x: 229, y: 129)
        let end = CGRect(x: 417, y: 219, width: 586, height: 488)
        #expect(DesktopGeometry.followsTitleDrag(from: start, to: end, delta: delta))
        #expect(DesktopGeometry.followsTitleDrag(from: start, to: start.offsetBy(dx: 229, dy: 129), delta: delta))
        #expect(!DesktopGeometry.followsTitleDrag(from: start, to: start, delta: delta))
        #expect(!DesktopGeometry.followsTitleDrag(from: start, to: end.insetBy(dx: 1, dy: 1), delta: delta))
        #expect(!DesktopGeometry.followsTitleDrag(from: start, to: end, delta: CGPoint(x: -229, y: -129)))
        #expect(DesktopGeometry.followsTitleDrag(from: CGRect(x: 218, y: 143, width: 586, height: 488),
                                                 to: CGRect(x: 485, y: 247, width: 586, height: 488),
                                                 delta: CGPoint(x: 279, y: 213)))
    }

    @Test @MainActor func tileMatchesQuickRecording() {
        let area = CGRect(origin: .zero, size: desktop.size)
        for count in 0...12 {
            let cells = Recorder.tile(count, in: desktop.size)
            #expect(cells.count == count)
            for (i, cell) in cells.enumerated() {
                #expect(area.contains(cell))
                #expect(!cells.prefix(i).contains { $0.intersection(cell).width * $0.intersection(cell).height > 0 })
            }
        }
    }
}
