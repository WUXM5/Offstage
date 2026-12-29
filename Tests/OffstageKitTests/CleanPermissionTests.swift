import Foundation
import Testing
@testable import OffstageKit

@Suite struct CleanPermissionTests {
    /// sudo reads the rule, and it covers this one command.
    @Test func theRuleIsValid() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try CleanPermission.text(501).write(to: file, atomically: true, encoding: .utf8)
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/sbin/visudo")
        check.arguments = ["-cqf", file.path]
        try check.run()
        check.waitUntilExit()
        #expect(check.terminationStatus == 0)
        #expect(CleanPermission.text(501) == "#501 ALL=(root) NOPASSWD: /Library/PrivilegedHelperTools/io.github.wuxm5.vdrec.clean screen clean\n")
        // sudo skips a file with a dot in its name.
        #expect(!(CleanPermission.rule(501) as NSString).lastPathComponent.contains("."))
    }

    @Test(arguments: [
        // Up to 50 ms, only what ColorSync does now counts.
        (2, 0.015, 0.0, true), (2, 0.015, 0.39, true), (2, 0.015, 0.41, false),
        // 100 records and four displays, as in a report: 87 ms.
        (4, 0.087, 0.0, true), (4, 0.087, 0.2, true), (4, 0.087, 0.3, false),
        (16, 0.09, 0.3, true), (16, 0.09, 0.36, false), (8, 0.6, 0.0, false),
    ]) func anotherDisplayFits(displays: Int, seconds: Double, share: Double, fits: Bool) {
        #expect(DisplayLoad.Round(displays: displays, seconds: seconds).fits(share) == fits)
    }
}
