import AppKit
import Darwin
import OSLog

private let focusLog = Logger(subsystem: "Offstage", category: "FocusGuard")

/// Processes a task started, or is about to start. They keep running but
/// cannot come to the front or receive the keyboard.
struct FocusRules: Codable, Equatable {
    /// A cooperating launcher starts its peer before Offstage learns the pid.
    /// Older instances of the same program belong to the user.
    struct Program: Codable, Hashable {
        let path: String
        let since: TimeInterval
        /// The `offstage run` that named it. What another one starts belongs to that one.
        var run: String?
    }
    var processes: [pid_t: ProcessBirth] = [:]
    var programs = Set<Program>()
    /// Session ids of `offstage run`.
    var runs = Set<String>()
    /// When the first of them began. What launchd started earlier is not asked about.
    var since: TimeInterval?
    var isEmpty: Bool { processes.isEmpty && programs.isEmpty && runs.isEmpty }

    /// Helpers inherit the restriction from the process that spawned them.
    /// Alone: only what belongs to these runs, and nothing that carries the mark of another one, even if it was started from here.
    func holds(_ candidate: pid_t, alone: Bool = false) -> Bool {
        var pid = candidate, named = false
        var seen = Set<pid_t>()
        while pid > 1, seen.insert(pid).inserted {
            guard let birth = ProcessBirth(pid) else { return named }
            if processes[pid] == birth { return true }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  let parent = pid_t(exactly: info.pbi_ppid) else { return named }
            let matches = programs.filter { birth.started >= $0.since && $0.path == Self.path(pid) }
            // Of a session. Whatever its environment says, the agent has just started it.
            if matches.contains(where: { $0.run == nil }) { return true }
            if !matches.isEmpty { named = true }
            if !runs.isEmpty {
                let asks = parent == 1 && since.map { birth.started >= $0 } == true
                if let mark = RunMark.of(pid, birth) ?? (asks ? RunMark.ofOpened(pid, birth) : nil) {
                    if runs.contains(mark) { return true }
                    if alone { return false }
                    named = false
                }
            }
            pid = parent
        }
        // Nothing it came from says more than its path does.
        return named
    }

    private static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
    }
}

/// WindowServer keeps one list of processes that may take the front or the
/// keyboard. An empty list allows everyone. The list belongs to the whole
/// login session and outlives whoever wrote it.
enum FrontProcess {
    private typealias Call = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> Int32
    private static let permit = symbol("SLPSAddToPermittedFrontPSNList", as: Call.self)
    private static let forbid = symbol("SLPSRemoveFromPermittedFrontPSNList", as: Call.self)
    private static let front = symbol("_SLPSGetFrontProcess", as: Call.self)
    private static let keyFocus = symbol("SLPSGetKeyFocusProcess",
        as: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<Int32>) -> Int32).self)
    private static let forPID = symbol("GetProcessForPID",
        as: (@convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> Int32).self)
    private static let pidOf = symbol("GetProcessPID",
        as: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> Int32).self)

    private static let raise = symbol("_SLPSSetFrontProcessWithOptions",
        as: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32).self)
    private static let reference = symbol("_LSASNCreateWithPid",
        as: (@convention(c) (CFAllocator?, pid_t) -> Unmanaged<CFTypeRef>?).self)
    private static let launchItem = symbol("_LSCopyApplicationInformationItem",
        as: (@convention(c) (Int32, CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?).self)

    static var available: Bool {
        permit != nil && forbid != nil && front != nil && forPID != nil && pidOf != nil
            && raise != nil && reference != nil && launchItem != nil
    }

    static func serial(_ pid: pid_t) -> ProcessSerialNumber? {
        var psn = ProcessSerialNumber()
        return forPID?(pid, &psn) == 0 ? psn : nil
    }
    static func pid(_ serial: ProcessSerialNumber) -> pid_t? {
        var psn = serial, pid: pid_t = 0
        return pidOf?(&psn, &pid) == 0 && pid > 0 ? pid : nil
    }
    static var current: pid_t? { mac.front }
    static var reported: pid_t? {
        var psn = ProcessSerialNumber()
        return front?(&psn) == 0 ? pid(psn) : nil
    }
    /// WindowServer decides. `NSRunningApplication.isActive` turns true for a moment when an app
    /// only asks for the front, even while WindowServer refuses it (reproduced 2026-12-24).
    static func holdsFront(_ pid: pid_t) -> Bool {
        current.map { $0 == pid } ?? (mac.app(pid)?.isActive == true)
    }
    private static let record = symbol("SLPSPostEventRecordTo",
        as: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32).self)

    /// Tell one app that it is active and this window is key, or that it is not. Nobody else hears
    /// it, so the user keeps the front, the keyboard and the menu bar.
    static func tell(_ pid: pid_t, active: Bool, window: Int) -> Bool {
        guard let record, var psn = serial(pid) else { return false }
        func send(_ kind: UInt8, _ fill: (inout [UInt8]) -> Void) {
            var bytes = [UInt8](repeating: 0, count: 0xf8)
            bytes[0x04] = 0xf8
            bytes[0x08] = kind
            withUnsafeBytes(of: UInt32(window)) { bytes.replaceSubrange(0x3c..<0x40, with: $0) }
            fill(&bytes)
            _ = record(&psn, &bytes)
        }
        send(0x0d) { $0[0x8a] = active ? 1 : 2 }
        guard active else { return true }
        // A press and release far outside the window. The app takes the window as key and gives the press to no view.
        // The place has to be a real number: apps that watch every press calculate with it, and Chromium quits over NaN.
        for kind: UInt8 in [1, 2] {
            send(kind) { bytes in
                bytes[0x3a] = 0x10
                for at in [0x20, 0x28] {
                    withUnsafeBytes(of: Double(-30_000)) { bytes.replaceSubrange(at..<at + 8, with: $0) }
                }
            }
        }
        return true
    }
    /// Finish a click of the user's that was refused while the app was held.
    static func bring(_ pid: pid_t, window: Int) {
        guard var psn = serial(pid) else { return }
        _ = raise?(&psn, UInt32(window), 0x200)
        // Until the app hears it again, macOS takes the virtual screen for the active one and leaves this window gray.
        _ = tell(pid, active: true, window: window)
    }
    /// A menu or a nonactivating panel can take the keyboard while the
    /// frontmost application stays the same.
    static var keyboard: pid_t? { mac.keyboard }
    static var reportedKeyboard: pid_t? {
        var psn = ProcessSerialNumber(), flag: Int32 = 0
        return keyFocus?(&psn, &flag) == 0 ? pid(psn) : nil
    }

    /// An app asks for the front about 3 ms after it registers, often before
    /// it can be added to the list, and WindowServer turns it down. Repeat the
    /// request for an app the user opened. A background launch has no such mark.
    fileprivate static func finishLaunch(_ pid: pid_t) {
        guard current != pid, var psn = serial(pid), let app = reference?(nil, pid)?.takeRetainedValue(),
              launchItem?(-2, app, "LSWantsToComeForwardAtRegistrationTimeKey" as CFString)?.takeRetainedValue() as? Bool == true
        else { return }
        _ = raise?(&psn, 0, 0x200)
    }

    /// While the screen is locked, loginwindow keeps itself on the list as
    /// the only entry, so that nothing behind the lock screen can receive the
    /// password. That entry belongs to the system.
    static var lockScreen: pid_t? {
        guard (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow").first?.processIdentifier
    }

    fileprivate static func allow(_ serial: ProcessSerialNumber) -> Bool {
        var psn = serial
        return permit?(&psn) == 0
    }
    fileprivate static func remove(_ serial: ProcessSerialNumber) {
        var psn = serial
        _ = forbid?(&psn)
    }
}

/// Every entry is written down before it is added. A process that exits in
/// between would otherwise stay on the list, and a list with no live process
/// on it stops the keyboard for the whole session.
struct FrontLedger {
    let url: URL
    static var standard: FrontLedger {
        FrontLedger(url: DesktopStore.support.deletingLastPathComponent().appendingPathComponent("focus-guard"))
    }

    func note(_ psn: ProcessSerialNumber) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data("\(psn.highLongOfPSN) \(psn.lowLongOfPSN)\n".utf8))
    }

    func entries() -> [ProcessSerialNumber] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ").compactMap { UInt32($0) }
            return parts.count == 2 ? ProcessSerialNumber(highLongOfPSN: parts[0], lowLongOfPSN: parts[1]) : nil
        }
    }

    /// The frontmost process leaves last. WindowServer deposes a frontmost
    /// process as soon as it is missing from a list that still has entries.
    func clear() {
        let front = FrontProcess.current
        let lockScreen = FrontProcess.lockScreen
        let all = entries().filter { lockScreen == nil || FrontProcess.pid($0) != lockScreen }
        for psn in all where FrontProcess.pid(psn) != front { FrontProcess.remove(psn) }
        for psn in all where FrontProcess.pid(psn) == front { FrontProcess.remove(psn) }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Runs in its own process, the bundled command line tool. A busy or crashed
/// app must not decide whether a password prompt can receive the keyboard.
@MainActor
package final class FocusWarden: NSObject {
    private var rules = FocusRules()
    private var admitted = Set<pid_t>()
    private var observation: NSKeyValueObservation?
    private var sources: [any DispatchSourceProtocol] = []
    private var buffer = Data()
    private let ledger = FrontLedger.standard

    package static func run() -> Never {
        let parent = getppid()
        guard FrontProcess.available, parent > 1 else { exit(3) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let warden = FocusWarden()
        warden.start(parent: parent)
        withExtendedLifetime(warden) { app.run() }
        exit(0)
    }

    private func start(parent: pid_t) {
        ledger.clear() // left by a crash of both processes
        let exitSource = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
        exitSource.setEventHandler { MainActor.assumeIsolated { self.finish() } }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { MainActor.assumeIsolated { self.finish() } }
        let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        input.setEventHandler { MainActor.assumeIsolated { self.read() } }
        sources = [exitSource, term, input]
        sources.forEach { $0.activate() }
        if getppid() != parent { finish() }
        // Password and permission prompts are background applications. They
        // appear here and never post a launch notification.
        observation = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            MainActor.assumeIsolated { self.reconcile() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification,
            object: nil, queue: nil) { note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated {
                guard self.enforcing, !self.rules.holds(pid) else { return }
                self.admit(pid)
                FrontProcess.finishLaunch(pid)
            }
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(lockChanged), name: .init(name),
                object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    /// Entries added here would let background apps past the lock screen.
    /// Its own entry already holds every task, so step aside until it is gone.
    private var enforcing: Bool { !rules.isEmpty && FrontProcess.lockScreen == nil }
    @objc private func lockChanged() {
        ledger.clear()
        admitted.removeAll()
        reconcile()
    }

    private func finish() -> Never {
        ledger.clear()
        exit(0)
    }

    private func read() {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
        guard count > 0 else { finish() }
        buffer.append(contentsOf: chunk.prefix(count))
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]
            buffer = Data(buffer[buffer.index(after: end)...])
            guard let next = try? JSONDecoder().decode(FocusRules.self, from: line) else { finish() }
            rules = next
            if rules.isEmpty {
                ledger.clear()
                admitted.removeAll()
            } else { reconcile() }
            // The caller starts the app only after this line.
            FileHandle.standardOutput.write(Data([10]))
        }
    }

    private func reconcile() {
        guard enforcing else { return }
        let running = NSWorkspace.shared.runningApplications.map(\.processIdentifier).filter { $0 > 0 }
        admitted.formIntersection(running)
        let front = FrontProcess.current
        for pid in running.filter({ $0 == front }) + running.filter({ $0 != front }) {
            if rules.holds(pid) {
                if admitted.remove(pid) != nil, let psn = FrontProcess.serial(pid) { FrontProcess.remove(psn) }
            } else { admit(pid) }
        }
    }

    private func admit(_ pid: pid_t) {
        guard !admitted.contains(pid), let psn = FrontProcess.serial(pid) else { return }
        do { try ledger.note(psn) } catch { finish() }
        guard FrontProcess.allow(psn) else { return }
        // It may have exited before it was added.
        if FrontProcess.pid(psn) == pid { admitted.insert(pid) } else { FrontProcess.remove(psn) }
    }
}

/// The app's side. Losing the warden never blocks a task. Detection still
/// pauses it, as it did before the guard existed.
@MainActor
package final class FocusGuard {
    private(set) var rules = FocusRules()
    private(set) var failed = false
    /// Why it is unavailable, and when to try again. One slow answer must not leave every later task without it.
    private(set) var reason: String?
    private var retry: (count: Int, at: TimeInterval) = (0, 0)
    private var warden: Process?
    private var input: FileHandle?
    private var replies: [CheckedContinuation<Bool, Never>] = []
    private var answered = false
    private var resting: Task<Void, Never>?
    var state: String { failed ? "unavailable" : rules.isEmpty ? "off" : "active" }

    static var tool: URL? {
        let bundle = Bundle.main.bundleURL
        let url = bundle.pathExtension == "app" ? bundle.appendingPathComponent("Contents/Helpers/offstage")
            : Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("offstage")
        return url.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    /// Returns once WindowServer enforces the new rules.
    func apply(_ next: FocusRules) async {
        if !next.isEmpty { resting?.cancel(); resting = nil }
        guard next != rules || !replies.isEmpty || failed else { return }
        rules = next
        if failed {
            guard !next.isEmpty, retry.count < 3, mac.uptime >= retry.at else { return }
            failed = false
        }
        if warden == nil {
            if next.isEmpty { return }
            guard launch() else { return fail("could not start") }
        }
        guard let input, var line = try? JSONEncoder().encode(next) else { return fail("encoding") }
        line.append(10)
        do { try input.write(contentsOf: line) } catch { return fail("closed") }
        let current = warden
        // The whole Mac can stand still for seconds while displays connect. A warden that has
        // not answered yet holds nobody back, so give it longer.
        let limit: Duration = .seconds(answered ? 5 : 10)
        let timer = Task { @MainActor in
            try await Task.sleep(for: limit)
            if self.warden === current { self.fail("timed out") }
        }
        let ready = await withCheckedContinuation { replies.append($0) }
        timer.cancel()
        if ready { reason = nil } else { focusLog.error("Focus guard did not confirm the rules") }
    }

    /// Called when no task is left. The warden has cleared the list by then, and holds nobody. It stays for the next task, because it is
    /// a graphical program itself: each start costs WindowServer a port on macOS 27, and every `offstage run` would start it.
    func rest() {
        guard warden != nil else { return stop() }
        guard resting == nil else { return }
        resting = Task {
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { stop() }
        }
    }

    /// The warden clears the list on its way out.
    func stop() {
        resting?.cancel()
        resting = nil
        rules = FocusRules()
        failed = false
        reason = nil
        retry = (0, 0)
        try? input?.close()
        input = nil
        warden?.terminationHandler = nil
        warden = nil
        answer(false)
    }

    private func launch() -> Bool {
        guard FrontProcess.available, let tool = mac.focusTool else { return false }
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = tool
        process.arguments = ["focus-guard"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { ended in
            Task { @MainActor in if self.warden === ended { self.rules.isEmpty ? self.stop() : self.fail("exited") } }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            Task { @MainActor in
                for _ in data where self.warden === process && !self.replies.isEmpty {
                    self.answered = true
                    self.replies.removeFirst().resume(returning: true)
                }
            }
        }
        guard (try? process.run()) != nil else { return false }
        // Writing to a dead warden must return an error, not end the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        warden = process
        answered = false
        input = stdin.fileHandleForWriting
        return true
    }

    private func answer(_ ready: Bool) {
        let waiting = replies
        replies.removeAll()
        waiting.forEach { $0.resume(returning: ready) }
    }

    /// The list outlives the warden. Clear it here before anything else.
    private func fail(_ reason: String) {
        focusLog.error("Focus guard unavailable: \(reason, privacy: .public)")
        failed = true
        self.reason = reason
        retry = (retry.count + 1, mac.uptime + 10)
        try? input?.close()
        input = nil
        if let warden {
            warden.terminationHandler = nil
            if warden.isRunning { kill(warden.processIdentifier, SIGKILL); warden.waitUntilExit() }
            FrontLedger.standard.clear()
        }
        warden = nil
        answer(false)
    }

    /// Both processes can be killed together. Run once, before any task starts.
    package static func recover() { FrontLedger.standard.clear() }
}

extension DesktopService {
    /// A borrowed window belongs to an app the user is running, so its other
    /// windows must keep working. It is in `held`, which lets go when the user turns to it. A task that needs attention
    /// is waiting for a person to act in the app itself.
    var focusRules: FocusRules {
        var rules = expected
        for (pid, item) in held { rules.processes[pid] = item.birth }
        for s in sessions.values where s.endedAt == nil && !s.vacated && s.gate.phase != .attention {
            guard s.owned else { continue }
            if case .run = s.scope {
                rules.runs.formUnion(s.rules.runs)
                rules.since = [rules.since, s.rules.since].compactMap(\.self).min()
                rules.programs.formUnion(s.rules.programs)
                for (pid, birth) in s.rules.processes {
                    if ProcessBirth(pid) == birth { rules.processes[pid] = birth } else { s.rules.processes[pid] = nil }
                }
                continue
            }
            if let pid = s.scopePID ?? s.pendingPID, let birth = s.process { rules.processes[pid] = birth }
            else if let program = s.program { rules.programs.insert(.init(path: program.path, since: s.opened.timeIntervalSince1970)) }
        }
        return rules
    }

    func syncFocus() async {
        await focus.apply(focusRules)
        if expected.isEmpty && held.isEmpty && reservations.isEmpty && !sessions.values.contains(where: { $0.endedAt == nil }) { focus.rest() }
    }
}
