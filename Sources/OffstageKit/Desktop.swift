import AppKit

/// 屏幕原点是画面（不含系统菜单栏）的左上角。以下窗口矩形、指针、落点一律用点。
public struct DesktopWindow: Identifiable, Equatable {
    public let id: Int
    public let pid: pid_t
    public let title: String
    public internal(set) var frame: CGRect
    public let resizable: Bool
    public mutating func move(to frame: CGRect) { self.frame = frame }
}

public struct DesktopLayout: Equatable {
    public let area: CGRect
    /// 从前往后。重叠处只有最前方的窗口可以接收输入。
    public let windows: [DesktopWindow]
    public let temporary: Bool
    public let arrangement: DesktopArrangement?
}

/// 落点一律按移入顺序，和点击命中时用的前后顺序分开。
public struct DesktopArrangement: Equatable {
    public enum Action { case fill, split, tile, restore }
    public let action: Action
    public let targets: [DesktopWindow]
    public var enabled: Bool { action != .fill || targets[0].resizable }
    public var showsPreview: Bool { enabled && (action == .fill || action == .split) }
}

/// 每块屏独立保存。记录的是屏内坐标，与送回本机时使用的原始位置无关。
struct DesktopArranger {
    private struct Change {
        let before: CGRect
        let after: CGRect
    }
    private var zoom: [Int: Change] = [:]
    private var group: [Int: Change] = [:]

    /// 整组还原后仍能双击还原之前放大的单窗。若改动了组合布局则两层一起作废。
    mutating func reconcile(_ windows: [DesktopWindow]) {
        if !group.isEmpty {
            if group.count == windows.count && windows.allSatisfy({ group[$0.id]?.after == $0.frame }) { return }
            group.removeAll()
            zoom.removeAll()
        }
        zoom = zoom.filter { id, change in windows.contains { $0.id == id && $0.frame == change.after && $0.resizable } }
    }

    func plan(_ windows: [DesktopWindow], in size: CGSize) -> DesktopArrangement? {
        guard var first = windows.first else { return nil }
        if windows.count == 1 {
            let previous = group.isEmpty ? zoom[first.id]?.before : nil
            if first.resizable { first.frame = previous ?? CGRect(origin: .zero, size: size) }
            return DesktopArrangement(action: previous == nil ? .fill : .restore, targets: [first])
        }
        let split = windows.count == 2 && windows.allSatisfy(\.resizable)
        let cells = Self.cells(windows.count, in: size)
        let targets = zip(windows, cells).map { w, cell in
            var target = w
            let frame = group[w.id]?.before ?? cell
            target.frame = w.resizable ? frame : DesktopGeometry(size).fit(CGRect(origin: frame.origin, size: w.frame.size), fixed: true)
            return target
        }
        return DesktopArrangement(action: group.isEmpty ? (split ? .split : .tile) : .restore, targets: targets)
    }

    /// 用应用实际接受的尺寸校验布局。终端等窗口会把请求的尺寸对齐到字符网格。
    mutating func record(_ action: DesktopArrangement.Action, before: [DesktopWindow], after: [DesktopWindow]) {
        if action == .restore {
            if before.count == 1 { zoom[before[0].id] = nil }
            else { group.removeAll() }
            return
        }
        if !group.isEmpty { group.removeAll(); zoom.removeAll() }
        for (w, result) in zip(before, after) {
            let change = Change(before: w.frame, after: result.frame)
            if action == .fill { zoom[w.id] = change }
            else { group[w.id] = change }
        }
    }

    /// 两边都能等分时不用再写窗口。若一侧比半屏宽，尝试让另一侧贴着它。
    static func fitSplit(left: CGRect, right: CGRect, in size: CGSize) -> [CGRect]? {
        let half = floor(size.width / 2)
        let x: CGFloat
        if left.width > half { x = left.width }
        else if right.width > size.width - half { x = size.width - right.width }
        else { return nil }
        guard x > 0, x < size.width else { return nil }
        return [CGRect(x: 0, y: 0, width: x, height: size.height),
                CGRect(x: x, y: 0, width: size.width - x, height: size.height)]
    }

    static func cells(_ n: Int, in size: CGSize) -> [CGRect] {
        guard n > 0 else { return [] }
        let cols = n <= 3 ? n : Int(Double(n).squareRoot().rounded(.up))
        let rows = (n + cols - 1) / cols
        let w = size.width / CGFloat(cols), h = size.height / CGFloat(rows)
        return (0..<n).map { i in
            let x = CGFloat(i % cols), y = CGFloat(i / cols)
            // 取整边界而非等分后的宽度，奇数点的最后一列也能贴边。
            return CGRect(x: floor(x * w), y: floor(y * h),
                          width: floor((x + 1) * w) - floor(x * w), height: floor((y + 1) * h) - floor(y * h))
        }
    }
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
