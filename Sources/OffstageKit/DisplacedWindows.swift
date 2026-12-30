import CoreGraphics
import Foundation

/// 接撤屏之后，哪些窗口要搬回原位。接撤屏之前建好，之后每 0.1 秒喂一次当前位置，连续三次都在原位才算安定。
struct DisplacedWindows {
    /// 从这时起的鼠标拖动才和接撤屏同时发生
    let start = ContinuousClock.now
    /// 正在结束的会话。它借的窗口已经还给用户，拔屏时一样要看着
    let owner: UUID?
    private(set) var original: [Int: Windows.VisibleWindow]
    /// 上次看时不在原位的。还没看过时是全部
    private(set) var away: Set<Int>
    /// 锁屏时记的，应用没有确认过。台前调度侧栏里的窗口，这里可能是缩略图的位置和大小
    var unchecked = false
    private var last: [Int: CGRect]
    private var attempts: [Int: Int] = [:]
    private var calm = 0

    init(_ before: [Int: Windows.VisibleWindow], owner: UUID? = nil) {
        self.owner = owner
        original = before
        away = Set(before.keys)
        last = before.mapValues(\.frame)
    }

    var isEmpty: Bool { original.isEmpty }
    var settled: Bool { isEmpty || calm >= 3 }

    /// 返回不在原位的窗口和它该回的位置。pointer 是接撤屏以来用户动过鼠标键时的指针位置，没动过为 nil。
    mutating func check(_ now: [Int: Windows.VisibleWindow], pointer: CGPoint?) -> [Int: CGRect] {
        // 指针还在上面、位置又变了的窗口是用户自己拖的（拉边框时指针会略微出界），不能搬回去
        if let pointer {
            for (id, window) in now where last[id] != nil && last[id] != window.frame && window.frame.insetBy(dx: -8, dy: -8).contains(pointer) {
                original[id] = nil
            }
        }
        last = now.mapValues(\.frame)
        // 应用不接受原来的位置时，搬三次就算了
        let moved = original.filter { id, old in
            now[id].map { $0.pid == old.pid && $0.frame != old.frame } == true && attempts[id, default: 0] < 3
        }
        away = Set(moved.keys)
        calm = moved.isEmpty ? calm + 1 : 0
        return moved.mapValues(\.frame)
    }

    mutating func attempted(_ id: Int) { attempts[id, default: 0] += 1 }
}
