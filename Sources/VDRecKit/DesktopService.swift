import AppKit
import ApplicationServices

/// Owns the controller credentials. No input route is available without a
/// scoped grant. A local operator can always interrupt a pending action.
@MainActor
package final class DesktopService {
    package typealias Approval = @MainActor (_ task: String, _ scope: String) async -> Bool
    let recorder: Recorder
    let store: DesktopStore
    let approve: Approval
    var sessions: [UUID: DesktopSession] = [:]
    var reservations: [UUID: DesktopReservation] = [:]
    var budget: DesktopBudget { recorder.desktopBudget }
    private var opening = false
    private(set) var allocating = false
    private var stopping = false
    private var maintenance: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private var openIDs = Set<String>()
    package var onChange: (() -> Void)?
    var now: Double { ProcessInfo.processInfo.systemUptime }
    package var busy: Bool { opening || !budget.reservations.isEmpty }

    package init(recorder: Recorder, folder: URL? = nil, approve: @escaping Approval) {
        self.recorder = recorder
        self.approve = approve
        store = DesktopStore(folder: folder ?? DesktopStore.support)
    }

    private func watch() {
        guard maintenance == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
            guard let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                for s in self.sessions.values where s.scopePID == pid && s.gate.phase == .running {
                    self.interrupt(s, reason: "ISOLATION_BREACH")
                }
            }
        }
        maintenance = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(175))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    func interrupt(_ s: DesktopSession, reason: String, human: Bool = false, manual: Bool = false) {
        s.pause(reason, human: human, manual: manual)
        s.journal.reason = reason
        do { try store.save(s.journal) }
        catch { s.gate.interrupt(.attention, reason: "RECOVERY_WRITE_FAILED") }
        onChange?()
    }

    private func tick() {
        for item in reservations.values where item.expired(now) && !item.closing {
            Task { @MainActor in
                if item.expired(self.now) && !self.allocating && !self.opening {
                    _ = try? await self.closeReservation(item)
                }
            }
        }
        for s in Array(sessions.values) {
            if let end = s.endedAt {
                if now - end > 300 { sessions.removeValue(forKey: s.id) }
                continue
            }
            guard s.gate.phase != .closing && s.gate.phase != .attention else { continue }
            if s.stream != nil && s.stream?.movie == nil && now - s.streamLastRead > 12 {
                s.stream?.stop()
                s.stream = nil
                s.streamTarget = nil
            }
            if let token = s.gate.external, let pid = s.scopePID, ProcessBirth(pid) != s.process {
                s.gate.endExternal(token, failed: true)
                interrupt(s, reason: "EXTERNAL_EXITED")
            }
            if now > s.deadline && !s.gate.human && !allocating {
                if s.gate.phase == .running { interrupt(s, reason: "HEARTBEAT_EXPIRED") }
                if now - s.deadline > 30 && s.gate.external == nil && s.gate.pending == nil {
                    Task { @MainActor in _ = try? await self.close(s) }
                } else if now - s.deadline > 30 && s.gate.external != nil {
                    interrupt(s, reason: "EXTERNAL_UNKNOWN", human: true)
                }
                continue
            }
            if allocating { continue }
            if s.gate.phase != .running, let target = s.streamTarget {
                do {
                    try s.displayCheck(recorder)
                    try s.target(target).check(s.initialArea)
                } catch {
                    interrupt(s, reason: Self.failure(error).code, human: s.gate.human)
                }
            }
            guard s.gate.phase == .running else { continue }
            do {
                try s.displayCheck(recorder)
                if s.app != nil && (!AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()) {
                    throw DesktopError("PERMISSION_REQUIRED")
                }
                if let p = CGEvent(source: nil)?.location, CGDisplayBounds(s.display).contains(p) {
                    throw DesktopError("ISOLATION_BREACH")
                }
                if s.app?.isActive == true { throw DesktopError("ISOLATION_BREACH") }
                if s.app != nil && !s.scanning && s.gate.pending == nil && (s.dirty || now - s.lastScan > 0.65) {
                    Task { @MainActor in
                        do { try await self.scan(s) }
                        catch { if s.gate.phase == .running { self.interrupt(s, reason: Self.failure(error).code) } }
                    }
                }
            } catch { interrupt(s, reason: Self.failure(error).code) }
        }
    }

    static func failure(_ error: Error) -> DesktopError {
        if let d = error as? DesktopError { return d }
        if let e = error as? VirtualInput.Refusal {
            switch e {
            case .staleTarget: return DesktopError("STALE_TARGET")
            case .noPosition: return DesktopError("NOT_POSITIONED")
            case .focusMismatch: return DesktopError("FOCUS_MISMATCH")
            case .occluded: return DesktopError("OCCLUDED")
            case .interrupted: return DesktopError("ISOLATION_BREACH")
            case .outsideWindow: return DesktopError("OUTSIDE_WINDOW")
            case .invalidSequence: return DesktopError("INVALID_SEQUENCE")
            case .staleLease: return DesktopError("CONTROL_REVOKED")
            case .unsupported: return DesktopError("UNSUPPORTED_BACKGROUND")
            }
        }
        return DesktopError("OPERATION_FAILED")
    }

    package func handle(_ command: DesktopRequest) async -> ControlResponse {
        var response = ControlResponse(ok: true)
        do {
            try command.validate(now: Date().timeIntervalSince1970)
            guard !stopping else { throw DesktopError("SHUTTING_DOWN") }
            switch command.op {
            case "open", "reserve":
                let s = try await open(command)
                response.desktop = reservations[s.id]?.summary(now: now, privateDetails: true) ?? s.summary(privateDetails: true)
                response.credential = s.owner
            case "list":
                response.desktop = ["sessions": .array(sessions.values.filter { $0.endedAt == nil }.map { .object($0.summary(privateDetails: false)) }),
                                    "maxSessions": .int(DesktopBudget.slots), "maxPixels": .int(DesktopBudget.maximumPixels),
                                    "parked": .array(recorder.parkedDisplays.map(DesktopValue.string)),
                                    "reservations": .array(reservations.values.map { .object($0.summary(now: now, privateDetails: false)) }),
                                    "pixels": .int(budget.reservations.values.reduce(0, +))]
            case "recovery":
                response.desktop = ["pending": .array(try store.load().filter { sessions[$0.session] == nil }.map {
                    .object(["session": .string($0.session.uuidString), "windows": .int($0.windows.count),
                             "unconfirmedRelease": .bool($0.pendingRelease), "hasRecording": .bool($0.recording != nil)])
                })]
            case "recover":
                response.desktop = try await recover(command)
            default:
                guard let id = command.session.flatMap(UUID.init(uuidString:)) else { throw DesktopError("NOT_AUTHORIZED") }
                if let item = reservations[id] {
                    try item.authorize(command)
                    switch command.op {
                    case "status": response.desktop = item.summary(now: now, privateDetails: true)
                    case "acquire":
                        guard !opening else { throw DesktopError("OCCUPIED") }
                        guard !openIDs.contains(command.request) else { throw DesktopError("ALREADY_OPENED") }
                        let child = try acquire(command, from: item)
                        openIDs.insert(command.request)
                        response.credential = child.owner
                        response.desktop = child.summary(privateDetails: true)
                    case "close": response.desktop = try await closeReservation(item)
                    default: throw DesktopError("INVALID_SCOPE")
                    }
                    break
                }
                guard let s = sessions[id], command.credential == s.owner, command.op != "acquire" else {
                    throw DesktopError("NOT_AUTHORIZED")
                }
                do {
                    let data = try await dispatch(command, session: s)
                    response.desktop = s.summary(privateDetails: true).merging(data) { _, b in b }
                } catch {
                    response.desktop = s.summary(privateDetails: true)
                    throw error
                }
            }
        } catch {
            let failure = Self.failure(error)
            response.ok = false
            response.code = failure.code
            response.error = failure.localizedDescription
        }
        response.desktop?["request"] = .string(command.request)
        return response
    }

    private func open(_ cmd: DesktopRequest) async throws -> DesktopSession {
        guard !opening else { throw DesktopError("OCCUPIED") }
        guard !openIDs.contains(cmd.request) else { throw DesktopError("ALREADY_OPENED") }
        let args = cmd.args, id = UUID()
        let name = try cmd.taskName()
        guard ["window", "app", "executable"].filter({ args[$0] != nil }).count == 1 else { throw DesktopError("INVALID_SCOPE") }
        let scope: DesktopSession.Scope
        let label: String
        if args["window"] != nil {
            let number = try args.int("window", 1...Int(UInt32.max))
            guard let w = try? Windows.find(WindowQuery(id: number)), let birth = ProcessBirth(Windows.pid(of: w)) else { throw DesktopError("STALE_TARGET") }
            let pid = Windows.pid(of: w)
            scope = .borrow(number, pid, birth)
            label = "\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "") · #\(number) · \(AX.title(w).prefix(80))"
        } else {
            let isPeer = args["executable"] != nil
            let path = try args.string(isPeer ? "executable" : "app", limit: 4096)
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard path.hasPrefix("/"), isPeer ? FileManager.default.isExecutableFile(atPath: url.path) :
                (url.pathExtension == "app" && Bundle(url: url)?.executableURL != nil) else { throw DesktopError("INVALID_SCOPE") }
            scope = isPeer ? .peer(url) : .launch(url)
            label = url.path
        }
        let follow = try args.flag("follow")
        if follow { guard case .launch = scope else { throw DesktopError("INVALID_SCOPE") } }
        if args["title"] != nil {
            guard case .launch = scope else { throw DesktopError("INVALID_SCOPE") }
            _ = try args.string("title", limit: 120)
        }
        if try args.flag("strict") {
            guard case .peer = scope, args["screen"] == nil else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
        }
        let loan = try args["screen"] == nil ? nil : args.string("screen")
        let size = VirtualScreen.laptopSize() ?? CGSize(width: 1920, height: 1080)
        var width = args["width"] == nil ? Int(size.width) : try args.int("width", 320...4096)
        var height = args["height"] == nil ? Int(size.height) : try args.int("height", 240...2560)
        if let loan {
            guard let available = recorder.screens.first(where: { $0.id == loan }), available.recording == nil,
                  let existing = recorder.desktopSize(loan), args["width"] == nil && args["height"] == nil
            else { throw DesktopError("OCCUPIED") }
            width = Int(existing.width)
            height = Int(existing.height)
        }
        let ttl = args["ttl"] == nil ? 90 : try args.int("ttl", 10...3600)
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw DesktopError("PERMISSION_REQUIRED") }
        try recorder.checkCapacity(id,loan:loan,width:width,height:height)
        opening = true
        defer { opening = false }
        let peer: DesktopPeerIdentity?
        let coverage: String
        if cmd.op == "reserve" {
            guard case let .peer(url) = scope else { throw DesktopError("INVALID_SCOPE") }
            peer = try DesktopPeerIdentity(url)
            coverage = L("常驻测试屏，仅允许上述程序逐次启动新实例。空闲 \(ttl) 秒后释放。",
                         "Reusable test display for successive new instances of this executable. Released after \(ttl) idle seconds.")
        } else {
            peer = nil
            coverage = follow ? L("跟随后续标准窗口", "Follow new standard windows") : L("单个窗口", "Single window")
        }
        let source = loan ?? "\(width) × \(height)"
        guard await approve(name, "\(label)\n\(source) · \(coverage)") else { throw DesktopError("NOT_AUTHORIZED") }
        try cmd.validate(now: Date().timeIntervalSince1970)
        guard !stopping else { throw DesktopError("SHUTTING_DOWN") }
        let existing = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let opened = Date()
        // Display creation is a topology transaction. macOS briefly moves
        // existing displays before the requested configuration takes effect.
        let active = sessions.values.filter { $0.endedAt == nil }
        guard !active.contains(where: { $0.gate.external != nil || $0.gate.pending != nil || $0.scanning ||
            $0.device?.pressed == true || ($0.device?.keysHeld ?? 0) > 0 || $0.gate.phase == .closing })
        else { throw DesktopError("OCCUPIED") }
        allocating = true
        defer { allocating = false }
        let screen = try await recorder.reserveDesktop(id, loan: loan, width: width, height: height)
        do {
            for task in active where task.gate.phase == .running {
                do {
                    try task.displayCheck(recorder)
                    for target in task.targets.values { try target.check(task.initialArea) }
                } catch {
                    interrupt(task,reason:Self.failure(error).code)
                    throw error
                }
            }
            let (display, area) = try recorder.managedDisplay(screen)
            let s = DesktopSession(id: id, name: name, screen: screen, display: display, area: area, borrowed: loan != nil,
                scope: scope, follow: follow, title: args["title"]?.text, existing: existing, ttl: Double(ttl), opened: opened, now: now)
            try s.displayCheck(recorder)
            guard !stopping, !Windows.visibleWindows().values.contains(where: { $0.frame.intersects(area) }) else {
                throw DesktopError("OCCUPIED")
            }
            try cmd.validate(now: Date().timeIntervalSince1970)
            if let peer {
                let item = DesktopReservation(base: s, peer: peer)
                try item.checkPeer(label)
                reservations[id] = item
            } else {
                sessions[id] = s
            }
            openIDs.insert(cmd.request)
            watch()
            onChange?()
            return s
        } catch {
            try await recorder.returnDesktop(screen, owner: id, borrowed: loan != nil)
            throw error
        }
    }

    func dispatch(_ cmd: DesktopRequest, session s: DesktopSession) async throws -> DesktopFields {
        let args = cmd.args
        switch cmd.op {
        case "status": return [:]
        case "position":
            try s.gate.check(cmd.generation)
            return [:]
        case "heartbeat":
            try s.gate.check(cmd.generation)
            guard now < s.deadline else { throw DesktopError("CONTROL_REVOKED") }
            s.deadline = now + s.ttl
            return [:]
        case "action":
            guard let item = s.gate.receipt(try args.string("id")) else { throw DesktopError("UNKNOWN_ACTION") }
            return ["receipt": .object(item)]
        case "close":
            guard cmd.generation == s.gate.generation, s.gate.phase != .manual else { throw DesktopError("CONTROL_REVOKED") }
            return try await close(s)
        case "pause":
            try s.gate.check(cmd.generation)
            interrupt(s, reason: "PAUSED")
            return [:]
        case "take-over", "give-back":
            guard cmd.generation == s.gate.generation, ![.closed,.closing,.attention].contains(s.gate.phase) else { throw DesktopError("CONTROL_REVOKED") }
            guard await approve(s.task, cmd.op == "take-over" ? L("暂停自动输入并接管", "Pause automation and take over") :
                             L("交还自动控制权", "Return control to the agent")) else { throw DesktopError("NOT_AUTHORIZED") }
            try cmd.validate(now: Date().timeIntervalSince1970)
            guard cmd.generation == s.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
            if cmd.op == "take-over" { try takeOver(s) }
            else { try resume(s, human: true) }
            return [:]
        case "resume":
            guard cmd.generation == s.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
            try resume(s, human: false)
            return [:]
        case "end-action":
            let token = try args.string("id")
            guard s.gate.external == token else { throw DesktopError("CONTROL_REVOKED") }
            let failed = try args.flag("failed")
            s.gate.endExternal(token, failed: failed)
            if failed { interrupt(s, reason: "EXTERNAL_UNKNOWN", human: true) }
            else if s.gate.phase == .running, let ref = s.gate.receipt(token)?["target"]?.text,
                    let target = try? s.target(ref), AX.frame(target.element) != target.frame {
                do { try await scan(s) }
                catch { interrupt(s, reason: Self.failure(error).code); throw error }
            }
            onChange?()
            return [:]
        default: break
        }
        try s.gate.check(cmd.generation)
        guard !allocating else { throw DesktopError("OCCUPIED") }
        guard now < s.deadline else { throw DesktopError("CONTROL_REVOKED") }
        try s.displayCheck(recorder)
        s.deadline = now + s.ttl
        switch cmd.op {
        case "windows":
            if !s.scanning && s.gate.pending == nil { try await scan(s) }
            return [:]
        case "capture", "frame", "controls", "capabilities":
            return try await observe(cmd, s)
        case "verify":
            return try verify(cmd, s)
        default: break
        }
        if s.scanning { throw DesktopError("OCCUPIED") }
        if let old = try s.gate.begin(cmd) {
            if let code = old["error"]?.text { throw DesktopError(code) }
            return ["receipt": .object(old), "replayed": true]
        }
        var sent = false
        let started = now, interruptions = s.interruptions
        func receipt(_ delivery: String, _ effect: String, _ code: String? = nil) -> DesktopFields {
            var fields: DesktopFields = ["id": .string(cmd.request), "operation": .string(cmd.op),
                "delivery": .string(delivery), "effect": .string(effect), "interference": .string(s.interruptions > interruptions && s.gate.reason == "ISOLATION_BREACH" ? "observed" : "unknown"),
                "elapsedMs": .int(Int((now - started) * 1000)), "generation": .int(cmd.generation ?? -1)]
            if let target = args["target"]?.text { fields["target"] = .string(target) }
            if let code { fields["error"] = .string(code) }
            return fields
        }
        do {
            var extra: DesktopFields = [:]
            switch cmd.op {
            case "bind", "launch", "attach": try await connect(cmd, s)
            case "detach": try detach(s)
            case "prepare-exit":
                // The cooperating launcher withdraws its final input lease
                // before the peer removes its AX tree during normal shutdown.
                guard case .peer = s.scope, let pid = s.scopePID, s.process == ProcessBirth(pid),
                      s.app?.isActive == false, !s.targets.isEmpty else { throw DesktopError("STALE_TARGET") }
                s.gate.interrupt(.retiring,reason:"PEER_EXIT")
                s.watch = nil
                s.changeLayout()
                s.targets.removeAll()
                try store.save(s.journal)
                guard !s.journal.pendingRelease else { throw DesktopError("RELEASE_UNKNOWN") }
            case "subscribe", "record", "unsubscribe", "stop-recording": extra = try await media(cmd, s)
            case "begin-action":
                guard case .peer = s.scope else { throw DesktopError("INVALID_SCOPE") }
                let target = try s.target(args.string("target"))
                try target.check(s.initialArea)
                s.gate.external = cmd.request
            case "move", "relative", "down", "up", "click", "drag", "scroll", "key", "key-down", "key-up", "text", "press", "set-value":
                try await input(cmd, s, sent: &sent)
            default: throw DesktopError("INVALID_OPERATION")
            }
            let result = receipt(cmd.op == "begin-action" ? "pending" : sent ? "posted" : "completed", cmd.op == "move" || cmd.op == "relative" ? "verified" : sent ? "unknown" : "notApplicable")
            s.gate.finish(cmd.request, result: result)
            s.lastAction = cmd.op
            extra["receipt"] = .object(result)
            onChange?()
            return extra
        } catch {
            let failure = Self.failure(error)
            s.gate.finish(cmd.request, result: receipt(sent ? "unknown" : "refused", "unknown", failure.code))
            if s.gate.phase == .running && (sent || s.device?.lease == nil && s.device != nil || ["ISOLATION_BREACH","STALE_TARGET","FOCUS_MISMATCH","OCCLUDED","DISPLAY_CHANGED","PERMISSION_REQUIRED","TARGET_AMBIGUOUS","UNSAFE_DIALOG","RELEASE_UNKNOWN","OUT_OF_SCOPE","PLACEMENT_FAILED","RECOVERY_WRITE_FAILED"].contains(failure.code)) {
                interrupt(s, reason: failure.code)
            }
            onChange?()
            throw failure
        }
    }

    func takeOver(_ s: DesktopSession) throws {
        guard !allocating else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase == .running || s.gate.phase == .paused else { throw DesktopError("CONTROL_REVOKED") }
        interrupt(s, reason: "MANUAL", human: true, manual: s.gate.external == nil && s.gate.pending == nil && !s.scanning)
        guard s.gate.phase == .manual else { throw DesktopError("WAIT_FOR_QUIESCENCE") }
    }
    func resume(_ s: DesktopSession, human: Bool) throws {
        guard !allocating else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase == .paused || s.gate.phase == .manual, !s.gate.human || human,
              s.gate.pending == nil, s.gate.external == nil, !s.scanning else { throw DesktopError("CONTROL_REVOKED") }
        try s.displayCheck(recorder)
        if s.gate.phase == .manual { s.releaseInput(); try store.save(s.journal) }
        guard s.app?.isActive != true, s.journal.pendingRelease == false else { throw DesktopError("ISOLATION_BREACH") }
        for target in s.targets.values { try target.check(s.initialArea) }
        try s.gate.resume(generation: s.gate.generation, byHuman: human)
        s.deadline = now + s.ttl
        s.dirty = true
        onChange?()
    }

    package func shutdown() async {
        stopping = true
        maintenance?.cancel()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for s in sessions.values where s.endedAt == nil {
            interrupt(s, reason: "SHUTDOWN", human: true)
            _ = await waitUntil(3) { s.gate.pending == nil && !s.scanning && s.gate.external == nil }
            _ = try? await close(s)
        }
        for item in Array(reservations.values) where item.child == nil {
            _ = try? await closeReservation(item)
        }
    }
}
