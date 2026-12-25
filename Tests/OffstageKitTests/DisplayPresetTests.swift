import CoreGraphics
import Testing
@testable import OffstageKit

@MainActor
struct DisplayPresetTests {
    private func size(_ width: CGFloat, _ height: CGFloat) -> CGSize { CGSize(width: width, height: height) }

    @Test func picksTheSmallestThatHoldsBothSides() {
        let air = [size(2560, 1440), size(1710, 1107), size(1920, 1080)]
        for (wanted, preset) in [(size(600, 800), size(1710, 1107)), (size(1710, 1107), size(1710, 1107)), (size(1800, 900), size(1920, 1080)),
                                 (size(1800, 1100), size(2560, 1440)), (size(1000, 1440), size(2560, 1440))] {
            #expect(DisplayPreset.holding(wanted, among: air) == preset)
        }
        #expect(DisplayPreset.holding(size(2561, 100), among: air) == nil && DisplayPreset.holding(size(100, 1441), among: air) == nil)
    }
}
