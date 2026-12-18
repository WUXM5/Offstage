import CoreGraphics
import Testing
@testable import OffstageKit

struct DesktopArrangerTests {
    private let size = CGSize(width: 1512, height: 982)
    private let first = DesktopWindow(id: 12, pid: 53, title: "First",
                                      frame: CGRect(x: 137, y: 115, width: 1210, height: 619), resizable: true)
    private let second = DesktopWindow(id: 3, pid: 53, title: "Second",
                                       frame: CGRect(x: 899, y: 230, width: 603, height: 505), resizable: true)
    private let fixed = DesktopWindow(id: 27, pid: 54, title: "Fixed",
                                      frame: CGRect(x: 59, y: 185, width: 230, height: 408), resizable: false)

    private func apply(_ planner: inout DesktopArranger, _ windows: [DesktopWindow]) throws -> DesktopArrangement {
        planner.reconcile(windows)
        let plan = try #require(planner.plan(windows, in: size))
        planner.record(plan.action, before: windows, after: plan.targets)
        return plan
    }

    @Test func fillThenSplitThenRestoreBothLevels() throws {
        var planner = DesktopArranger()
        let full = try apply(&planner, [first])
        #expect(full.action == .fill && full.showsPreview)
        #expect(full.targets[0].frame == CGRect(origin: .zero, size: size))
        let original = full.targets + [second]
        let split = try apply(&planner, original)
        #expect(split.action == .split && split.showsPreview)
        #expect(split.targets.map(\.id) == [12, 3])
        #expect(split.targets.map(\.frame) == [CGRect(x: 0, y: 0, width: 756, height: 982),
                                               CGRect(x: 756, y: 0, width: 756, height: 982)])
        let restored = try apply(&planner, split.targets)
        #expect(restored.action == .restore && !restored.showsPreview)
        #expect(restored.targets == original)
        let single = try apply(&planner, [original[0]])
        #expect(single.action == .restore)
        #expect(single.targets == [first])
    }

    @Test func manualResizeAndMembershipInvalidateGroup() throws {
        var planner = DesktopArranger()
        var split = try apply(&planner, [first, second]).targets
        split[0].frame.size.width -= 40
        planner.reconcile(split)
        #expect(planner.plan(split, in: size)?.action == .split)
        let next = try apply(&planner, split)
        let restored = try apply(&planner, next.targets)
        #expect(restored.targets == split)
        let third = try apply(&planner, [first, second, fixed])
        #expect(third.action == .tile)
        let pair = Array(third.targets.prefix(2))
        planner.reconcile(pair)
        #expect(planner.plan(pair, in: size)?.action == .split)
    }

    @Test func windowAndScreenHistoryAreIndependent() throws {
        var a = DesktopArranger(), b = DesktopArranger()
        let full = try apply(&a, [first])
        #expect(b.plan([second], in: size)?.action == .fill)
        let split = try apply(&b, [first, second])
        #expect(a.plan(full.targets, in: size)?.action == .restore)
        #expect(b.plan(split.targets, in: size)?.action == .restore)
        a.reconcile([second])
        #expect(a.plan(full.targets, in: size)?.action == .fill)
        b.reconcile([])
        #expect(b.plan([], in: size) == nil)
    }

    @Test func fixedWindowIsOnlyMoved() throws {
        var planner = DesktopArranger()
        let single = try #require(planner.plan([fixed], in: size))
        #expect(!single.enabled && !single.showsPreview)
        let pair = try apply(&planner, [first, fixed])
        #expect(pair.action == .tile && !pair.showsPreview)
        #expect(pair.targets[1].frame == CGRect(origin: CGPoint(x: 756, y: 0), size: fixed.frame.size))
        let restored = try apply(&planner, pair.targets)
        #expect(restored.targets == [first, fixed])
    }

    @Test func useActualSizeAndKeepWholePointBoundaries() throws {
        var planner = DesktopArranger()
        let plan = try #require(planner.plan([first, second], in: CGSize(width: 1513, height: 981)))
        var actual = plan.targets
        #expect(actual[0].frame.maxX == actual[1].frame.minX)
        #expect(actual[1].frame.maxX == 1513)
        actual[0].frame.size.height -= 4
        planner.record(plan.action, before: [first, second], after: actual)
        let restored = try apply(&planner, actual)
        #expect(restored.targets == [first, second])
    }

    @Test func narrowSplitReservesTheEnforcedMinimumOnEitherSide() throws {
        let small = CGSize(width: 1024, height: 768)
        let half = CGRect(x: 0, y: 0, width: 512, height: 768)
        let wide = CGRect(x: 0, y: 0, width: 574, height: 768)
        #expect(DesktopArranger.fitSplit(left: half, right: half, in: small) == nil)
        let a = try #require(DesktopArranger.fitSplit(left: wide, right: half, in: small))
        #expect(a == [wide, CGRect(x: 574, y: 0, width: 450, height: 768)])
        let b = try #require(DesktopArranger.fitSplit(left: half, right: wide, in: small))
        #expect(b[0].width == 450 && b[1].minX == 450 && b[1].maxX == small.width)
    }
}
