import AppKit
import ScreenCaptureKit

/// 窗口的小图：面板里靠它认窗口。
public enum Snapshot {
    /// 按窗口编号各截一张，宽 width 像素、高按窗口的比例。系统不给截的窗口不在结果里。
    public static func windows(_ ids: [Int], width: Int) async -> [Int: CGImage] {
        guard !ids.isEmpty, !Task.isCancelled,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return [:] }
        let wanted = Set(ids)
        return await withTaskGroup(of: (Int, CGImage?).self) { group in
            // 每次截图都有自己的过滤器和图像缓冲。限制在途请求，取消后不再排整批旧窗口。
            var out: [Int: CGImage] = [:]
            var pending = 0
            for w in content.windows where wanted.contains(Int(w.windowID)) && w.frame.width >= 1 {
                if pending == 4, let (id, image) = await group.next() {
                    if let image { out[id] = image }
                    pending -= 1
                }
                guard !Task.isCancelled else { return [:] }
                let filter = SCContentFilter(desktopIndependentWindow: w)
                let cfg = SCStreamConfiguration()
                cfg.width = width
                cfg.height = max(1, Int(CGFloat(width) * w.frame.height / w.frame.width))
                cfg.showsCursor = false
                cfg.ignoreShadowsSingleWindow = true
                let id = Int(w.windowID)
                pending += 1
                group.addTask {
                    (id, try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg))
                }
            }
            for await (id, image) in group {
                if let image { out[id] = image }
            }
            return out
        }
    }
}
