import CoreGraphics
import Darwin
import Testing
@testable import OffstageKit

@MainActor
struct VirtualInputTests {
    @Test func processIdentityRequiresAKnownLiveProcess() throws {
        let current = try #require(ProcessBirth(getpid()))
        #expect(ProcessBirth(getpid()) == current)
        #expect(ProcessBirth(0) == nil)
        #expect(ProcessBirth(-1) == nil)
        #expect(ProcessBirth(Int32.max) == nil)
    }

    // No windows, permissions or CGEvent posting in the unit suite.
    @MainActor
    private final class Fixture {
        let area = CGRect(x: -1512, y: 1120, width: 1512, height: 982)
        var frame = CGRect(x: -1200, y: 1250, width: 500, height: 400)
        var observed: [VirtualInput.Delivery] = []
        var focused = true, active = false, dead = false, supported = true
        var above: [CGRect] = []
        func open() throws -> VirtualInput {
            try VirtualInput(area: area, frame: frame, observe: {
                guard !self.dead else { throw VirtualInput.Refusal.staleTarget }
                return .init(frame: self.frame, frontmost: self.active, focused: self.focused, obstruction: self.above)
            }, send: {
                guard self.supported else { throw VirtualInput.Refusal.unsupported }
                self.observed.append($0)
            })
        }
    }

    @Test func scrollAndUnicodeAreLocalAndRequireTheCorrectContext() throws {
        let f = Fixture(), d = try f.open()
        let id = try #require(d.lease)
        #expect(throws: VirtualInput.Refusal.noPosition) { try d.perform(.scroll(5,-30), lease: id) }
        try d.perform(.move(CGPoint(x:350,y:200)), lease:id)
        try d.perform(.scroll(5,-30), lease:id)
        try d.perform(.text("测"), lease:id)
        #expect(f.observed.suffix(3) == [.scroll(CGPoint(x:-1162,y:1320),5,-30), .unicode("测",true), .unicode("测",false)])
        f.focused = false
        #expect(throws: VirtualInput.Refusal.focusMismatch) { try d.perform(.text("q"),lease:id) }
        #expect(f.observed.count == 4)
    }

    @Test func clickUsesOnlyTheSessionPosition() throws {
        let f = Fixture(), other = Fixture()
        let mouse = try f.open(), second = try other.open()
        let id = try #require(mouse.lease)
        #expect(mouse.position == nil)
        #expect(throws: VirtualInput.Refusal.noPosition) { try mouse.perform(.down, lease: id) }
        try mouse.perform(.move(CGPoint(x: 350, y: 200)), lease: id)
        try mouse.perform(.down, lease: id)
        try mouse.perform(.up, lease: id)
        let destination = CGPoint(x: -1162, y: 1320)
        #expect(f.observed == [.pointer(.mouseMoved, destination), .pointer(.leftMouseDown, destination),
                               .pointer(.leftMouseUp, destination)])
        #expect(second.position == nil && other.observed.isEmpty)
        #expect(throws: VirtualInput.Refusal.staleLease) { try second.perform(.down, lease: id) }
    }

    @Test func refuseUnknownOrDifferentFocusBeforeTyping() throws {
        let f = Fixture(), mouse = try f.open()
        let id = try #require(mouse.lease)
        f.focused = false
        #expect(throws: VirtualInput.Refusal.focusMismatch) { try mouse.perform(.keyDown(0), lease: id) }
        f.active = true; f.focused = true
        #expect(throws: VirtualInput.Refusal.staleLease) { try mouse.perform(.keyDown(0), lease: id) }
        let next = try f.open()
        let nextID = try #require(next.lease)
        #expect(throws: VirtualInput.Refusal.interrupted) { try next.perform(.keyDown(0), lease: nextID) }
        #expect(next.lease == nil)
        #expect(f.observed.isEmpty)
    }

    @Test func recheckHitAndGeometryAtDown() throws {
        let f = Fixture(), mouse = try f.open()
        let id = try #require(mouse.lease)
        try mouse.perform(.move(CGPoint(x: 400, y: 200)), lease: id)
        f.above = [f.frame]
        #expect(throws: VirtualInput.Refusal.occluded) { try mouse.perform(.down, lease: id) }
        f.above = []
        #expect(throws: VirtualInput.Refusal.staleLease) { try mouse.perform(.down, lease: id) }
        let next = try f.open()
        let nextID = try #require(next.lease)
        f.frame.origin.x += 1
        #expect(throws: VirtualInput.Refusal.staleTarget) { try next.perform(.down, lease: nextID) }
        #expect(!mouse.pressed && f.observed.count == 1)
    }

    @Test func cancelDragReleasesOnlyOriginalTargetAndRevokesQueue() throws {
        let f = Fixture(), input = try f.open()
        let id = try #require(input.lease)
        try input.perform(.move(CGPoint(x: 390, y: 151)), lease: id)
        try input.perform(.down, lease: id)
        try input.perform(.move(CGPoint(x: 400, y: 170)), lease: id)
        try input.perform(.keyDown(0), lease: id)
        #expect(input.revoke())
        #expect(!input.pressed && input.keysHeld == 0 && input.position == nil)
        #expect(throws: VirtualInput.Refusal.staleLease) { try input.perform(.up, lease: id) }
        #expect(input.revoke())
        #expect(f.observed.count == 6)
        #expect(Array(f.observed.suffix(4)) == [.pointer(.leftMouseDragged, CGPoint(x: -1112, y: 1290)),
                                                .key(0, true), .pointer(.leftMouseUp, CGPoint(x: -1112, y: 1290)),
                                                .key(0, false)])
    }

    @Test func noReleaseToReplacementOrWrongDocument() throws {
        for removed in [true, false] {
            let f = Fixture(), input = try f.open()
            let id = try #require(input.lease)
            try input.perform(.keyDown(17), lease: id)
            f.dead = removed
            f.focused = false
            #expect(!input.revoke())
            #expect(!input.revoke())
            #expect(input.lease == nil)
            #expect(f.observed == [.key(17, true)])
        }
    }

    @Test func strictBoundsAndDeliveryFailures() throws {
        let f = Fixture(), input = try f.open()
        let id = try #require(input.lease)
        for p in [CGPoint.zero, CGPoint(x: -1, y: 1), CGPoint(x: CGFloat.nan, y: 180),
                  CGPoint(x: 812, y: 150), CGPoint(x: 350, y: 530)] {
            #expect(throws: VirtualInput.Refusal.outsideWindow) { try input.perform(.move(p), lease: id) }
        }
        f.supported = false
        #expect(throws: VirtualInput.Refusal.unsupported) { try input.perform(.move(CGPoint(x: 333, y: 222)), lease: id) }
        #expect(input.position == nil && f.observed.isEmpty)
        f.frame.origin.x = -100
        #expect(throws: VirtualInput.Refusal.outsideWindow) { _ = try f.open() }
    }

    @Test func duplicateEdgesDoNotDoubleClickOrType() throws {
        let f = Fixture(), input = try f.open()
        let id = try #require(input.lease)
        try input.perform(.move(CGPoint(x: 400, y: 180)), lease: id)
        try input.perform(.down, lease: id)
        #expect(throws: VirtualInput.Refusal.invalidSequence) { try input.perform(.down, lease: id) }
        try input.perform(.up, lease: id)
        #expect(throws: VirtualInput.Refusal.invalidSequence) { try input.perform(.up, lease: id) }
        try input.perform(.keyDown(45), lease: id)
        #expect(throws: VirtualInput.Refusal.invalidSequence) { try input.perform(.keyDown(45), lease: id) }
        try input.perform(.keyUp(45), lease: id)
        #expect(f.observed.count == 5)
    }

    @Test func staleRequestCannotCancelCurrentGestureButTakeoverDoes() throws {
        let f = Fixture(), mouse = try f.open(), prior = try f.open()
        let current = try #require(mouse.lease), old = try #require(prior.lease)
        try mouse.perform(.move(CGPoint(x: 400, y: 180)), lease: current)
        try mouse.perform(.down, lease: current)
        #expect(throws: VirtualInput.Refusal.staleLease) { try mouse.perform(.up, lease: old) }
        #expect(mouse.pressed && mouse.lease == current)
        f.active = true
        #expect(throws: VirtualInput.Refusal.interrupted) { try mouse.perform(.move(.zero), lease: current) }
        f.active = false
        #expect(mouse.lease == nil && mouse.revoke() && !mouse.pressed)
        #expect(f.observed.last == .pointer(.leftMouseUp, CGPoint(x: -1112, y: 1300)))
        #expect(throws: VirtualInput.Refusal.staleLease) { try mouse.perform(.down, lease: current) }
    }

    @Test func losingPermissionMidGestureKeepsUnconfirmedRelease() throws {
        let f = Fixture(), input = try f.open()
        let id = try #require(input.lease)
        try input.perform(.keyDown(32), lease: id)
        f.supported = false
        #expect(throws: VirtualInput.Refusal.unsupported) { try input.perform(.keyUp(32), lease: id) }
        f.supported = true
        #expect(input.lease == nil && !input.revoke() && !input.revoke())
        #expect(f.observed == [.key(32, true)])
    }
}
