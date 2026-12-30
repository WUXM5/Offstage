import AppKit

/// Decode only the "workspace" object from a desktop grant. It contains no
/// controller credentials. All rectangles except appKitArea use global Quartz
/// points with the origin at the upper left.
public struct OffstageWorkspace: Decodable, Equatable, Sendable {
    public struct Rect: Decodable, Equatable, Sendable {
        public let x, y, width, height: CGFloat
        public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

        init(_ r: CGRect) {
            x = r.minX
            y = r.minY
            width = r.width
            height = r.height
        }
    }

    public let display: CGDirectDisplayID
    public let bounds, workArea, area, appKitArea: Rect
    public let scale: CGFloat
    public let pixelWidth, pixelHeight: Int

    package init(display: CGDirectDisplayID, bounds: CGRect, screen: CGRect, visible: CGRect,
                 area: CGRect, scale: CGFloat, pixels: CGSize) {
        self.display = display
        self.bounds = Rect(bounds)
        self.area = Rect(area)
        self.scale = scale
        self.pixelWidth = Int(pixels.width)
        self.pixelHeight = Int(pixels.height)
        workArea = Rect(CGRect(x: bounds.minX + visible.minX - screen.minX,
                              y: bounds.minY + screen.maxY - visible.maxY, width: visible.width, height: visible.height))
        appKitArea = Rect(CGRect(x: screen.minX + area.minX - bounds.minX,
                                 y: screen.maxY - (area.maxY - bounds.minY), width: area.width, height: area.height))
    }

    @MainActor
    package static func current(display id: CGDirectDisplayID, area: CGRect) -> Self? {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }), CGDisplayIsActive(id) == 1 || CGDisplayIsAsleep(id) == 1, CGDisplayIsMain(id) == 0,
              CGDisplayIsInMirrorSet(id) == 0, CGDisplayBounds(id).contains(area), !area.isEmpty else { return nil }
        // CGDisplayCopyDisplayMode can return nil for good after an earlier
        // display disconnects and another one connects.
        let bounds = CGDisplayBounds(id), scale = screen.backingScaleFactor
        return Self(display: id, bounds: bounds, screen: screen.frame, visible: screen.visibleFrame,
                    area: area, scale: scale, pixels: CGSize(width: bounds.width * scale, height: bounds.height * scale))
    }

    /// Usable window space in input coordinates, clipped to the grant.
    public var usable: CGRect {
        area.cgRect.intersection(workArea.cgRect).offsetBy(dx: -area.x, dy: -area.y)
    }

    public func globalFrame(_ local: CGRect) -> CGRect? {
        guard local.width > 0, local.height > 0, usable.contains(local) else { return nil }
        return local.offsetBy(dx: area.x, dy: area.y)
    }

    public func appKitFrame(_ local: CGRect) -> CGRect? {
        guard globalFrame(local) != nil else { return nil }
        return CGRect(x: appKitArea.x + local.minX, y: appKitArea.cgRect.maxY - local.maxY,
                      width: local.width, height: local.height)
    }

    /// Backing pixels of the full display, distinct from a window capture.
    public func displayPixel(_ local: CGPoint) -> CGPoint? {
        guard CGRect(origin: .zero, size: area.cgRect.size).contains(local) else { return nil }
        return CGPoint(x: (local.x + area.x - bounds.x) * scale, y: (local.y + area.y - bounds.y) * scale)
    }

    /// `NSApp.isActive` is also true after `offstage desktop activate`, when the user still has the front.
    @MainActor
    private static var isFront: Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier }

    public enum PlacementError: Error { case invalidWorkspace, unexpectedWindow, placementFailed }

    /// For a cooperating background app's own not-yet-shown windows. Call for
    /// every document. Leave the foreground application and key window alone.
    @MainActor
    public func showInactive(_ window: NSWindow, at local: CGRect) throws {
        guard let frame = appKitFrame(local), Self.current(display: display, area: area.cgRect) == self
        else { throw PlacementError.invalidWorkspace }
        guard !Self.isFront, !window.isVisible, !window.isMiniaturized, window.parent == nil,
              !window.styleMask.contains(.fullScreen), NSApp.modalWindow == nil else { throw PlacementError.unexpectedWindow }
        window.setFrame(frame, display: false, animate: false)
        guard window.frame == frame, !window.isVisible, !Self.isFront,
              Self.current(display: display, area: area.cgRect) == self else { throw PlacementError.placementFailed }
        window.orderFront(nil)
        guard window.frame == frame, !Self.isFront else {
            window.orderOut(nil)
            throw PlacementError.placementFailed
        }
    }
}
