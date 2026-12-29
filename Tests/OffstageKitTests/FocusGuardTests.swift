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

    /// Two commands use the same app. The one that names it with `--app` must not take the other's, and would quit it at its end.
    @Test func anAppBelongsToTheRunThatStartedIt() throws {
        // A copy of its own, because macOS hides the environment of its own programs.
        let id = UUID().uuidString, file = FileManager.default.temporaryDirectory.appendingPathComponent(id), app = Process()
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: file.path)
        try Self.sign(file)
        (app.executableURL, app.arguments, app.environment) = (file, ["20"], [RunMark.variable: id])
        try app.run()
        defer { app.terminate() }
        let path = file.resolvingSymlinksInPath().path
        func holds(namedBy run: String?, runs: Set<String>) -> Bool {
            FocusRules(programs: [.init(path: path, since: 0, run: run)], runs: runs).holds(app.processIdentifier)
        }
        #expect(!holds(namedBy: "another", runs: ["another"]))
        #expect(holds(namedBy: id, runs: [id]) && holds(namedBy: "another", runs: ["another", id]))
        // The app hides its environment, and only its parent says whose it is.
        let shell = Process(), output = Pipe()
        (shell.executableURL, shell.arguments) = (file.deletingLastPathComponent().appendingPathComponent(id + ".pl"), ["-e", "$| = 1; my $p = fork(); exec('/bin/sleep', '20') unless $p; print \"$p\\n\"; sleep 20"])
        defer { try? FileManager.default.removeItem(at: shell.executableURL!) }
        try FileManager.default.copyItem(atPath: "/usr/bin/perl", toPath: shell.executableURL!.path)
        try Self.sign(shell.executableURL!)
        (shell.environment, shell.standardOutput) = ([RunMark.variable: id], output)
        try shell.run()
        let child = try #require(pid_t(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { shell.terminate(); Darwin.kill(child, SIGKILL) }
        usleep(200_000)
        let sleep = FocusRules.Program(path: "/bin/sleep", since: 0, run: "another")
        #expect(!FocusRules(programs: [sleep], runs: ["another"]).holds(child, alone: true))
        #expect(FocusRules(programs: [sleep], runs: ["another", id]).holds(child))
        // One command runs inside the other. Each has its own, and the guard holds both.
        let outer = FocusRules(processes: [getpid(): try #require(ProcessBirth(getpid()))], runs: ["another"])
        #expect(outer.holds(app.processIdentifier) && !outer.holds(app.processIdentifier, alone: true))
        // An app that an agent started for a session, whatever its environment says.
        #expect(holds(namedBy: nil, runs: []) && holds(namedBy: nil, runs: ["another"]))
    }

    /// macOS hides the environment of an app that is signed this way, and `open` makes it a child of launchd. Chrome signs the apps
    /// it makes for websites like that. This one has no window.
    @Test func aRunIncludesAnAppThatHidesItsEnvironment() throws {
        func run(_ tool: String, _ arguments: [String], _ environment: [String: String]? = nil) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            if let environment { process.environment = environment }
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        let id = UUID().uuidString, name = "Hidden" + id.prefix(8), files = FileManager.default
        let app = files.temporaryDirectory.appendingPathComponent(name + ".app"), program = app.appendingPathComponent("Contents/MacOS/" + name)
        defer { try? files.removeItem(at: app) }
        try files.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/bin/sleep", toPath: program.path)
        let info: [String: Any] = ["CFBundleExecutable": name, "CFBundleIdentifier": "test." + name, "CFBundlePackageType": "APPL", "LSBackgroundOnly": true]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", ["-f", "-s", "-", "-o", "runtime,restrict", app.path])
        let since = Date().timeIntervalSince1970
        try run("/usr/bin/open", ["-g", "-n", app.path, "--args", "20"], [RunMark.variable: id])
        func find() -> pid_t? { RunMark.processes(FocusRules(programs: [.init(path: program.resolvingSymlinksInPath().path, since: since - 1)])).first }
        for _ in 0..<40 where find() == nil { usleep(50_000) }
        let pid = try #require(find())
        defer { Darwin.kill(pid, SIGKILL) }
        #expect(RunMark.ofOpened(pid, try #require(ProcessBirth(pid))) == (try #require(Self.hides(pid)) ? id : nil))
        #expect(FocusRules(runs: [id], since: since).holds(pid))
        #expect(!FocusRules(runs: ["another"], since: since).holds(pid))
    }
    /// So that it is no program of Apple's any more.
    private static func sign(_ file: URL) throws {
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", file.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
    }
    /// Without System Integrity Protection, as in a VM for tests, macOS shows it.
    private static func hides(_ pid: pid_t) -> Bool? { ProcessBirth(pid).map { RunMark.of(pid, $0) == nil } }

    @Test func whatLaunchdSaysIsRead() {
        let list = "PID\tStatus\tLabel\n-\t0\tcom.example.idle\n71\t0\tapplication.com.example.app.1.2\n712\t0\tcom.example.other\n"
        #expect(Launchd.label(71, in: list) == "application.com.example.app.1.2")
        #expect(Launchd.label(7, in: list) == nil)
        let job = "gui/501/application.com.example.app.1.2 = {\n\tpid = 71\n\tenvironment = {\n\t\tOFFSTAGE_RUNS => no\n\t\tOFFSTAGE_RUN => 1 => 2\n\t}\n}\n"
        #expect(Launchd.variable("OFFSTAGE_RUN", in: job) == "1 => 2")
        #expect(Launchd.variable("OFFSTAGE", in: job) == nil)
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
        service.expected.programs = [.init(path: peer.path, since: opened.timeIntervalSince1970)]
        let before = service.focusRules
        #expect(!before.isEmpty)
        let s = DesktopSession(id: UUID(), name: "t", screen: "s1", display: 17, area: .zero, borrowed: false, scope: .peer(peer),
            follow: false, title: nil, existing: [], ttl: 90, opened: opened, now: 0)
        service.sessions[s.id] = s
        service.expected = FocusRules()
        // No second round of calls once the display is there.
        #expect(service.focusRules == before)
        s.vacated = true
        #expect(service.focusRules.isEmpty && s.endedAt == nil)
    }
}
