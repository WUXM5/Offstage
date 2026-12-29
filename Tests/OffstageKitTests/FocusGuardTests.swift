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

    @Test func aRunIncludesWhateverItsCommandStarts() throws {
        // macOS hides the environment of both programs, so only the command itself can tell.
        let id = UUID().uuidString, command = Process(), output = Pipe()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        command.arguments = ["-e", "$| = 1; my $p = fork(); exec('/bin/sleep', '20') unless $p; print \"$p\\n\"; sleep 20"]
        command.environment = [RunMark.variable: id]
        command.standardOutput = output
        try command.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let child = try #require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { command.terminate(); Darwin.kill(child, SIGKILL) }
        let root = command.processIdentifier
        let rules = FocusRules(processes: [root: try #require(ProcessBirth(root))], runs: [id])
        #expect(!rules.isEmpty && rules.holds(child) && !rules.holds(getpid()))
        #expect(!FocusRules(runs: ["another"]).holds(child))
        #expect(Set(RunMark.processes(id, command: root)) == [root, child])
        #expect(try JSONDecoder().decode(FocusRules.self, from: JSONEncoder().encode(rules)) == rules)
    }

    /// A number that macOS gives to another process is read again, and so is a process that just started.
    @Test func theMarkOfAProcessIsReadOnce() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["20"]
        try child.run()
        defer { child.terminate() }
        let pid = child.processIdentifier, birth = try #require(ProcessBirth(pid)), other = try #require(ProcessBirth(getpid()))
        var reads = 0
        func mark(_ birth: ProcessBirth, _ value: String??) -> String? { RunMark.of(pid, birth) { _ in reads += 1; return value } }
        #expect(mark(birth, "parent's") == "parent's")
        #expect(mark(birth, "own") == "own" && reads == 2)
        Thread.sleep(forTimeInterval: 1.1)
        // macOS did not say.
        #expect(mark(birth, nil) == nil && reads == 3)
        #expect(mark(birth, .some(nil)) == nil && reads == 4)
        #expect(mark(birth, "late") == nil && reads == 4)
        #expect(mark(other, "another") == "another" && reads == 5)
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
        // From `bind` until the task pauses or ends.
        service.held[getpid()] = HeldApp(birth: birth, window: 1, task: nil)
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
