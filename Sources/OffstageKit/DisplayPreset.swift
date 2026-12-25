import CoreGraphics

/// 虚拟屏只有几档大小。macOS 记着见过的每一块屏，记得越多接屏越慢；屏的大小一变，用过的身份就可能不能再用（见 DisplayMemory），
/// 又要多记一块。按 5000 次接屏模拟，大小随意时会记到 47–162 块，固定几档时停在 16–23 块（2026-12-26）。
@MainActor
public enum DisplayPreset {
    private static let fixed = [CGSize(width: 1920, height: 1080), CGSize(width: 2560, height: 1440)]
    /// 不写大小时用的：和笔记本屏一样大。没有内建屏的 Mac 是 1920 × 1080
    public static var usual: CGSize { VirtualScreen.laptopSize() ?? fixed[0] }
    /// 从小到大
    public static var all: [CGSize] { sorted(fixed + (fixed.contains(usual) ? [] : [usual])) }

    /// 放得下的最小一档。都放不下时为 nil，这时才按要的大小接
    static func holding(_ size: CGSize, among presets: [CGSize]? = nil) -> CGSize? {
        sorted(presets ?? all).first { $0.width >= size.width && $0.height >= size.height }
    }
    private static func sorted(_ sizes: [CGSize]) -> [CGSize] { sizes.sorted { $0.width * $0.height < $1.width * $1.height } }

    /// agent 自己写的大小：现成的放得下就不接，告诉它用哪一档
    package static func check(_ size: CGSize) throws {
        guard let preset = holding(size), preset != size else { return }
        func text(_ s: CGSize) -> String { "\(Int(s.width)) × \(Int(s.height))" }
        throw DesktopError("USE_PRESET", preset == usual
            ? L("没有接屏。默认的 \(text(preset)) 放得下 \(text(size))，去掉尺寸参数再试。窗口在屏上可以是任意大小。",
                "No display was connected. The default \(text(preset)) holds \(text(size)), so leave the size out and try again. The window can have any size on it.")
            : L("没有接屏。现成的 \(text(preset)) 放得下 \(text(size))，把尺寸改成它再试。窗口在屏上可以是任意大小。",
                "No display was connected. The preset \(text(preset)) holds \(text(size)), so ask for that size and try again. The window can have any size on it."))
    }
}
