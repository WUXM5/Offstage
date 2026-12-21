import AppKit
import SwiftUI
import Testing
@testable import OffstageApp

@MainActor
struct ActivityMonitorTests {
    // Never show a window or post events to the user's session.
    private final class DragProbe: NSPanel {
        var drags = 0
        override func performDrag(with event: NSEvent) { drags += 1 }
    }

    @Test func dragRoutesToTheMonitorAndLeavesControlsClickable() throws {
        _ = NSApplication.shared
        let model = AppModel()
        model.showDemo = true
        let frame = NSRect(x: 0, y: 0, width: 770, height: 510)
        let panel = DragProbe(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                              backing: .buffered, defer: false)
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
            let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            target.mouseDown(with: event)
        }
        #expect(panel.drags == 4)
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
