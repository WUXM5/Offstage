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
        var above: [VirtualInput.Cover] = []
        var falls = false
        var systemDrag = false
        var life = VirtualInput.Life.open
        func open() throws -> VirtualInput {
            try VirtualInput(area: area, frame: frame, observe: { _ in
                guard !self.dead else { throw VirtualInput.Refusal.staleTarget }
                return .init(frame: self.frame, frontmost: self.active, focused: { self.focused }, covers: self.above, falls: { _ in self.falls }, systemDrag: self.systemDrag)
            }, life: { self.life }, send: {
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

    @Test func buttonsClicksAndModifiersReachTheEvent() throws {
        let f = Fixture(), d = try f.open()
        let id = try #require(d.lease), at = CGPoint(x: -1162, y: 1320)
        var manner = VirtualInput.Manner()
        manner.button = .right
        manner.count = 2
        manner.modifiers = .maskCommand
        try d.perform(.move(CGPoint(x: 350, y: 200)), lease: id)
        try d.perform(.down, lease: id, manner: manner)
        try d.perform(.up, lease: id)
        var released = manner
        released.modifiers = []
        #expect(f.observed.suffix(2) == [.pointer(.rightMouseDown, at, manner), .pointer(.rightMouseUp, at, released)])
        // A held modifier key applies to what follows, and only while it is down.
        try d.perform(.keyDown(56), lease: id)
        try d.perform(.keyDown(0), lease: id)
        try d.perform(.keyUp(0), lease: id)
        try d.perform(.keyUp(56), lease: id)
        try d.perform(.keyDown(0), lease: id)
        #expect(f.observed.suffix(5) == [.key(56, true, .maskShift), .key(0, true, .maskShift), .key(0, false, .maskShift),
                                         .key(56, false), .key(0, true)])
    }

    @Test func menusAndSheetsTakeWhatLandsOnThem() throws {
        let f = Fixture(), d = try f.open(), id = try #require(d.lease)
        // It reaches past the lower right corner of the window.
        let menu = VirtualInput.Cover(frame: CGRect(x: -900, y: 1500, width: 300, height: 300), window: 7)
        let beyond = CGPoint(x: 850, y: 600), global = CGPoint(x: -662, y: 1720)
        #expect(throws: VirtualInput.Refusal.outsideWindow) { try d.perform(.move(beyond), lease: id) }
        f.above = [menu]
        try d.perform(.move(beyond), lease: id)
        try d.perform(.down, lease: id)
        // Choosing an item closes the menu. The button goes up where it went down.
        f.above = []
        try d.perform(.up, lease: id)
        #expect(f.observed == [.pointer(.mouseMoved, global, into: menu), .pointer(.leftMouseDown, global, into: menu), .pointer(.leftMouseUp, global, into: menu)])
        // Another app in front of the menu keeps its clicks, and an overlay without mouse events lets them through.
        let inside = CGPoint(x: 700, y: 450)
        f.above = [.init(frame: menu.frame), menu]
        f.falls = true
        try d.perform(.move(inside), lease: id)
        #expect(f.observed.last == .pointer(.mouseMoved, CGPoint(x: -812, y: 1570)))
        f.falls = false
        #expect(throws: VirtualInput.Refusal.occluded) { try d.perform(.down, lease: id) }
    }

    @Test func hidingTheUsersOtherAppsIsRefused() throws {
        let f = Fixture(), d = try f.open()
        let id = try #require(d.lease)
        try d.perform(.keyDown(55), lease: id)
        try d.perform(.keyDown(58), lease: id)
        #expect(throws: VirtualInput.Refusal.unsupported) { try d.perform(.keyDown(4), lease: id) }
        #expect(d.keysHeld == 0 && !f.observed.contains(.key(4, true, [.maskCommand, .maskAlternate])))
    }

    @Test func aPressedPointerMayLeaveItsWindowAndResizeIt() throws {
        let f = Fixture(), d = try f.open()
        let id = try #require(d.lease)
        try d.perform(.move(CGPoint(x: 810, y: 528)), lease: id)
        try d.perform(.down, lease: id)
        f.frame.size = CGSize(width: 520, height: 420)
        try d.perform(.move(CGPoint(x: 840, y: 560)), lease: id)
        #expect(d.frame == f.frame)
        // A menu that opened under the press does not take the release.
        f.above = [.init(frame: f.frame)]
        try d.perform(.up, lease: id)
        #expect(!d.pressed && f.observed.last == .pointer(.leftMouseUp, CGPoint(x: -672, y: 1680)))
        #expect(throws: VirtualInput.Refusal.outsideWindow) { try d.perform(.move(CGPoint(x: 900, y: 560)), lease: id) }
        // Without a press the frame must not change.
        f.above = []
        f.frame.size.width += 1
        #expect(throws: VirtualInput.Refusal.staleTarget) { try d.perform(.move(CGPoint(x: 400, y: 200)), lease: id) }
    }

    @Test func aSystemDragEndsWithACleanRelease() throws {
        let f = Fixture(), d = try f.open()
        let id = try #require(d.lease)
        try d.perform(.move(CGPoint(x: 400, y: 200)), lease: id)
        try d.perform(.down, lease: id)
        f.systemDrag = true
        #expect(throws: VirtualInput.Refusal.systemDrag) { try d.perform(.move(CGPoint(x: 420, y: 220)), lease: id) }
        try d.perform(.up, lease: id)
        #expect(!d.pressed && d.lease == id)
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
        f.above = [.init(frame: f.frame)]
        #expect(throws: VirtualInput.Refusal.occluded) { try mouse.perform(.down, lease: id) }
        #expect(!mouse.pressed && f.observed.count == 1)
        // Nothing was sent, so the same click can follow once the other window is gone.
        f.above = []
        try mouse.perform(.down, lease: id)
        try mouse.perform(.up, lease: id)
        #expect(f.observed.count == 3)
        f.frame.origin.x += 1
        #expect(throws: VirtualInput.Refusal.staleTarget) { try mouse.perform(.down, lease: id) }
        #expect(throws: VirtualInput.Refusal.staleLease) { try mouse.perform(.down, lease: id) }
        #expect(!mouse.pressed && f.observed.count == 3)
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

    /// ⌘N, ⌘W and ⌘Q change windows between the press and the release.
    @Test func aKeyIsLetGoWhateverItDidToTheWindow() throws {
        for revoked in [true, false] {
            for life in [VirtualInput.Life.open, .windowClosed, .exited] {
                let f = Fixture(), input = try f.open()
                let id = try #require(input.lease)
                try input.perform(.keyDown(13), lease: id)
                f.dead = life != .open
                f.focused = false
                f.life = life
                if revoked { #expect(input.revoke()) } else { try input.perform(.keyUp(13), lease: id) }
                #expect(input.keysHeld == 0)
                #expect(f.observed == (life == .exited ? [.key(13, true)] : [.key(13, true), .key(13, false)]))
            }
        }
    }

    @Test func aButtonIsNeverLetGoOverAnotherWindow() throws {
        for life in [VirtualInput.Life.open, .windowClosed, .exited] {
            let f = Fixture(), input = try f.open()
            let id = try #require(input.lease)
            try input.perform(.move(CGPoint(x: 400, y: 180)), lease: id)
            try input.perform(.down, lease: id)
            f.dead = true
            f.life = life
            // While the window is still there and does not answer, the outcome is unknown.
            #expect(input.revoke() == (life != .open) && input.revoke() == (life != .open))
            #expect(f.observed.count == 2)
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
