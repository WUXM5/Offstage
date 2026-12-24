import Foundation
import Testing
@testable import OffstageKit

/// Rules and bookkeeping only. Changing the system list needs the VM suite.
@MainActor
struct FocusGuardTests {
    @Test func heldProcessesIncludeTheirChildrenButNotReusedPIDs() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["20"]
        try child.run()
        defer { child.terminate() }
        let me = try #require(ProcessBirth(getpid())), other = try #require(ProcessBirth(child.processIdentifier))
        var rules = FocusRules()
        #expect(rules.isEmpty && !rules.holds(child.processIdentifier))
        rules.processes[getpid()] = me
        #expect(rules.holds(getpid()) && rules.holds(child.processIdentifier))
        #expect(!rules.holds(getppid()) && !rules.holds(1))
        rules.processes = [getpid(): other]
        #expect(!rules.holds(getpid()) && !rules.holds(child.processIdentifier))
    }

    @Test func aProgramRuleLeavesEarlierInstancesToTheUser() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["20"]
        try child.run()
        defer { child.terminate() }
        let started = try #require(ProcessBirth(child.processIdentifier)).started
        var rules = FocusRules(programs: [.init(path: "/bin/sleep", since: started - 1)])
        #expect(rules.holds(child.processIdentifier) && !rules.holds(getpid()))
        rules.programs = [.init(path: "/bin/sleep", since: started + 1)]
        #expect(!rules.holds(child.processIdentifier))
        rules.programs = [.init(path: "/bin/cat", since: started - 1)]
        #expect(!rules.holds(child.processIdentifier))
        let copy = try JSONDecoder().decode(FocusRules.self, from: JSONEncoder().encode(rules))
        #expect(copy == rules)
    }

    @Test func ledgerKeepsEveryEntryAndIgnoresAPartialLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = FrontLedger(url: url)
        #expect(ledger.entries().isEmpty)
        for n in 1...3 { try ledger.note(ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(n))) }
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data("0".utf8))
        try file.close()
        #expect(ledger.entries().map(\.lowLongOfPSN) == [1, 2, 3])
    }

    @Test func onlyProcessesStartedForATaskAreHeld() throws {
        let service = DesktopService(recorder: Recorder())
        let birth = try #require(ProcessBirth(getpid()))
        func add(_ scope: DesktopSession.Scope) -> DesktopSession {
            let s = DesktopSession(id: UUID(), name: "t", screen: "s1", display: 17, area: .zero, borrowed: false, scope: scope,
                follow: false, title: nil, existing: [], ttl: 90, opened: Date(), now: 0)
            service.sessions[s.id] = s
            return s
        }
        _ = add(.borrow(1, getpid(), birth))
        #expect(service.focusRules.isEmpty)
        // Only while input reaches it.
        service.held[getpid()] = HeldApp(birth: birth, window: 1, until: .infinity)
        #expect(service.focusRules.processes == [getpid(): birth])
        service.held = [:]

        let app = add(.launch(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
        #expect(service.focusRules.isEmpty)
        app.launching = true
        #expect(service.focusRules.programs.map(\.path) == ["/System/Applications/Calculator.app/Contents/MacOS/Calculator"])
        app.pendingPID = getpid()
        app.process = birth
        #expect(service.focusRules.programs.isEmpty && service.focusRules.processes == [getpid(): birth])
        app.gate.interrupt(.attention, reason: "APP_STILL_OPEN")
        #expect(service.focusRules.isEmpty)

        let peer = add(.peer(URL(fileURLWithPath: "/usr/bin/true")))
        #expect(service.focusRules.programs.map(\.path) == ["/usr/bin/true"])
        peer.endedAt = 1
        #expect(service.focusRules.isEmpty)
    }

    @Test func theListIsFilledBeforeADisplayConnectsAndClearedBeforeItLeaves() {
        let service = DesktopService(recorder: Recorder())
        let peer = URL(fileURLWithPath: "/usr/bin/true"), opened = Date()
        service.expected = .init(path: peer.path, since: opened.timeIntervalSince1970)
        let before = service.focusRules
        #expect(!before.isEmpty)
        let s = DesktopSession(id: UUID(), name: "t", screen: "s1", display: 17, area: .zero, borrowed: false, scope: .peer(peer),
            follow: false, title: nil, existing: [], ttl: 90, opened: opened, now: 0)
        service.sessions[s.id] = s
        service.expected = nil
        // No second round of calls once the display is there.
        #expect(service.focusRules == before)
        s.vacated = true
        #expect(service.focusRules.isEmpty && s.endedAt == nil)
    }
}
