import AppKit
import OffstagePlacement

extension OffstageWorkspace {
    var desktopValue: DesktopValue {
        let full = bounds.cgRect, visible = workArea.cgRect
        return .object([
            "display": .int(display), "bounds": full.desktopValue, "workArea": visible.desktopValue,
            "area": area.cgRect.desktopValue, "appKitArea": appKitArea.cgRect.desktopValue,
            "usable": usable.desktopValue, "scale": .number(scale),
            "pixelWidth": .int(pixelWidth), "pixelHeight": .int(pixelHeight),
            "insets": .object(["top": .number(visible.minY - full.minY), "left": .number(visible.minX - full.minX),
                               "bottom": .number(full.maxY - visible.maxY), "right": .number(full.maxX - visible.maxX)])
        ])
    }
}

extension DesktopSession {
    var workspace: OffstageWorkspace? { .current(display: display, area: initialArea) }
}
