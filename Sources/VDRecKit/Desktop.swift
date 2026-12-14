import AppKit

/// 屏幕原点是画面（不含系统菜单栏）的左上角。以下窗口矩形、指针、落点一律用点。
public struct DesktopWindow: Identifiable, Equatable {
    public let id: Int
    public let pid: pid_t
    public let title: String
    public let frame: CGRect
    public let resizable: Bool
}

public struct DesktopLayout: Equatable {
    public let area: CGRect
    /// 从前往后。重叠处只有最前方的窗口可以接收输入。
    public let windows: [DesktopWindow]
    public let temporary: Bool
}

public struct DesktopGeometry {
    public let size: CGSize
    public init(_ size: CGSize) { self.size = size }

    /// 预览层用 resizeAspect，拖动时的黑边不能映射到桌面内。
    public func image(in view: CGSize) -> CGRect {
        let k = min(view.width / size.width, view.height / size.height)
        let w = size.width * k, h = size.height * k
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    public func point(_ p: CGPoint, in view: CGSize) -> CGPoint? {
        let r = image(in: view)
        guard r.contains(p) else { return nil }
        return CGPoint(x: (p.x - r.minX) * size.width / r.width, y: (p.y - r.minY) * size.height / r.height)
    }

    public func fit(_ r: CGRect, fixed: Bool = false) -> CGRect {
        let w = fixed ? r.width : min(size.width, max(1, r.width.rounded()))
        let h = fixed ? r.height : min(size.height, max(1, r.height.rounded()))
        return CGRect(x: max(0, min(size.width - w, r.origin.x.rounded())),
                      y: max(0, min(size.height - h, r.origin.y.rounded())), width: w, height: h)
    }

    public func placement(at p: CGPoint?, window: CGSize, index: Int, fixed: Bool) -> CGRect {
        let k = fixed ? 1 : min(1, size.width * 0.8 / window.width, size.height * 0.82 / window.height)
        let w = window.width * k, h = window.height * k
        let step = CGFloat(index % 6) * 28
        let origin = p.map { CGPoint(x: $0.x - w / 2, y: $0.y - min(32, h / 4)) }
            ?? CGPoint(x: (size.width - w) * 0.32 + step, y: (size.height - h) * 0.32 + step)
        return fit(CGRect(origin: origin, size: CGSize(width: w, height: h)), fixed: fixed)
    }

    /// 系统限位和吸附会让窗口短于指针的位移。只要求同一扇等大窗口确实沿拖动方向移动。
    public static func followsTitleDrag(from start: CGRect, to end: CGRect, delta: CGPoint) -> Bool {
        let dx = end.minX - start.minX, dy = end.minY - start.minY
        return start.size == end.size && hypot(dx, dy) > 5 && dx * delta.x + dy * delta.y > 0
    }

    public struct Edges: OptionSet {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let left = Edges(rawValue: 1)
        public static let right = Edges(rawValue: 2)
        public static let top = Edges(rawValue: 4)
        public static let bottom = Edges(rawValue: 8)
    }

    public func adjust(_ r: CGRect, delta: CGPoint, edges: Edges) -> CGRect {
        if edges.isEmpty { return fit(r.offsetBy(dx: delta.x, dy: delta.y), fixed: true) }
        var x = r.minX, y = r.minY, right = r.maxX, bottom = r.maxY
        let w = min(160, r.width), h = min(96, r.height)
        if edges.contains(.left) { x = min(right - w, max(0, x + delta.x)) }
        if edges.contains(.right) { right = min(size.width, max(x + w, right + delta.x)) }
        if edges.contains(.top) { y = min(bottom - h, max(0, y + delta.y)) }
        if edges.contains(.bottom) { bottom = min(size.height, max(y + h, bottom + delta.y)) }
        return fit(CGRect(x: x, y: y, width: right - x, height: bottom - y))
    }
}
