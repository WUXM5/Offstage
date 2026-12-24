import Testing
@testable import OffstageApp

struct ComposerTests {
    @Test func textIsSplitWithoutBreakingCharacters() {
        #expect("".keystrokes.isEmpty)
        #expect("你好".keystrokes == ["你好"])
        let long = String(repeating: "字", count: 19) + "👨‍👩‍👧‍👦" + "尾"
        #expect(long.keystrokes == [String(repeating: "字", count: 19), "👨‍👩‍👧‍👦尾"])
        #expect(long.keystrokes.allSatisfy { $0.utf16.count <= 20 })
    }
}
