import Testing
@testable import OffstageKit

struct ProgressTests {
    @Test func onlyExplicitValidCountsAreAccepted() throws {
        let ok = try TaskProgress(["completed":2,"total":5])
        #expect(ok.completed == 2 && ok.total == 5)
        let invalid: [DesktopFields] = [[:],["completed":1],["completed":0,"total":0],
            ["completed":-1,"total":2],["completed":3,"total":2],["completed":.number(1.5),"total":5]]
        for args in invalid {
            #expect(throws: DesktopError.self) { try TaskProgress(args) }
        }
    }
}
