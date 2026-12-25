import Testing
@testable import OffstageKit

struct DisplayRegistryTests {
    @Test func touchesOnlyItsOwnDisplays() {
        for name in ["Offstage", "Offstage 2", "Offstage Agent 11", "Offstage Test", "VDRec", "VDRec 2", "VDRec Test"] { #expect(DisplayRegistry.isOurs(name), "\(name)") }
        for name in ["Mi Monitor", "Color LCD", "Offstage Monitor", "My Offstage", "Offstage 2 Pro", ""] { #expect(!DisplayRegistry.isOurs(name), "\(name)") }
    }

    @Test func readsProfileNames() throws {
        let p = try #require(DisplayRegistry.parse(profile: "Offstage Agent 1-5BCCCD0E-7551-4317-9936-F707282ECA8D.icc"))
        #expect(p.name == "Offstage Agent 1" && p.id == "5BCCCD0E-7551-4317-9936-F707282ECA8D")
        #expect(DisplayRegistry.parse(profile: "Offstage.icc") == nil && DisplayRegistry.parse(profile: "Offstage-5BCCCD0E.icc") == nil)
    }
}
