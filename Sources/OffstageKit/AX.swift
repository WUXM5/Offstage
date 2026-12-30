import AppKit
import ApplicationServices

/// 辅助功能接口（读、挪、点别的应用的界面）的薄封装。
public enum AX {
    public static func value<T>(_ e: AXUIElement, _ attr: String, as _: T.Type = T.self) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    /// The app did not answer in time. Any other failure is an answer.
    public static func isBusy(_ e: AXUIElement) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v) == .cannotComplete
    }

    public static func role(_ e: AXUIElement) -> String { value(e, kAXRoleAttribute, as: String.self) ?? "" }
    public static func title(_ e: AXUIElement) -> String { value(e, kAXTitleAttribute, as: String.self) ?? "" }
    public static func text(_ e: AXUIElement) -> String { value(e, kAXValueAttribute, as: String.self) ?? "" }
    public static func children(_ e: AXUIElement) -> [AXUIElement] { value(e, kAXChildrenAttribute, as: [AXUIElement].self) ?? [] }

    /// 一次问齐。每问一次都要等应用的主线程有空。没有的项是 nil
    private static func values(_ e: AXUIElement, _ attributes: [String]) -> [CFTypeRef?] {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attributes as CFArray, &out) == .success,
              let list = out as? [CFTypeRef], list.count == attributes.count else { return attributes.map { _ in nil } }
        return list.map { CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetType($0 as! AXValue) == .axError ? nil : $0 }
    }

    public static func frame(_ e: AXUIElement) -> CGRect? { look(e)?.frame }

    static func look(_ window: AXUIElement) -> (frame: CGRect, role: String, minimized: Bool)? {
        let found = values(window, [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXMinimizedAttribute])
        var p = CGPoint.zero, s = CGSize.zero
        guard let position = found[0], let size = found[1], CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return (CGRect(origin: p, size: s), found[2] as? String ?? "", found[3] as? Bool == true)
    }

    /// sizeFirst：先设一次大小。平铺后的大窗直接挪，会被当前屏的底边顶回去。
    public static func setFrame(_ e: AXUIElement, _ r: CGRect, sizeFirst: Bool = false) {
        var p = r.origin, s = r.size
        still(e) {
            if sizeFirst { set(e, kAXSizeAttribute, AXValueCreate(.cgSize, &s)!) }
            set(e, kAXPositionAttribute, AXValueCreate(.cgPoint, &p)!)
            set(e, kAXSizeAttribute, AXValueCreate(.cgSize, &s)!)
        }
    }

    /// 别的辅助功能工具会给应用打开 AXEnhancedUserInterface。开着时窗口的大小和位置用动画改，接连改两项，前一项会丢
    /// （飞书铺满后停在原位，2026-12-24 虚拟机复现）。改的时候先关掉，改完恢复。
    private static func still(_ e: AXUIElement, _ change: () -> Void) {
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        let app = AXUIElementCreateApplication(pid), key = "AXEnhancedUserInterface"
        AXUIElementSetMessagingTimeout(app, 1)
        guard value(app, key, as: Bool.self) == true else { return change() }
        set(app, key, kCFBooleanFalse)
        change()
        set(app, key, kCFBooleanTrue)
    }

    static func move(_ window: AXUIElement, to origin: CGPoint) {
        var origin = origin
        set(window, kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)!)
    }

    /// macOS 会按当前原点限制最大尺寸，也会按当前尺寸限制移动。先缩短越界的边，
    /// 在新旧位置都容得下的尺寸下移动，再扩展到目标尺寸。固定窗口只改位置。
    static func arrange(_ e: AXUIElement, from current: CGRect, to target: CGRect, resizable: Bool) {
        var size = CGSize(width: min(current.width, target.width), height: min(current.height, target.height))
        var origin = target.origin
        still(e) {
            if resizable, size != current.size { set(e, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!) }
            if origin != current.origin { set(e, kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)!) }
            if resizable, size != target.size {
                size = target.size
                set(e, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!)
            }
        }
    }

    public static func settable(_ e: AXUIElement, _ attr: String) -> Bool {
        var ok: DarwinBoolean = false
        AXUIElementIsAttributeSettable(e, attr as CFString, &ok)
        return ok.boolValue
    }

    public static func set(_ e: AXUIElement, _ attr: String, _ v: CFTypeRef) {
        AXUIElementSetAttributeValue(e, attr as CFString, v)
    }

    @discardableResult
    public static func press(_ e: AXUIElement) -> Bool {
        AXUIElementPerformAction(e, kAXPressAction as CFString) == .success
    }

    /// 深度优先找所有满足条件的元素；跳过网页内容（很大，也用不到）。
    public static func all(in root: AXUIElement, maxDepth: Int = 40, where pred: (AXUIElement) -> Bool) -> [AXUIElement] {
        var out: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if pred(e) { out.append(e) }
            guard depth < maxDepth, role(e) != "AXWebArea" else { return }
            for c in children(e) { walk(c, depth + 1) }
        }
        walk(root, 0)
        return out
    }

    public static func first(in root: AXUIElement, where pred: (AXUIElement) -> Bool) -> AXUIElement? {
        all(in: root, where: pred).first
    }
}

/// 每 0.1 秒查一次条件，最多等 seconds 秒。
public func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return cond()
}

public struct OffstageError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
