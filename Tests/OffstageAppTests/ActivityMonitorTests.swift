import AppKit
import SwiftUI
import Testing
@testable import OffstageApp

@MainActor
struct ActivityMonitorTests {
    // Never show a window or post events to the user's session.
    private func small(hover: Bool) -> (AppModel, PassivePanel, PassiveHost<some View>) {
        _ = NSApplication.shared
        let model = AppModel()
        model.showDemo = true
        let frame = NSRect(x: 0, y: 0, width: 440, height: 275)
        let panel = PassivePanel(frame: frame, title: "Test", monitor: true)
        let body = SmallWindow(id: "offstage-demo", ratio: 1.6, hover: hover, close: {}, pin: { _ in }, expand: { _ in }).environmentObject(model)
        let view = PassiveHost(rootView: body)
        view.sizingOptions = []
        panel.contentView = view
        panel.setFrame(frame, display: false)
        view.layoutSubtreeIfNeeded()
        return (model, panel, view)
    }

    @Test func dragRoutesToTheMonitorAndLeavesControlsClickable() throws {
        let (model, panel, view) = small(hover: true)
        defer { panel.orderOut(nil); withExtendedLifetime(model) {} }
        #expect(!panel.isVisible)
        for point in [NSPoint(x: 180, y: 254), NSPoint(x: 220, y: 130), NSPoint(x: 60, y: 14)] {
            let target = try #require(view.hitTest(point))
            try #require(target.identifier?.rawValue == "notice.monitor.drag")
            #expect(target.acceptsFirstMouse(for: nil))
            #expect(!target.acceptsFirstResponder)
            func event(_ type: NSEvent.EventType, _ offset: CGFloat) throws -> NSEvent {
                let p = NSPoint(x: point.x + offset, y: point.y - offset)
                return try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let origin = panel.frame.origin
            target.mouseDown(with: try event(.leftMouseDown, 0))
            #expect(panel.frame.origin == origin)
            target.mouseDragged(with: try event(.leftMouseDragged, 12))
            #expect(panel.frame.origin == NSPoint(x: origin.x + 12, y: origin.y - 12))
            // Each event is relative to the current window position.
            target.mouseDragged(with: try event(.leftMouseDragged, -4))
            target.mouseUp(with: try event(.leftMouseUp, 0))
            target.mouseDragged(with: try event(.leftMouseDragged, 7))
            #expect(panel.frame.origin == NSPoint(x: origin.x + 8, y: origin.y - 8))
            #expect(!panel.isVisible)
        }
        for x: CGFloat in [21, 385, 418] {
            let button = try #require(view.hitTest(NSPoint(x: x, y: 254)))
            #expect(button.identifier?.rawValue != "notice.monitor.drag")
        }
    }

    /// 没移上去时按键看不见，也不能挡着拖动
    @Test func hiddenControlsDoNotTakeClicks() throws {
        let (model, panel, view) = small(hover: false)
        defer { panel.orderOut(nil); withExtendedLifetime(model) {} }
        for x: CGFloat in [21, 418] {
            #expect(try #require(view.hitTest(NSPoint(x: x, y: 254))).identifier?.rawValue == "notice.monitor.drag")
        }
    }

    @Test func cornerResizesFromTheTopLeftAndKeepsTheRatio() throws {
        let (model, panel, view) = small(hover: false)
        defer { panel.orderOut(nil); withExtendedLifetime(model) {} }
        let corner = try #require(view.hitTest(NSPoint(x: 434, y: 6)))
        #expect(corner.identifier?.rawValue != "notice.monitor.drag")
        func event(_ type: NSEvent.EventType, _ p: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let before = panel.frame
        corner.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 434, y: 6)))
        corner.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: 514, y: 6)))
        #expect(panel.frame.width == 520 && panel.frame.height == 325)
        #expect(panel.frame.minX == before.minX && panel.frame.maxY == before.maxY)
        #expect(!panel.isVisible)
    }

    /// 几个小窗往上摞，不互相盖住，也不出屏幕
    @Test func smallWindowsStackWithoutOverlap() {
        let room = CGRect(x: 0, y: 0, width: 1512, height: 920), size = CGSize(width: 440, height: 275)
        var placed: [CGRect] = []
        for _ in 0..<5 {
            let next = AgentActivity.corner(in: room, size: size, others: placed)
            #expect(room.contains(next))
            #expect(!placed.contains { $0.intersects(next) })
            placed.append(next)
        }
    }

    @Test func monitorOnlyIsMovableAndNeitherPanelCanActivate() {
        _ = NSApplication.shared
        for monitor in [false, true] {
            let panel = PassivePanel(frame: NSRect(x: 0, y: 0, width: 320, height: 240), title: "", monitor: monitor)
            #expect(panel.isMovable == monitor)
            #expect(!panel.canBecomeKey && !panel.canBecomeMain)
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(!panel.isVisible)
        }
    }
}
