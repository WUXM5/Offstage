import AppKit
import CVirtualDisplay
import OSLog

private let holderLog = Logger(subsystem: "Offstage", category: "DisplayHolder")

/// macOS removes a virtual display together with the process that made it, and moves its windows to the user's screen. So a small
/// process of its own has the displays: `offstage hold-displays`. When Offstage crashed, or restarts for an update, the next run
/// takes them over with everything on them.
package enum DisplayHolder {
    static let version = 1
    /// Nil in 0.10.6, which opens Offstage again only after the first crash, and only once. 2 in 0.10.7, which gives up at a second
    /// crash within a minute.
    static let revision = 3

    struct Size: Codable, Equatable { let width: Int, height: Int }
    struct Spec: Codable, Equatable { let name: String, serial: UInt32, pixels: Size, millimeters: CGSize }
    enum Ask: Codable, Equatable {
        case hello
        case make(Spec)
        case apply(UInt32, [Size], retina: Bool)
        case release(UInt32)
        /// What the next run needs to know about the displays. It stays in memory.
        case note(Data)
        /// Offstage quits now and is back within this many seconds.
        case wait(Double)
    }
    struct Answer: Codable, Equatable {
        var ok = true
        var version: Int?
        var revision: Int?
        var display: UInt32?
        var displays: [UInt32]?
        var note: Data?
    }

    /// The socket for the next run. It is there from the moment one run ended until the next has everything.
    static var socketPath: String {
        URL(fileURLWithPath: Control.socketPath).deletingLastPathComponent().appendingPathComponent("displays.sock").path
    }

    /// Offstage is not running, but comes back in a moment. True once it answers again. Between the two runs there can be an instant
    /// in which neither side can be seen, `grace` seconds at most.
    package static func waitForReturn(grace: Double = 0) -> Bool {
        let end = Date() + 150
        var seen = Date()
        while Date() < end {
            // One that was left behind, for example by a restart of the Mac, is older than any wait.
            let made = (try? FileManager.default.attributesOfItem(atPath: socketPath))?[.modificationDate] as? Date
            if let made, made + 150 > Date() { seen = Date() }
            else if (try? ControlClient.send(ControlRequest(cmd: "status"), timeout: 5)) != nil { return true }
            else if Date().timeIntervalSince(seen) >= grace { return false }
            usleep(250_000)
        }
        return false
    }

    // MARK: The process

    /// How to make a display. Tests have their own.
    struct Maker {
        let make: (Spec) -> (UInt32, AnyObject)?
        let apply: (AnyObject, [Size], Bool) -> Bool

        static let system = Maker { spec in
            // WindowServer waits for an answer from the process of a display. The main thread has nothing else to do.
            DispatchQueue.main.sync {
                let d = CGVirtualDisplayDescriptor()
                d.setDispatchQueue(.main)
                d.name = spec.name
                d.maxPixelsWide = UInt32(spec.pixels.width)
                d.maxPixelsHigh = UInt32(spec.pixels.height)
                d.sizeInMillimeters = spec.millimeters
                d.vendorID = 0x7664
                d.productID = 0x7265
                d.serialNum = spec.serial
                return CGVirtualDisplay(descriptor: d).map { ($0.displayID, $0) }
            }
        } apply: { display, sizes, retina in
            let s = CGVirtualDisplaySettings()
            s.hiDPI = retina ? 1 : 0
            s.modes = sizes.map { CGVirtualDisplayMode(width: UInt($0.width), height: UInt($0.height), refreshRate: 60) }
            return (display as! CGVirtualDisplay).apply(s)
        }
    }

    /// Runs until Offstage is gone for good. The displays go with this process.
    @MainActor package static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        // A process it starts inherits standard input. Without this it would be whatever got that number after the first crash, a kqueue
        // for example, and then nothing starts.
        let connection = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3), null = Darwin.open("/dev/null", O_RDWR)
        dup2(null, STDIN_FILENO)
        close(null)
        let owner = getppid(), app = Bundle.main.executableURL!.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        Thread.detachNewThread {
            serve(connection, owner: owner, path: socketPath, maker: .system) { crashed in
                // While macOS still counts the crashed one as running, it opens nothing.
                let end = Date() + 2
                while Launchd.label(crashed) != nil, Date() < end { usleep(50_000) }
                guard !isRunning(app.appendingPathComponent("Contents/MacOS/Offstage").path) else { return }
                holderLog.error("Offstage crashed. Opening it again")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-g", app.path, "--args", "--offstage-background"]
                do { try process.run() } catch { holderLog.error("open: \(error.localizedDescription, privacy: .public)") }
            }
            exit(0)
        }
        RunLoop.main.add(Port(), forMode: .default)
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    private static func isRunning(_ program: String) -> Bool {
        var pids = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64), path = [CChar](repeating: 0, count: 4096)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(max(0, Int(count))).contains { proc_pidpath($0, &path, UInt32(path.count)) > 0 && String(cString: path) == program }
    }

    /// Serves one run of Offstage after the other. After a crash it is opened again, and once more after each of the waits (in seconds,
    /// 30 with the time the crashed one takes to go) in which it did not come: macOS can fail to open an app that crashed a moment ago (26.7.1, 3 of 5 crashes).
    /// One that crashes again within a minute is opened after the next of the pauses. After the last of them it stays closed.
    static func serve(_ first: Int32, owner: pid_t, path: String, maker: Maker, crashWaits: [Double] = [3, 3, 6, 10],
                      pauses: [Double] = [0, 2, 5, 10, 20], reopen: (pid_t) -> Void) {
        var connection = first, owner = owner, displays: [UInt32: AnyObject] = [:], note: Data?, listening = false
        // Crashes in a row, each within a minute after it was opened again
        var crashes = 0, opened: ContinuousClock.Instant?
        defer { if listening { unlink(path) } }
        while true {
            let ending = ExitWatch(owner)
            var wait: Double?
            while let ask = try? JSONDecoder().decode(Ask.self, from: readLine(connection, limit: 1 << 26)) {
                var answer = Answer()
                switch ask {
                case .hello: (answer.version, answer.revision, answer.displays, answer.note) = (version, revision, displays.keys.sorted(), note)
                case .make(let spec):
                    if let (id, display) = maker.make(spec) { (displays[id], answer.display) = (display, id) } else { answer.ok = false }
                case .apply(let id, let sizes, let retina): answer.ok = displays[id].map { maker.apply($0, sizes, retina) } ?? false
                case .release(let id): displays[id] = nil
                case .note(let data):
                    note = data
                    if listening { unlink(path); listening = false }
                case .wait(let seconds): wait = seconds
                }
                writeAll(connection, try! JSONEncoder().encode(answer) + [0x0A])
            }
            close(connection)
            guard !displays.isEmpty else { return }
            // At once, so that clients of Offstage see that it comes back.
            let server = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(server) }
            listening = listen(server, at: path)
            guard listening else { return }
            var next: (Int32, pid_t)?
            if wait == nil {
                // After a normal end, or when the user forced it to quit, the windows go back to the user's screen.
                guard ending.crashed else { return }
                crashes = opened.map { .now - $0 < .seconds(60) } == true ? crashes + 1 : 1
                guard crashes <= pauses.count else { return }
                // The user can open it in the meantime.
                next = accept(server, within: pauses[crashes - 1])
            }
            for seconds in wait.map({ [$0] }) ?? crashWaits where next == nil {
                if wait == nil { reopen(owner) }
                next = accept(server, within: seconds)
            }
            guard let next else { return }
            (connection, owner) = next
            if wait == nil { opened = .now }
        }
    }

    private static func listen(_ server: Int32, at path: String) -> Bool {
        unlink(path)
        var address = makeAddress(path)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, size) } }) == 0
            && chmod(path, 0o600) == 0 && Darwin.listen(server, 1) == 0
    }

    private static func accept(_ server: Int32, within seconds: Double) -> (Int32, pid_t)? {
        var ready = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, Int32(seconds * 1000)) == 1 else { return nil }
        let connection = Darwin.accept(server, nil, nil)
        var peer: pid_t = 0, length = socklen_t(MemoryLayout<pid_t>.size)
        guard connection >= 0, getsockopt(connection, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 else { return nil }
        return (connection, peer)
    }
}

/// Tells how another process ended. It need not be a child.
final class ExitWatch {
    private let queue = kqueue()

    init(_ pid: pid_t) {
        var event = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                           fflags: UInt32(NOTE_EXIT) | UInt32(bitPattern: Int32(NOTE_EXITSTATUS)), data: 0, udata: nil)
        kevent(queue, &event, 1, nil, 0, nil)
    }
    deinit { close(queue) }

    /// Its connection closes a moment before the process is gone.
    var crashed: Bool {
        var event = kevent(), limit = timespec(tv_sec: 3, tv_nsec: 0)
        guard kevent(queue, nil, 0, &event, 1, &limit) == 1 else { return false }
        return [SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS].contains(Int32(truncatingIfNeeded: event.data) & 0x7f)
    }
}

/// Offstage's end of the connection. One request at a time, never on the main thread: WindowServer waits for Offstage while displays change.
final class DisplayLink: @unchecked Sendable {
    @MainActor private(set) static var current: DisplayLink?
    /// The holder ended, and all displays with it.
    @MainActor static var onLoss: (() -> Void)?

    private let connection: Int32
    private let queue = DispatchQueue(label: "Offstage displays", qos: .userInitiated)
    @MainActor private var watch: DispatchSourceProcess?
    @MainActor private var outdated = false

    @MainActor private init(_ connection: Int32, holder: pid_t) {
        self.connection = connection
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        // No limit. An answer that comes late would be taken for the answer to the next request.
        setTimeout(connection, 0)
        let watch = DispatchSource.makeProcessSource(identifier: holder, eventMask: .exit, queue: .main)
        watch.setEventHandler { [weak self] in
            waitpid(holder, nil, WNOHANG)
            MainActor.assumeIsolated {
                guard let self, Self.current === self else { return }
                holderLog.error("The process with the displays ended")
                Self.current = nil
                Self.onLoss?()
            }
        }
        watch.activate()
        self.watch = watch
        Self.current = self
    }
    deinit { close(connection) }

    @MainActor static func open() async throws -> DisplayLink {
        if let link = current {
            // One from before an update stays for the displays it has. The next display after those gets a new one.
            guard link.outdated, await link.ask(.hello)?.displays == [], current === link else { return link }
            current = nil
        }
        let failed = OffstageError(L("建虚拟显示器失败", "Could not create the virtual display"))
        var pair: [Int32] = [-1, -1], actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?, pid: pid_t = 0
        guard let tool = mac.focusTool, socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw failed }
        defer { close(pair[1]) }
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        // In a session of its own. What ends the processes of the app must not end this one.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_SETSID))
        posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO)
        for fd in [STDOUT_FILENO, STDERR_FILENO] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_WRONLY, 0) }
        let arguments = [strdup(tool.path), strdup("hold-displays"), nil]
        defer { arguments.forEach { free($0) } }
        guard posix_spawn(&pid, tool.path, &actions, &attributes, arguments, environ) == 0 else { close(pair[0]); throw failed }
        return DisplayLink(pair[0], holder: pid)
    }

    /// Connects to the holder of the run before this one, if it waits.
    @MainActor static func takeOver(at path: String = DisplayHolder.socketPath) async -> (link: DisplayLink, displays: Set<UInt32>, note: Data?)? {
        let connection = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = makeAddress(path), peer: pid_t = 0, length = socklen_t(MemoryLayout<pid_t>.size)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(connection, $0, size) } }) == 0,
              getsockopt(connection, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 else {
            close(connection)
            unlink(path)
            return nil
        }
        let link = DisplayLink(connection, holder: peer)
        // Without this connection a holder of another version ends, and its displays with it.
        guard let answer = await link.ask(.hello), answer.version == DisplayHolder.version else {
            current = nil
            return nil
        }
        link.outdated = (answer.revision ?? 0) < DisplayHolder.revision
        return (link, Set(answer.displays ?? []), answer.note)
    }

    private func exchange(_ ask: DisplayHolder.Ask) -> DisplayHolder.Answer? {
        guard let line = try? JSONEncoder().encode(ask) else { return nil }
        writeAll(connection, line + [0x0A])
        return try? JSONDecoder().decode(DisplayHolder.Answer.self, from: readLine(connection, limit: 1 << 26))
    }

    /// nil when the holder is gone.
    func ask(_ ask: DisplayHolder.Ask) async -> DisplayHolder.Answer? {
        await withCheckedContinuation { done in queue.async { done.resume(returning: self.exchange(ask)) } }
    }
    func tell(_ ask: DisplayHolder.Ask) { queue.async { _ = self.exchange(ask) } }
    /// Until the holder has everything it was told.
    func settle() async { await withCheckedContinuation { done in queue.async { done.resume() } } }
}
