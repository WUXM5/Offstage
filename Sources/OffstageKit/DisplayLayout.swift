import CoreGraphics
import Foundation

/// 每块虚拟屏用哪个身份。
/// 系统按「有哪几块屏」记摆法，再凑成同一组时把每块屏都挪回上次的位置，正在用的也不例外（2026-12-23 虚拟机实测）。
/// 系统还记着见过的每一块屏，记得越多，给每块屏配颜色越慢：11 块屏一轮，记着 76 块时 62 毫秒，16 块时 31 毫秒。超过 50 毫秒
/// 窗口服务就每 5 秒重试一次，越积越多，能拖垮整个桌面（2026-12-25 虚拟机实测）。所以身份能重用就重用，只避开会挪回别处的。
struct DisplayMemory: Codable, Equatable {
    /// 出现过的每一组屏，和它最后的摆法
    private var sets: [String: String] = [:]

    private static func hash(_ parts: [String]) -> String {
        String(parts.sorted().joined(separator: "|").utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }, radix: 36)
    }
    private static func entry(_ online: [String: CGRect]) -> (set: String, arrangement: String) {
        (hash(Array(online.keys)), hash(online.map { "\($0.key) \(Int($0.value.minX)) \(Int($0.value.minY)) \(Int($0.value.width)) \(Int($0.value.height))" }))
    }

    /// online 里不含新屏。name 是一个序列号在 online 里的叫法。known：只要系统已经记着、摆法也对的，没有时是 nil。
    func serial(from base: UInt32, online: [String: CGRect], frame: CGRect, name: (UInt32) -> String, known: Bool = false) -> UInt32? {
        (base..<base + 0x1000).first { serial in
            guard online[name(serial)] == nil else { return false }
            let next = Self.entry(online.merging([name(serial): frame]) { _, new in new })
            return sets[next.set].map { $0 == next.arrangement } ?? !known
        }
    }

    mutating func note(_ online: [String: CGRect]) {
        let now = Self.entry(online)
        sets[now.set] = now.arrangement
    }
}

/// 一组显示器怎么摆。只算坐标，不碰系统。
struct DisplayLayout {
    var physical: [CGRect]
    var virtual: [CGDirectDisplayID: CGRect]
    private var all: [CGRect] { physical + virtual.values }

    enum Corner: String, CaseIterable {
        case bottomRight = "br", bottomLeft = "bl", topRight = "tr", topLeft = "tl"
        var right: Bool { self == .bottomRight || self == .topRight }
        var bottom: Bool { self == .bottomRight || self == .bottomLeft }
    }

    /// 用户在「触发角」里设了动作的角
    static var hotCorners: Set<Corner> {
        let dock = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(dock)
        return Set(Corner.allCases.filter {
            (CFPreferencesCopyAppValue("wvous-\($0.rawValue)-corner" as CFString, dock) as? Int ?? 0) > 1
        })
    }

    /// 新屏放在哪：某个方向上最靠外那块屏的角外面，只碰这一个角，不共用边。
    /// 旁边挨着别的屏的角，触发角不响应（2026-12-23 虚拟机实测），所以先挑用户没设触发角的；四个都设了还用右下角。
    /// 最靠外的已经是虚拟屏时接在它后面，不再多占实体屏的角。
    func spot(for size: CGSize, hot: Set<Corner>) -> CGPoint? {
        func outermost(_ corner: Corner) -> CGRect? {
            func reach(_ r: CGRect) -> CGFloat { (corner.right ? r.maxX : -r.minX) + (corner.bottom ? r.maxY : -r.minY) }
            return all.max { reach($0) < reach($1) }
        }
        let corner = Corner.allCases.first { !hot.contains($0) || outermost($0).map(virtual.values.contains) == true } ?? .bottomRight
        return outermost(corner).map {
            CGPoint(x: corner.right ? $0.maxX : $0.minX - size.width, y: corner.bottom ? $0.maxY : $0.minY - size.height)
        }
    }

    /// 新屏先用多大上线，nil 是直接用最终大小。
    /// 系统把比主屏宽的新屏接在主屏右边，不比主屏宽的接在左边，原来在那儿的屏被推开，等我们摆好才回去
    /// （2026-12-23 虚拟机实测）。会挤到别的屏时，先挑一个挤不到谁的大小上线。这样多一轮屏幕变动，不必要时不用。
    func arrival(for size: CGSize, main: CGRect) -> CGSize? {
        func clear(_ s: CGSize) -> Bool {
            let r = CGRect(origin: CGPoint(x: s.width > main.width ? main.maxX : main.minX - s.width, y: main.minY), size: s)
            return !all.contains { $0.intersects(r) }
        }
        if clear(size) { return nil }
        return [CGSize(width: 800, height: 600), CGSize(width: main.width + 2, height: 600)].first(where: clear)
    }
}
