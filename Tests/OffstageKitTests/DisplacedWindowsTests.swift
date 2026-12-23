import CoreGraphics
import Testing
@testable import OffstageKit

struct DisplacedWindowsTests {
    private let home = CGRect(x: -1100, y: 200, width: 600, height: 400)
    private let thrown = CGRect(x: 352, y: 220, width: 600, height: 400)
    private func at(_ frame: CGRect, pid: pid_t = 9) -> [Int: Windows.VisibleWindow] { [7: .init(pid: pid, frame: frame)] }

    @Test func returnsAThrownWindowThenSettles() {
        var windows = DisplacedWindows(at(home))
        #expect(windows.check(at(thrown), pointer: nil) == [7: home])
        for _ in 0..<3 { #expect(!windows.settled); #expect(windows.check(at(home), pointer: nil).isEmpty) }
        #expect(windows.settled)
    }

    @Test func noticesAnAppThatReactsLate() {
        var windows = DisplacedWindows(at(home))
        for _ in 0..<2 { #expect(windows.check(at(home), pointer: nil).isEmpty) }
        #expect(windows.check(at(thrown), pointer: nil) == [7: home])
        #expect(!windows.settled)
    }

    /// The user selects text elsewhere while the display connects.
    @Test func keepsAskingWhileTheUserDragsSomethingElse() {
        var windows = DisplacedWindows(at(home))
        for x in 0..<5 { #expect(windows.check(at(thrown), pointer: CGPoint(x: 1300 + x, y: 800)) == [7: home]) }
        #expect(!windows.settled)
    }

    @Test func leavesAWindowTheUserDragged() {
        // The first sample already sees it moved, with the button up or down.
        var windows = DisplacedWindows(at(home))
        let dropped = home.offsetBy(dx: 40, dy: 0)
        #expect(windows.check(at(dropped), pointer: CGPoint(x: -700, y: 210)).isEmpty)
        #expect(windows.check(at(dropped), pointer: CGPoint(x: 900, y: 500)).isEmpty)
        #expect(windows.isEmpty)
        // Dragging the left edge keeps the pointer slightly outside.
        windows = DisplacedWindows(at(home))
        let wider = CGRect(x: -1150, y: 200, width: 650, height: 400)
        #expect(windows.check(at(wider), pointer: CGPoint(x: -1153, y: 380)).isEmpty)
    }

    @Test func onlyRealAttemptsCount() {
        var windows = DisplacedWindows(at(home))
        for _ in 0..<5 { #expect(windows.check(at(thrown), pointer: nil) == [7: home]) }
        for _ in 0..<3 { windows.attempted(7) }
        for _ in 0..<3 { #expect(windows.check(at(thrown), pointer: nil).isEmpty) }
        #expect(windows.settled)
    }

    @Test func ignoresClosedAndRecycledWindows() {
        var windows = DisplacedWindows(at(home))
        #expect(windows.check([:], pointer: nil).isEmpty)
        #expect(windows.check(at(thrown, pid: 10), pointer: nil).isEmpty)
        #expect(DisplacedWindows([:]).settled)
    }
}
