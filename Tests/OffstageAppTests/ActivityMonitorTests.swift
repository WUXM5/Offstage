import AppKit
import SwiftUI
import Testing
@testable import OffstageApp

@MainActor
struct ActivityMonitorTests {
    // Never show a window or post events to the user's session.
    @Test func dragRoutesToTheMonitorAndLeavesControlsClickable() throws {
        _ = NSApplication.shared
        let model = AppModel()
        model.showDemo = true
        let frame = NSRect(x: 0, y: 0, width: 770, height: 510)
        let panel = PassivePanel(frame: frame, title: "Test", monitor: true)
        defer { panel.orderOut(nil) }
        let body = ActivityMonitor(id: "offstage-demo", close: {}, pin: { _ in })
            .environmentObject(model).frame(width: frame.width, height: frame.height)
        let view = PassiveHost(rootView: body)
        panel.contentView = view
        view.layoutSubtreeIfNeeded()
        #expect(!panel.isVisible)
        for point in [NSPoint(x: 70, y: 492), NSPoint(x: 370, y: 492),
                      NSPoint(x: 385, y: 250), NSPoint(x: 250, y: 20)] {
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
        for x: CGFloat in [21, 748] {
            let button = try #require(view.hitTest(NSPoint(x: x, y: 492)))
            #expect(button.identifier?.rawValue != "notice.monitor.drag")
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
