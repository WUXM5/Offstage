import AppKit
import SwiftUI
import OffstageKit

/// 本机列表、桌面缩略图与预览使用同一套落点。只在主窗口自己里面传递编号，不接受外部粘贴板数据。
struct WindowDrop: ViewModifier {
    let radius: CGFloat
    var enabled = true
    let accept: (WindowDrag, CGPoint) -> Void
    @State private var active = false

    func body(content: Content) -> some View {
        content.background { if enabled { DropLocation(accept: accept, active: $active) } }
            .overlay {
                if active { RoundedRectangle(cornerRadius: radius + 4).strokeBorder(Theme.text, lineWidth: 3).padding(-4).allowsHitTesting(false) }
            }
    }
}

struct DropLocation: NSViewRepresentable {
    let accept: (WindowDrag, CGPoint) -> Void
    @Binding var active: Bool

    func makeNSView(context: Context) -> Spot {
        let spot = Spot()
        Spot.all.add(spot)
        return spot
    }

    func updateNSView(_ view: Spot, context: Context) {
        view.accept = accept
        view.highlight = { active = $0 }
    }

    final class Spot: NSView {
        static let all = NSHashTable<Spot>.weakObjects()
        var accept: ((WindowDrag, CGPoint) -> Void)?
        var highlight: ((Bool) -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        static func target(_ event: NSEvent) -> Spot? {
            all.allObjects.first { view in
                view.window != nil && view.window === event.window && !view.isHiddenOrHasHiddenAncestor &&
                    view.bounds.intersection(view.visibleRect).contains(view.convert(event.locationInWindow, from: nil))
            }
        }
    }
}

/// 拖动中的小图只存在于主窗口里，离开有效落点或取消时不改变窗口归属。
@MainActor
final class DesktopDrag {
    private let item: WindowDrag
    private weak var spot: DropLocation.Spot?
    private let image = NSImageView()
    private var size = CGSize(width: 34, height: 34)

    /// 有窗口小图就拖着小图，没有就拖应用图标
    init(_ item: WindowDrag, image shot: NSImage?, icon: NSImage?) {
        self.item = item
        image.image = shot ?? icon ?? NSApp.applicationIconImage
        image.imageScaling = .scaleProportionallyUpOrDown
        image.wantsLayer = true
        if let shot, shot.size.width > 0 {
            let k = min(150 / shot.size.width, 110 / shot.size.height)
            size = CGSize(width: shot.size.width * k, height: shot.size.height * k)
            image.shadow = NSShadow()
            image.layer?.shadowOpacity = 0.4
            image.layer?.shadowRadius = 14
            image.layer?.shadowOffset = CGSize(width: 0, height: -8)
        }
    }

    func update(_ event: NSEvent) {
        guard let content = event.window?.contentView else { return }
        if image.superview == nil { content.addSubview(image) }
        let p = content.convert(event.locationInWindow, from: nil)
        image.frame = CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height)
        let next = DropLocation.Spot.target(event)
        if next !== spot {
            spot?.highlight?(false)
            next?.highlight?(true)
            spot = next
        }
    }

    func finish(_ event: NSEvent? = nil) {
        image.removeFromSuperview()
        spot?.highlight?(false)
        if let event, let target = DropLocation.Spot.target(event) {
            target.accept?(item, target.convert(event.locationInWindow, from: nil))
        }
    }
}

struct WindowDragSource: NSViewRepresentable {
    let item: WindowDrag
    let image: NSImage?
    let icon: NSImage?
    let click: () -> Void

    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) { view.config = self }
    static func dismantleNSView(_ view: Source, coordinator: ()) { view.cancelOperation(nil) }

    final class Source: NSView {
        var config: WindowDragSource?
        private var start: CGPoint?
        private var drag: DesktopDrag?
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            start = event.locationInWindow
        }
        override func mouseDragged(with event: NSEvent) {
            guard let config, let start else { return }
            let p = event.locationInWindow
            if drag == nil && hypot(p.x - start.x, p.y - start.y) >= 4 {
                drag = DesktopDrag(config.item, image: config.image, icon: config.icon)
            }
            drag?.update(event)
        }
        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            if let drag { drag.finish(event); self.drag = nil }
            else { config?.click() }
        }
        override func cancelOperation(_ sender: Any?) {
            drag?.finish()
            drag = nil
            start = nil
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53, start != nil { cancelOperation(nil) }
            else { super.keyDown(with: event) }
        }
    }
}


/// 别的 App 拖标题栏时不会发粘贴板拖放。仅在置顶小窗可接收时观察系统拖动，
/// 按下和松开都要核对同一扇窗口，位置随指针一起改变才算。普通选字、拖文件不移窗。
struct MonitorDrop: NSViewRepresentable {
    let size: CGSize
    let accept: (Int, CGRect, CGPoint) -> Void
    @Binding var targeted: Bool

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.config = self }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }

    final class Observer: NSView {
        fileprivate var config: MonitorDrop?
        private var token: Any?
        private var start: (id: Int, pid: pid_t, frame: CGRect, mouse: CGPoint)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            token = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
                self?.observe(e)
            }
        }

        func stop() {
            if let token { NSEvent.removeMonitor(token) }
            token = nil
            start = nil
        }

        private func observe(_ event: NSEvent) {
            guard let config, let window, window.isVisible, !window.isMiniaturized, window.isOnActiveSpace,
                  let mouse = event.cgEvent?.location else { return }
            if event.type == .leftMouseDown {
                start = nil
                // WindowServer 的指针和 Dock 浮层也在 CGWindowList 里。直接使用系统命中的窗口编号。
                let id = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                guard id > 0, let row = Self.windowInfo(id),
                      let data = row[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: data), r.contains(mouse),
                      row[kCGWindowLayer as String] as? Int == 0,
                      let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                      NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                      mouse.y - r.minY <= 54 else { return }
                start = (id, pid, r, mouse)
                return
            }
            guard let held = start else { return }
            let local = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            let point = DesktopGeometry(config.size).point(local, in: bounds.size)
            let onTop = point != nil && NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
            defer {
                if event.type == .leftMouseUp {
                    start = nil
                    config.targeted = false
                }
            }
            guard onTop, let point else {
                if config.targeted { config.targeted = false }
                return
            }
            guard let row = Self.windowInfo(held.id), row[kCGWindowOwnerPID as String] as? pid_t == held.pid,
                  let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let now = CGRect(dictionaryRepresentation: data),
                  now.size == held.frame.size,
                  hypot(now.minX - held.frame.minX, now.minY - held.frame.minY) > 5 else { return }
            if event.type == .leftMouseUp {
                let delta = CGPoint(x: mouse.x - held.mouse.x, y: mouse.y - held.mouse.y)
                guard DesktopGeometry.followsTitleDrag(from: held.frame, to: now, delta: delta) else { return }
                config.accept(held.id, held.frame, point)
            } else if !config.targeted { config.targeted = true }
        }

        private static func windowInfo(_ id: Int) -> [String: Any]? {
            let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(id)) as? [[String: Any]]
            return rows?.first
        }
    }
}
