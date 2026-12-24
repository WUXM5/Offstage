import AppKit
import OffstageKit

/// 真鼠标一按下，系统就让别的应用收起开着的菜单，虚拟屏里的也一样，画面收到点击时菜单已经没了（2026-12-24 虚拟机实测）。
/// 点在画面中的菜单上时，这一下不让系统看到，只交给那个菜单。别的点击照常放行。
@MainActor
final class MenuTap {
    private weak var view: NSView?
    /// 画面里的一点对应虚拟屏上的位置
    private let locate: (NSPoint) -> CGPoint?
    private let owns: (pid_t) -> Bool
    private var menu: Windows.Surface?
    private var port: CFMachPort?

    init?(_ view: NSView, owns: @escaping (pid_t) -> Bool, locate: @escaping (NSPoint) -> CGPoint?) {
        self.view = view
        self.owns = owns
        self.locate = locate
        let mask = [CGEventType.leftMouseDown, .leftMouseUp].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                let taken = MainActor.assumeIsolated { Unmanaged<MenuTap>.fromOpaque(context!).takeUnretainedValue().hear(type, event) }
                return taken ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        self.port = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    private func hear(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout, let port { CGEvent.tapEnable(tap: port, enable: true) }
        guard type == .leftMouseDown || type == .leftMouseUp, let view, let window = view.window, let top = NSScreen.screens.first?.frame.height else { return false }
        let spot = NSPoint(x: event.location.x, y: top - event.location.y)
        let local = view.convert(window.convertPoint(fromScreen: spot), from: nil)
        if type == .leftMouseUp {
            guard let menu else { return false }
            self.menu = nil
            guard let p = locate(local) else { return true }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                e?.flags = event.flags
                menu.take(e, at: p)
            }
            return true
        }
        guard window.isKeyWindow, view.bounds.contains(local), NSWindow.windowNumber(at: spot, belowWindowWithWindowNumber: 0) == window.windowNumber,
              let p = locate(local), let found = Windows.at(p), found.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)), owns(found.pid) else { return false }
        menu = found // 松手时再点，原因见 InputView.press
        return true
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        port = nil
    }
}
