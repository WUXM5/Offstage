import AppKit
import Carbon.HIToolbox
import OffstageKit

/// 在画面里用输入法打字。应用不在前台时系统不给它组字，拼音会直接打成字母（2026-12-24 虚拟机实测），
/// 所以在这边组好，再把文字发过去。
@MainActor
final class Composer: NSObject, @preconcurrency NSTextInputClient {
    private unowned let view: NSView
    /// 正在组的字显示在哪（画面里的位置）
    private let caret: () -> NSRect
    private let send: (String) -> Void
    private let label = NSTextField(labelWithString: "")
    private var marked = "" { didSet { show() } }
    private var typing = false
    private var inserted: String?
    private(set) lazy var context = NSTextInputContext(client: self)
    var active: Bool { !marked.isEmpty }

    init(_ view: NSView, caret: @escaping () -> NSRect, send: @escaping (String) -> Void) {
        self.view = view
        self.caret = caret
        self.send = send
        super.init()
        label.drawsBackground = true
        label.backgroundColor = .textBackgroundColor
        label.isHidden = true
        view.addSubview(label)
    }

    /// 这个键归输入法时返回 true。普通键盘布局不经过这里，按键照原样发给应用
    func take(_ e: NSEvent) -> Bool {
        guard active || Self.usesInputMethod else { return false }
        let composing = active
        inserted = nil
        typing = true
        let handled = context.handleEvent(e)
        typing = false
        if let inserted, composing || inserted != e.characters { send(inserted); return true }
        return handled && (composing || active)
    }

    func cancel() {
        guard active else { return }
        context.discardMarkedText()
        marked = ""
    }

    private static var usesInputMethod: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let kind = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return Unmanaged<CFString>.fromOpaque(kind).takeUnretainedValue() != kTISTypeKeyboardLayout
    }

    private func show() {
        label.isHidden = marked.isEmpty
        guard !marked.isEmpty else { return }
        let at = caret()
        label.attributedStringValue = NSAttributedString(string: marked, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.textColor, .underlineStyle: NSUnderlineStyle.single.rawValue])
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: min(at.minX, max(0, view.bounds.maxX - label.frame.width)), y: at.minY))
    }

    private static func plain(_ string: Any) -> String { (string as? NSAttributedString)?.string ?? string as? String ?? "" }

    func insertText(_ string: Any, replacementRange: NSRange) {
        marked = ""
        if typing { inserted = (inserted ?? "") + Self.plain(string) } else { send(Self.plain(string)) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) { marked = Self.plain(string) }
    func unmarkText() { marked = "" }
    func hasMarkedText() -> Bool { active }
    func markedRange() -> NSRange { active ? NSRange(location: 0, length: marked.utf16.count) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { NSRange(location: marked.utf16.count, length: 0) }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func doCommand(by selector: Selector) {}
    /// 候选窗贴着这里弹出
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let at = active ? label.frame : caret()
        return view.window.map { $0.convertToScreen(view.convert(at, to: nil)) } ?? .zero
    }
}

extension String {
    /// 一次按键最多带 20 个 UTF-16 单元的文字
    var keystrokes: [String] {
        var out = [""]
        for character in self {
            if out[out.count - 1].utf16.count + String(character).utf16.count > 20 { out.append("") }
            out[out.count - 1].append(character)
        }
        return out.filter { !$0.isEmpty }
    }
}
