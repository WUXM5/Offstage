import AppKit
import ApplicationServices
import OSLog

private let isolationLog = Logger(subsystem: "Offstage", category: "DesktopIsolation")

/// Owns the controller credentials. No input route is available without a
/// scoped grant. A local operator can always interrupt a pending action.
@MainActor
package final class DesktopService {
    let recorder: Recorder
    let store: DesktopStore
    let focus = FocusGuard()
    /// The peer of a session whose display is still being connected.
    /// The rules of a task that is about to open.
    var expected = FocusRules()
    var sessions: [UUID: DesktopSession] = [:]
    var reservations: [UUID: DesktopReservation] = [:]
    var held: [pid_t: HeldApp] = [:]
    var reach: ReachWatch?
    var lastTransition: DesktopValue?
    private var allocating = false
    /// A request that waits until macOS can take another display. The tasks go on, and later requests wait behind it.
    private var connecting = false
    /// While displays connect, disconnect or move, new commands wait. Those
    /// under way finish first.
    private var holds = 0
    private var moves = 0
    /// Commands waiting for the displays. They go before the next display.
    private var queued = 0
    var holding: Bool { allocating || holds > 0 }
    var displaysMoving: Bool { moves > 0 }
    private var stopping = false
    /// For an update. Its clients send their requests again.
    package var restarting = false
    private var maintenance: Task<Void, Never>?
    private var appWatch: AnyObject?
    private var running = Set<pid_t>()
    private var openIDs = Set<String>()
    package var onChange: (() -> Void)?
    var now: Double { mac.uptime }
    /// Nothing is wrong with the tasks then. An answer from just before the user came back can arrive after it.
    var locked: Bool {
        if mac.locked { lastLocked = now }
        return now - lastLocked < 1
    }
    private var lastLocked = -TimeInterval.infinity
    var lockedJustNow: Bool { locked || screenJustLocked() }
    package var busy: Bool { allocating || recorder.desktopsInUse }
    /// An agent may think for minutes or lose its connection. Its app stays
    /// open that long after the lease ends, so that the agent can resume.
    package var patience: TimeInterval = 600

    func retireGrant(_ s: DesktopSession) {
        guard store.folder == DesktopStore.support else { return }
        do { try DesktopGrant.retire(id: s.id, owner: s.owner) }
        catch { isolationLog.error("Failed to remove a retired desktop grant") }
    }

    package init(recorder: Recorder, folder: URL? = nil) {
        self.recorder = recorder
        store = DesktopStore(folder: folder ?? DesktopStore.support)
        recorder.belongsToTask = { [weak self] pid in self?.sessions.values.contains { $0.endedAt == nil && $0.runs(pid) } ?? false }
        recorder.beforeDisplayChange = { [weak self] in await self?.holdForDisplays() }
        recorder.afterDisplayChange = { [weak self] in await self?.displaysChanged(quiet: 0.3) }
    }

    private func holdForDisplays() async {
        holds += 1
        _ = await waitUntil(15) {
            !self.sessions.values.contains {
                $0.endedAt == nil && ($0.gate.pending != nil || $0.scanning || $0.gate.phase == .closing ||
                    $0.device?.pressed == true || ($0.device?.keysHeld ?? 0) > 0)
            }
        }
        moves += 1
    }

    private func displaysChanged(quiet: Double) async {
        await settle(quiet: quiet)
        moves -= 1
        holds -= 1
        // A display left over from a recording or from `screen remove` has to go in time as well.
        watch()
    }

    private var wasLocked = false

    /// The user connected or removed a display, closed the lid or rearranged
    /// the screens. macOS and VirtualScreen need a moment to finish.
    private func followDisplays() {
        guard !holding else { return }
        holds += 1
        moves += 1
        Task { @MainActor in await self.displaysChanged(quiet: 0.9) }
    }

    /// Stay with each display and put the task's windows back where they were.
    private func settle(quiet: Double) async {
        func layout() -> [UInt32: CGRect] {
            Dictionary(uniqueKeysWithValues: VirtualScreen.origins().keys.map { ($0, CGDisplayBounds($0)) })
        }
        var active: [DesktopSession] { sessions.values.filter { $0.endedAt == nil } }
        guard !active.isEmpty || !reservations.isEmpty else { return }
        var seen = layout(), since = now
        let limit = now + 8
        while now - since < quiet, now < limit {
            try? await Task.sleep(for: .milliseconds(50))
            let next = layout()
            if next != seen { (seen, since) = (next, now) }
        }
        for item in reservations.values { try? item.base.follow(recorder) }
        for s in active {
            s.lost = (try? s.follow(recorder)) == nil
            if s.lost, s.gate.phase == .running || s.gate.phase == .manual {
                interrupt(s, reason: "DISPLAY_CHANGED", human: s.gate.human)
            }
        }
        let end = now + 2
        while now < end {
            let rows = Windows.visibleWindows()
            var waiting = false
            // When displays change, macOS can send a borrowed window back to where it came from. One that was gone before stays there.
            for target in active.flatMap(\.targets.values) where !target.taken {
                guard let row = rows[target.number], row.pid == target.pid, row.frame != target.frame else { continue }
                AX.arrange(target.element, from: row.frame, to: target.frame, resizable: true)
                waiting = true
            }
            guard waiting else { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Wait for the displays instead of refusing the command.
    func steady(_ s: DesktopSession) async throws {
        do { try s.displayCheck(recorder) }
        catch let error as DesktopError where error.code == "DISPLAY_CHANGED" { followDisplays() }
        catch {}
        queued += 1
        defer { queued -= 1 }
        guard await waitUntil(20, { !self.holding }) else { throw DesktopError("OCCUPIED") }
    }

    /// Its app may have moved the windows while the task was paused. They are no reason not to go on.
    func regain(_ s: DesktopSession, human: Bool) async throws {
        try await steady(s)
        // The user may step in meanwhile.
        let generation = s.gate.generation
        _ = await waitUntil(1) {
            guard s.gate.generation == generation, (try? checkResume(s, human: human)) != nil, let rows = Windows.visibleWindowSnapshot(includingPanels: true) else { return true }
            try? track(s, rows)
            return s.targets.values.allSatisfy { (try? $0.check(s.reach)) != nil }
        }
    }

    /// Let the app finish adapting before a command relies on its windows. One that does not answer gets the same time, and only this
    /// command waits for it.
    private func settled(_ s: DesktopSession, _ ref: String?) async {
        let target = ref.flatMap { try? s.target($0) }
        let limit = now + DesktopSession.settling + 0.5
        var stuck: Bool { target.map { StuckApps.contains($0.pid) } == true }
        while now < limit, s.gate.phase == .running {
            if let target, s.targets[target.number] === target, s.strays.isEmpty, (try? target.check(s.reach)) == nil,
               !FrontProcess.holdsFront(target.pid), s.gate.pending == nil {
                do { try await scan(s) } catch { stopped(s, error); return }
                if s.unsettled == nil, s.strays.isEmpty, !stuck { return }
            }
            guard !s.strays.isEmpty || s.unsettled != nil || stuck else { return }
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// A command found something wrong with the task. Returns what to say.
    private func refuse(_ s: DesktopSession, _ error: Error) -> DesktopError {
        let failure = Self.failure(error)
        if let code = excuse(s, failure.code) { return DesktopError(code) }
        interrupt(s, reason: failure.code)
        return failure
    }

    /// The user did something at this moment that hides or moves every window. Nothing is wrong with the task then.
    func excuse(_ s: DesktopSession, _ code: String) -> String? {
        // The other question takes 50 ms, and the answer can be the same for as long as the user looks at the desktop.
        if !locked, ["STALE_TARGET", "PLACEMENT_FAILED"].contains(code),
           let rows = Windows.visibleWindowSnapshot(includingPanels: true), s.spread(rows) { return "WINDOWS_ASIDE" }
        return lockedJustNow ? "SCREEN_LOCKED" : nil
    }

    func stopped(_ s: DesktopSession, _ error: Error) {
        // Its app quit during the check. That is no reason to pause.
        if s.gate.phase == .running, let pid = s.app?.processIdentifier, ProcessBirth(pid) != s.process, (try? detach(s)) != nil { return }
        let code = Self.failure(error).code
        if code == "DISPLAY_CHANGED" { followDisplays() }
        else if code != "APP_BUSY", excuse(s, code) == nil { interrupt(s, reason: code, human: s.gate.human) }
    }

    func watch() {
        guard maintenance == nil, !stopping else { return }
        appWatch = mac.watchApps(activated: { [weak self] pid in
            guard let self else { return }
            // While the guard holds, this can be an app that asked for the front and was refused.
            guard self.focus.state != "active" || FrontProcess.holdsFront(pid), let identity = ProcessBirth(pid) else { return }
            for s in self.sessions.values where s.gate.phase == .running || s.gate.phase == .manual {
                if s.scopePID == pid || s.pendingPID == pid || s.ownsHelper(pid) {
                    s.noteActivation(pid)
                    self.interrupt(s, reason: "ISOLATION_BREACH", human: s.gate.human)
                } else if s.scopePID == nil, !s.existing.contains(pid), identity.started >= s.opened.timeIntervalSince1970 {
                    // A peer can activate and return to the background before attach.
                    s.activated.insert(identity)
                }
            }
        }, changed: { [weak self] in
            guard let self else { return }
            let now = Set(mac.apps.map(\.processIdentifier))
            let new = now.subtracting(self.running)
            self.running = now
            guard !self.displaysMoving, !new.isEmpty else { return }
            // An app of one task can take a while to answer. First the new ones of all tasks.
            let runs = self.sessions.values.filter { $0.endedAt == nil }.map { s in
                // Learn about a helper before its first window.
                for pid in new { _ = s.ownsHelper(pid) }
                return (s, self.confine(s))
            }
            for (s, apps) in runs { self.listen(s, to: apps) }
        })
        maintenance = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(175))
                guard let self, !Task.isCancelled else { return }
                self.tick()
                if self.sessions.isEmpty, self.reservations.isEmpty, self.held.isEmpty, !self.holding, self.recorder.spare == nil { return self.rest() }
            }
        }
    }

    /// Without tasks and displays there is nothing to look after, and no reason to wake up.
    private func rest() {
        maintenance?.cancel()
        maintenance = nil
        appWatch = nil
    }

    func interrupt(_ s: DesktopSession, reason: String, human: Bool = false, manual: Bool = false) {
        if reason == "ISOLATION_BREACH", s.incident == nil, let pid = s.scopePID ?? s.pendingPID { s.noteActivation(pid) }
        if !human {
            let pid = s.scopePID ?? s.pendingPID ?? 0
            let stage = s.attachment?["stage"]?.text ?? "none"
            let kind = s.incident?["type"]?.text ?? "none"
            let number = s.incident?["window"]?.integer ?? 0
            isolationLog.error("Paused reason=\(reason, privacy: .public) pid=\(pid) attach=\(stage, privacy: .public) incident=\(kind, privacy: .public) window=\(number) bound=\(s.targets.count) suspended=\(s.suspended.count)")
        }
        s.pause(reason, human: human, manual: manual)
        if let pid = s.scopePID, held[pid]?.task == s.id { drop([pid]); Task { await syncFocus() } }
        s.journal.reason = reason
        do { try store.save(s.journal) }
        catch { s.gate.interrupt(.attention, reason: "RECOVERY_WRITE_FAILED") }
        onChange?()
    }

    /// The sizes a display comes in. The default is what a task without a size gets.
    private var sizes: [DesktopValue] {
        DisplayPreset.all.map { size in
            var out: DesktopFields = ["width": .int(Int(size.width)), "height": .int(Int(size.height))]
            if size == DisplayPreset.usual { out["default"] = true }
            return .object(out)
        }
    }

    /// All displays in one place. A free one comes with the arguments that take it.
    private var displays: [DesktopValue] {
        recorder.displayStates.map { d in
            let session = sessions.values.first { $0.endedAt == nil && $0.screen == d.id && $0.host == nil }
            let reservation = reservations.values.first { $0.base.screen == d.id }
            let kind = d.temporary ? "recording" : d.creator != nil ? "standing" : d.parked ? "spare" : reservation != nil ? "reserved" : "task"
            let width = DesktopValue.int(Int(d.size.width)), height = DesktopValue.int(Int(d.size.height))
            var out: DesktopFields = ["screen": .string(d.id), "kind": .string(kind), "width": width, "height": height,
                                      "state": .string(d.vacant ? "free" : reservation != nil && session == nil ? "reserved" : "busy")]
            out["createdBy"] = d.creator.map { .string($0.rawValue) }
            out["task"] = (session?.task ?? reservation?.base.task).map(DesktopValue.string)
            if d.vacant {
                out["freeFor"] = d.freeFor.map { .int(Int($0.components.seconds)) }
                out["removedIn"] = d.removedIn.map { .int(max(0, Int($0.components.seconds))) }
                out["open"] = .object(d.parked ? ["width": width, "height": height] : ["screen": .string(d.id)])
            }
            return .object(out)
        }
    }

    /// Once an hour, for as long as the app runs.
    package func clearSavedFiles() {
        Task { @MainActor [weak self] in
            while let self {
                let store = self.store.folder, open = Set(self.sessions.values.filter { $0.endedAt == nil }.map(\.id.uuidString))
                await Task.detached(priority: .background) { SavedFiles.clear(store, except: open) }.value
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    private func tick() {
        Task { @MainActor in await self.syncFocus() }
        recorder.updateSpare()
        recorder.readPorts()
        if !holding && recorder.pending == 0 && recorder.parkedTooLong && !DesktopIdle.recentInput {
            Task { @MainActor in try? await self.recorder.releaseParked() }
        }
        for item in reservations.values where item.expired(now) && !item.closing {
            Task { @MainActor in
                if !self.holding && item.readyToRemove(at: self.now, active: DesktopIdle.recentInput || !item.base.displayVacant(self.recorder)) {
                    _ = try? await self.closeReservation(item)
                }
            }
        }
        // As soon as the screen is unlocked, the user would see windows that opened there in the meantime.
        let open = sessions.values.contains { $0.endedAt == nil }, locked = open && mac.locked
        // Nobody could move them back.
        if wasLocked, !locked { for s in sessions.values { s.strays.restart() } }
        wasLocked = locked
        let rows = open ? Windows.visibleWindowSnapshot(includingPanels: true) : nil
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
            if case .run = s.scope {
                // Its client reports every few seconds, so it was killed. Nobody waits for the command any more.
                if now > s.deadline { if !holding { Task { @MainActor in _ = try? await self.close(s) } }; continue }
                if displaysMoving { continue }
                listen(s, to: confine(s))
                do {
                    try s.displayCheck(recorder)
                    // The command went on, and nobody else would do this.
                    if s.gate.phase == .paused, ["DISPLAY_CHANGED", "POINTER_GUARD_UNAVAILABLE"].contains(s.gate.reason) { try? resume(s, human: false) }
                    if let rows, !locked { gatherEarly(s, rows); inform(s, rows) }
                    activateFront(s)
                } catch { stopped(s, error) }
                continue
            }
            if now > s.deadline && !s.gate.human && !holding {
                if s.gate.phase == .running { interrupt(s, reason: "HEARTBEAT_EXPIRED") }
                // Without an app there is nothing to come back to.
                if now - s.deadline > (s.scopePID ?? s.pendingPID == nil ? 30 : patience) {
                    if s.gate.external != nil { interrupt(s, reason: "EXTERNAL_UNKNOWN", human: true) }
                    else if s.gate.pending == nil, s.owned || !locked { Task { @MainActor in _ = try? await self.close(s) } }
                    continue
                }
                let left = Recorder.minutes(.seconds(s.deadline + patience - now))
                if s.minutesLeft != left { s.minutesLeft = left; onChange?() }
            } else if s.minutesLeft != nil { s.minutesLeft = nil; onChange?() }
            if displaysMoving { continue }
            confine(s)
            if locked { continue }
            // The scans look after the windows of a running task.
            if s.gate.phase != .running, !s.lost, let rows {
                do {
                    try s.displayCheck(recorder)
                    // The user may have paused it to move a window that is their own.
                    try track(s, rows, bringing: s.gate.phase == .manual)
                    if s.gate.phase == .paused, s.owned, let pid = s.scopePID ?? s.pendingPID { s.gather(rows) { $0 == pid || s.ownsHelper($0) } }
                    // While the screens sleep, no window shows.
                    for target in s.targets.values where Windows.shown(target.number, as: target.surface, in: rows) != nil {
                        target.taken = s.gate.phase == .paused && !s.owned && !s.mostlyHere(target, rows)
                    }
                } catch let error as DesktopError where error.code == "DISPLAY_CHANGED" { followDisplays(); continue } catch {}
            }
            if s.gate.phase != .running, let ref = s.streamTarget {
                do {
                    try s.displayCheck(recorder)
                    let target = try s.target(ref)
                    // So it can reach past the edge until the task goes on. That is no reason to cut a movie short.
                    if s.gate.phase == .paused, !s.owned, s.mostlyHere(target, rows) { s.unsettled = nil } else { _ = try s.agrees(target) }
                } catch { stopped(s, error) }
            }
            guard s.gate.phase == .running || s.gate.phase == .manual else { continue }
            do {
                try s.displayCheck(recorder)
                if let rows { gatherEarly(s, rows); inform(s, rows); try adopt(s, rows) }
                try inspectWindows(s, rows)
                if s.app != nil && (!AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()) {
                    throw DesktopError("PERMISSION_REQUIRED")
                }
                if let p = mac.pointer, CGDisplayBounds(s.display).contains(p) {
                    s.incident = ["type": "pointerEnteredDisplay"]
                    throw DesktopError("ISOLATION_BREACH")
                }
                if let pid = s.scopePID, FrontProcess.holdsFront(pid) {
                    s.noteActivation(pid)
                    throw DesktopError("ISOLATION_BREACH")
                }
                if !holding && s.gate.phase == .running && s.app != nil && !s.scanning && s.gate.pending == nil && (s.dirty || now - s.lastScan > 0.65) {
                    Task { @MainActor in
                        do { try await self.scan(s) }
                        catch { if s.gate.phase == .running { self.stopped(s, error) } }
                    }
                }
            } catch { stopped(s, error) }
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
            case .systemDrag: return DesktopError("SYSTEM_DRAG")
            }
        }
        return DesktopError("OPERATION_FAILED")
    }

    package func handle(_ command: DesktopRequest) async -> ControlResponse {
        var response = ControlResponse(ok: true)
        var session: DesktopSession?
        do {
            try command.validate(now: Date().timeIntervalSince1970)
            guard !stopping else { throw DesktopError(restarting ? "RESTARTING" : "SHUTTING_DOWN") }
            switch command.op {
            case "preflight": response.desktop = try DesktopAdapter.preflight(command.args)
            case "open", "reserve":
                let s = try await open(command)
                response.desktop = reservations[s.id]?.summary(now: now, privateDetails: true) ?? s.summary(privateDetails: true)
                response.credential = s.owner
            case "list":
                response.desktop = ["sessions": .array(sessions.values.filter { $0.endedAt == nil }.map { .object($0.summary(privateDetails: false)) }),
                                    "displays": .array(displays), "sizes": .array(sizes), "parked": .array(recorder.parkedDisplays.map(DesktopValue.string)),
                                    "reservations": .array(reservations.values.map { .object($0.summary(now: now, privateDetails: false)) }),
                                    "pixels": .int(recorder.desktopPixels)]
                response.desktop?["lastTransition"] = lastTransition
            case "recovery":
                response.desktop = ["pending": .array(try store.load().filter { sessions[$0.session] == nil }.map {
                    .object(["session": .string($0.session.uuidString), "windows": .int($0.windows.count),
                             "unconfirmedRelease": .bool($0.pendingRelease), "hasRecording": .bool($0.recording != nil)])
                })]
            case "recover":
                response.desktop = try await recover(command)
            case "keep":
                let movie = URL(fileURLWithPath: try command.args.string("movie", limit: 4096))
                try SavedFiles.keep(movie, in: store.folder)
                response.desktop = ["movie": .string(movie.path), "kept": true]
            default:
                guard let id = command.session.flatMap(UUID.init(uuidString:)) else { throw DesktopError("NOT_AUTHORIZED") }
                if let item = reservations[id] {
                    try item.authorize(command)
                    switch command.op {
                    case "status": response.desktop = item.summary(now: now, privateDetails: true)
                    case "keep-alive":
                        let policy = try command.args["idle"].map { try DesktopIdle($0, fallback: item.base.ttl) }
                        try item.renew(policy, now: now)
                        response.desktop = item.summary(now: now, privateDetails: true)
                    case "acquire":
                        try await steady(item.base)
                        try command.validate(now: Date().timeIntervalSince1970)
                        try item.authorize(command)
                        guard !openIDs.contains(command.request) else { throw DesktopError("ALREADY_OPENED") }
                        try requirePorts()
                        let child = try acquire(command, from: item)
                        openIDs.insert(command.request)
                        response.credential = child.owner
                        response.desktop = child.summary(privateDetails: true)
                    case "close":
                        try requireIdleIfRequested(command, displayStays: recorder.spareLife != .zero)
                        response.desktop = try await closeReservation(item)
                    default: throw DesktopError("INVALID_SCOPE")
                    }
                    break
                }
                guard let s = sessions[id] else { throw DesktopError("SESSION_NOT_FOUND") }
                guard command.credential == s.owner, command.op != "acquire" else { throw DesktopError("NOT_AUTHORIZED") }
                session = s
                // A loop can send these in the background. The agent sees none of the replies.
                defer { if !["heartbeat", "progress"].contains(command.op) { s.toldPlaces() } }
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
            response.error = session.flatMap { explain(failure.code, $0) } ?? failure.localizedDescription
        }
        await syncFocus()
        response.desktop?["focusGuard"] = .string(focus.state)
        response.desktop?["focusGuardReason"] = focus.reason.map(DesktopValue.string)
        response.desktop?["request"] = .string(command.request)
        return response
    }

    /// Codes that cover several causes. Say which one it was.
    private func explain(_ code: String, _ s: DesktopSession) -> String? {
        let app = s.incident?["application"]?.text ?? L("任务应用", "The task's app")
        switch (code, s.incident?["type"]?.text) {
        case ("ISOLATION_BREACH", "pointerEnteredDisplay"):
            return L("鼠标进了虚拟屏，已暂停。", "Paused. The pointer entered the task's display.")
        case ("ISOLATION_BREACH", "keyboard"): return L("\(app) 拿到了键盘，已暂停。", "Paused. \(app) took the keyboard.")
        case ("ISOLATION_BREACH", "activation"): return L("\(app) 到了前台，已暂停。", "Paused. \(app) came to the front.")
        case ("WINDOW_ESCAPED", "windowTooLarge"):
            let area = "\(Int(s.reach.width)) × \(Int(s.reach.height))"
            return L("窗口比虚拟屏大，放不下，控制已暂停。这块屏能放 \(area)，窗口尺寸见 incident，请开更大的屏。",
                     "Control is paused. A window does not fit on the display, which holds \(area). See incident for its size and open a larger display.")
        case ("INSTANCE_NOT_READY", _):
            switch s.attachment?["stage"]?.text {
            case "registration", "launching": return L("等待超时：应用还没有启动完，主线程可能在忙。", "Timed out. The app has not finished launching. Its main thread may be busy.")
            case "windowVisible": return L("等待超时：屏幕上还没有这个编号的窗口。", "Timed out. No window with this number is on screen yet.")
            case "accessibility": return L("等待超时：应用没有回答辅助功能的查询，主线程可能在忙。", "Timed out. The app did not answer Accessibility. Its main thread may be busy.")
            default: return nil
            }
        default: return nil
        }
    }

    /// Refuse before allocating a screen or retiring the reservation. The
    /// caller decides when to retry, so there are no pending background jobs.
    private func requireIdleIfRequested(_ cmd: DesktopRequest, displayStays: Bool) throws {
        guard try cmd.args.flag("ifIdle"), !displayStays else { return }
        guard !holding && recorder.pending == 0 else { throw DesktopError("OCCUPIED") }
        guard !DesktopIdle.recentInput else { throw DesktopError("USER_ACTIVE") }
    }

    /// Every program that starts can cost WindowServer a port. Tasks that are open go on.
    private func requirePorts() throws {
        guard recorder.ports < ServerPorts.full else { throw DesktopError("RESTART_NEEDED") }
    }

    private func open(_ cmd: DesktopRequest) async throws -> DesktopSession {
        await recorder.knowPorts()
        // Displays connect one at a time. Later requests wait their turn.
        func turn() async throws {
            while holding || queued > 0 {
                try await Task.sleep(for: .milliseconds(100))
                try cmd.validate(now: Date().timeIntervalSince1970)
            }
        }
        repeat { try await turn(); if connecting { try await Task.sleep(for: .milliseconds(100)) } } while connecting
        guard !openIDs.contains(cmd.request) else { throw DesktopError("ALREADY_OPENED") }
        let args = cmd.args, id = UUID()
        let name = try cmd.taskName()
        let strict = try args.flag("strict")
        var adapter = DesktopAdapter.ordinary
        let reserved = cmd.op == "reserve" ? try ReservedTarget.resolve(args) : []
        let run = try args.flag("run")
        guard !reserved.isEmpty || run && args["window"] == nil && args["executable"] == nil ||
            !run && ["window", "app", "executable"].filter({ args[$0] != nil }).count == 1
        else { throw DesktopError("INVALID_SCOPE") }
        // Apps that the command starts with open and whose environment macOS hides.
        let named = try !run ? [] : (args["app"].map { $0.items ?? [$0] } ?? []).map { item -> String in
            guard let path = item.text, path.hasPrefix("/"), let file = Bundle(url: URL(fileURLWithPath: path))?.executableURL
            else { throw DesktopError("INVALID_SCOPE") }
            return file.resolvingSymlinksInPath().path
        }
        // A command of `offstage run` operates what it started. That is on the run's display already.
        var host = args["inside"]?.text.flatMap(UUID.init(uuidString:)).flatMap { sessions[$0] }.flatMap { $0.endedAt == nil && $0.gate.phase == .running ? $0 : nil }
        var chosen: DesktopSession.Chosen?
        let scope: DesktopSession.Scope
        if let first = reserved.first {
            scope = first.scope
            adapter = first.adapter
        } else if run {
            scope = .run
        } else if args["window"] != nil {
            let number = try args.int("window", 1...Int(UInt32.max))
            guard !locked else { throw DesktopError("SCREEN_LOCKED") }
            guard let w = try? Windows.find(WindowQuery(id: number)), let birth = ProcessBirth(Windows.pid(of: w)) else { throw DesktopError("STALE_TARGET") }
            let pid = Windows.pid(of: w)
            if let host, host.runs(pid), let file = mac.app(pid)?.executableURL {
                scope = .peer(file.resolvingSymlinksInPath())
                chosen = .init(number: number, pid: pid, birth: birth)
            } else {
                // It has no place of the user's to return to.
                guard !recorder.busyWindows.contains(number), AX.frame(w).map(recorder.shows) != true else { throw DesktopError("ON_DISPLAY") }
                scope = .borrow(number, pid, birth)
                host = nil
            }
        } else {
            let isPeer = args["executable"] != nil
            let path = try args.string(isPeer ? "executable" : "app", limit: 4096)
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard path.hasPrefix("/"), isPeer ? FileManager.default.isExecutableFile(atPath: url.path) :
                (url.pathExtension == "app" && Bundle(url: url)?.executableURL != nil) else { throw DesktopError("INVALID_SCOPE") }
            scope = isPeer ? .peer(url) : .launch(url)
        }
        // What a borrowed app opens for the agent comes along unless the agent says no.
        var follow = try args.flag("follow")
        if args["follow"] == nil, args["window"] != nil { follow = true }
        if args["title"] != nil {
            guard case .launch = scope else { throw DesktopError("INVALID_SCOPE") }
            _ = try args.string("title", limit: 120)
        }
        if strict || args["adapter"] != nil {
            guard args["screen"] == nil, args["title"] == nil else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            switch scope {
            case .peer where args["adapter"] == nil: break
            case .launch(let url):
                adapter = try DesktopAdapter.select(url, args: args)
                guard adapter.available(url) else { throw DesktopError("OCCUPIED") }
            default: throw DesktopError("UNSUPPORTED_BACKGROUND")
            }
        }
        var loan = try args["screen"] == nil || host != nil ? nil : args.string("screen")
        var size = DisplayPreset.usual
        let sized = args["width"] != nil || args["height"] != nil
        // Without a size, any free display that is large enough will do. Only a run takes a standing one on its own.
        if loan == nil, !sized, let free = recorder.displayStates.filter({
            $0.vacant && (run || $0.parked) && $0.size.width >= size.width && $0.size.height >= size.height
        }).min(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height }) {
            if free.parked { size = free.size } else { loan = free.id }
        }
        var width = args["width"] == nil ? Int(size.width) : try args.int("width", 320...4096)
        var height = args["height"] == nil ? Int(size.height) : try args.int("height", 240...2560)
        if let loan {
            guard let available = recorder.screens.first(where: { $0.id == loan }), available.recording == nil,
                  let existing = recorder.desktopSize(loan), args["width"] == nil && args["height"] == nil
            else { throw DesktopError("OCCUPIED") }
            width = Int(existing.width)
            height = Int(existing.height)
        }
        if sized, host == nil { try DisplayPreset.check(CGSize(width: width, height: height)) }
        let ttl = args["ttl"] == nil ? 90 : try args.int("ttl", 10...3600)
        let idle = try DesktopIdle(args["idle"], fallback: TimeInterval(ttl))
        if adapter == .chrome || reserved.contains(where: { $0.adapter == .chrome }) {
            _ = try ChromeSession.frame(in: CGRect(x: 0, y: 0, width: width, height: height), index: 0)
        }
        let executable: DesktopPeerIdentity?
        switch scope {
        case .peer(let url): executable = try DesktopPeerIdentity(url)
        case .launch(let url) where adapter != .ordinary:
            guard let file = Bundle(url: url)?.executableURL else { throw DesktopError("INVALID_SCOPE") }
            executable = try DesktopPeerIdentity(file.resolvingSymlinksInPath())
        default: executable = nil
        }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw DesktopError("PERMISSION_REQUIRED") }
        try cmd.validate(now: Date().timeIntervalSince1970)
        let existing = Set(mac.apps.map(\.processIdentifier))
        let opened = Date()
        if let host {
            try host.displayCheck(recorder)
            let s = DesktopSession(id: id, name: name, screen: host.screen, display: host.display, area: host.initialArea, borrowed: host.borrowed,
                scope: scope, follow: follow, title: args["title"]?.text, existing: existing, ttl: Double(ttl), opened: opened, now: now)
            s.executable = executable
            s.adapter = adapter
            s.host = host.id
            s.chosen = chosen
            sessions[id] = s
            openIDs.insert(cmd.request)
            watch()
            onChange?()
            return s
        }
        try requirePorts()
        let stays = loan != nil || recorder.hasSpare(width: width, height: height)
        try requireIdleIfRequested(cmd, displayStays: stays)
        connecting = true
        defer { connecting = false }
        if !stays { try await recorder.makeRoom() }
        defer { if !stays { recorder.room.give() } }
        if !stays { try await turn() }
        if restarting { throw DesktopError("RESTARTING") }
        allocating = true
        defer { allocating = false }
        // Fill the list first. The calls compete with every app that is
        // adapting to a new display.
        // The guard also has to run before the task shows. A program that registers while the menu bar icon changes costs
        // WindowServer a port for good (26.6.2), and each command of `offstage run` starts a guard.
        if reserved.isEmpty {
            switch scope {
            case .peer(let url): expected.programs = [.init(path: url.path, since: opened.timeIntervalSince1970)]
            case .run: (expected.runs, expected.since) = ([id.uuidString], opened.timeIntervalSince1970)
            default: break
            }
            await syncFocus()
        }
        defer { expected = FocusRules() }
        let before = DesktopTransition()
        let screen = try await recorder.reserveDesktop(id, loan: loan, width: width, height: height)
        lastTransition = before.measure("reserve")
        do {
            let (display, area) = try recorder.managedDisplay(screen)
            let s = DesktopSession(id: id, name: name, screen: screen, display: display, area: area, borrowed: loan != nil,
                scope: scope, follow: follow, title: args["title"]?.text, existing: existing, ttl: Double(ttl), opened: opened, now: now)
            s.executable = executable
            s.adapter = adapter
            if run {
                s.active = try args.flag("active")
                (s.rules.runs, s.rules.since) = ([id.uuidString], opened.timeIntervalSince1970)
                s.rules.programs = Set(named.map { .init(path: $0, since: opened.timeIntervalSince1970, run: id.uuidString) })
            }
            s.transition = lastTransition
            try s.displayCheck(recorder)
            guard let workspace = s.workspace, !workspace.usable.isEmpty else { throw DesktopError("DISPLAY_CHANGED") }
            guard !stopping else { throw DesktopError(restarting ? "RESTARTING" : "SHUTTING_DOWN") }
            // The number can have come in meanwhile.
            try requirePorts()
            guard recorder.isClear(area) else { throw DesktopError("OCCUPIED") }
            try cmd.validate(now: Date().timeIntervalSince1970)
            if !reserved.isEmpty {
                for target in reserved { try target.revalidate() }
                reservations[id] = DesktopReservation(base: s, targets: reserved, idle: idle)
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
        if case .run = s.scope {
            switch cmd.op {
            case "heartbeat":
                // The next window would open on the user's screen. The client stops the command.
                guard !recorder.lost(s.screen) else { throw DesktopError("SESSION_NOT_FOUND") }
                s.deadline = now + s.ttl
                return [:]
            case "attach":
                // The command, before its first instruction. macOS may hide its environment.
                let pid = pid_t(try args.int("pid", 2...Int(Int32.max)))
                guard let birth = ProcessBirth(pid), birth.started >= s.opened.timeIntervalSince1970 else { throw DesktopError("STALE_TARGET") }
                s.rules.processes[pid] = birth
                return [:]
            case "close": return try await close(s, finished: true)
            case "status", "progress": break
            default: throw DesktopError("INVALID_SCOPE")
            }
        }
        switch cmd.op {
        case "status": return [:]
        case "position":
            try s.gate.check(cmd.generation)
            return [:]
        case "progress":
            try s.gate.check(cmd.generation)
            guard now < s.deadline else { throw DesktopError("CONTROL_REVOKED") }
            let report = try TaskProgress(args)
            if s.progress != report { s.progress = report; onChange?() }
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
            guard args["ifIdle"] == nil else { throw DesktopError("INVALID_SCOPE") }
            // A command that failed can have paused the task. Its controller may still end it, unless a person stepped in.
            guard cmd.generation == s.gate.generation || !s.gate.human, s.gate.phase != .manual else { throw DesktopError("CONTROL_REVOKED") }
            return try await close(s)
        case "pause":
            try s.gate.check(cmd.generation)
            interrupt(s, reason: "PAUSED")
            return [:]
        case "take-over":
            guard await waitUntil(20, { !self.holding }) else { throw DesktopError("OCCUPIED") }
            guard cmd.generation == s.gate.generation, !s.gate.human else { throw DesktopError("CONTROL_REVOKED") }
            try takeOver(s)
            s.controllerHandoff = s.gate.generation
            return [:]
        case "resume", "give-back":
            guard cmd.generation == s.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
            // A controller may withdraw its own handoff until a person acts.
            // A local pause, manual input or Esc leaves handback to the operator.
            var ownHandoff: Bool { cmd.op == "give-back" && s.controllerHandoff == s.gate.generation }
            try await regain(s, human: ownHandoff)
            guard cmd.generation == s.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
            try resume(s, human: ownHandoff)
            return [:]
        case "end-action":
            let token = try args.string("id")
            guard s.gate.external == token else { throw DesktopError("CONTROL_REVOKED") }
            let failed = try args.flag("failed")
            s.gate.endExternal(token, failed: failed)
            if failed { interrupt(s, reason: "EXTERNAL_UNKNOWN", human: true) }
            else if s.gate.phase == .running {
                // The action is over, whatever can be seen of the windows now.
                if locked { s.dirty = true }
                else {
                    do { try await scan(s) }
                    catch { let failure = refuse(s, error); if !["SCREEN_LOCKED", "WINDOWS_ASIDE"].contains(failure.code) { throw failure } }
                }
            }
            onChange?()
            return [:]
        default: break
        }
        try s.gate.check(cmd.generation)
        guard now < s.deadline else { throw DesktopError("CONTROL_REVOKED") }
        s.deadline = now + s.ttl
        // The picture is there already, and the checks go on without it. Looking at the windows again took most of the time.
        if cmd.op == "frame" { return try await frame(cmd, s) }
        // The windows are still where they were. Only Accessibility does not see them.
        if !["detach", "unsubscribe", "stop-recording", "prepare-exit"].contains(cmd.op) {
            // Most of the time Mission Control is open for a moment only.
            let back = s.displaced() ? await waitUntil(3, { !s.displaced() }) : true
            guard !locked else { throw DesktopError("SCREEN_LOCKED") }
            guard back else { throw DesktopError("WINDOWS_ASIDE") }
        }
        try await steady(s)
        await settled(s, args["target"]?.text)
        // A background census may be waiting for AppKit to populate a new dialog.
        // Do not consume a command or post input until that check has completed.
        if s.scanning && s.gate.pending == nil && !s.targets.isEmpty {
            guard await waitUntil(0.6, { !s.scanning || s.gate.phase != .running }) else { throw DesktopError("OCCUPIED") }
        }
        try cmd.validate(now: Date().timeIntervalSince1970)
        try s.gate.check(cmd.generation)
        try s.displayCheck(recorder)
        if s.dedicated && s.app != nil && !["detach", "unsubscribe", "stop-recording"].contains(cmd.op) {
            do { try inspectWindows(s) } catch { throw refuse(s, error) }
        }
        switch cmd.op {
        case "windows":
            if !s.scanning && s.gate.pending == nil {
                do { try await scan(s) }
                catch { throw s.gate.phase == .running ? refuse(s, error) : error }
            }
            return [:]
        case "capture", "controls", "capabilities":
            do { return try await observe(cmd, s) }
            catch { throw excuse(s, Self.failure(error).code).map { DesktopError($0) } ?? error }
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
                "delivery": .string(delivery), "effect": .string(effect),
                "interference": .string(s.interruptions > interruptions && ["ISOLATION_BREACH","WINDOW_ESCAPED"].contains(s.gate.reason ?? "") ? "observed" : "unknown"),
                "elapsedMs": .int(Int((now - started) * 1000)), "generation": .int(cmd.generation ?? -1)]
            if let target = args["target"]?.text { fields["target"] = .string(target) }
            if let code { fields["error"] = .string(code) }
            return fields
        }
        do {
            var extra: DesktopFields = [:]
            switch cmd.op {
            case "bind", "launch", "attach":
                try await connect(cmd, s)
                await holdBorrowed(s)
            case "new-window": try await browserWindow(cmd, s)
            case "suspend-window":
                try s.suspend(s.target(args.string("target")), explicit: true)
                try store.save(s.journal)
            case "rebind": try await rebind(cmd, s)
            case "detach": try detach(s)
            case "prepare-exit":
                // The cooperating launcher withdraws its final input lease
                // before the peer removes its AX tree during normal shutdown.
                guard case .peer = s.scope, let pid = s.scopePID, s.process == ProcessBirth(pid),
                      !FrontProcess.holdsFront(pid), !s.targets.isEmpty || !s.suspended.isEmpty else { throw DesktopError("STALE_TARGET") }
                s.gate.interrupt(.retiring,reason:"PEER_EXIT")
                s.watch = nil
                s.changeLayout()
                s.targets.removeAll()
                s.suspended.removeAll()
                try store.save(s.journal)
                guard !s.journal.pendingRelease else { throw DesktopError("RELEASE_UNKNOWN") }
            case "subscribe", "record", "unsubscribe", "stop-recording": extra = try await media(cmd, s)
            case "begin-action":
                guard case .peer = s.scope else { throw DesktopError("INVALID_SCOPE") }
                let target = try s.target(args.string("target"))
                try target.check(s.reach)
                if try args.flag("mayHide") {
                    try s.suspend(target, explicit: false)
                    try store.save(s.journal)
                }
                s.gate.external = cmd.request
            case "activate", "deactivate", "move", "relative", "down", "up", "click", "drag", "scroll", "key", "key-down", "key-up", "text", "press", "set-value":
                try await input(cmd, s, sent: &sent)
                if cmd.op == "move" { extra["note"] = .string(L("控件和网页的悬停效果不会触发。", "Hover effects of controls and web pages do not react to this pointer.")) }
            default: throw DesktopError("INVALID_OPERATION")
            }
            let result = receipt(cmd.op == "begin-action" ? "pending" : sent ? "posted" : "completed", cmd.op == "move" || cmd.op == "relative" ? "verified" : sent ? "unknown" : "notApplicable")
            s.gate.finish(cmd.request, result: result)
            s.lastAction = cmd.op
            extra["receipt"] = .object(result)
            onChange?()
            return extra
        } catch {
            let found = Self.failure(error), harmless = ["SYSTEM_DRAG", "APP_BUSY", "OCCLUDED", "OCCLUDED_MIDWAY", "MENU_CLOSED", "WINDOW_MOVED"].contains(found.code)
            let excuse = harmless ? self.locked ? "SCREEN_LOCKED" : nil : excuse(s, found.code)
            // The browser can have the new window already.
            let failure = excuse.map { DesktopError(sent || cmd.op == "new-window" ? $0 + "_MIDWAY" : $0) } ?? found
            // Nobody can say now when the rest of a drag would follow. A device whose event failed takes no more. The next input gets a new one.
            if excuse != nil, let d = s.device, d.lease == nil || sent && (d.pressed || d.keysHeld > 0) {
                s.releaseInput()
                try? store.save(s.journal)
            }
            s.gate.finish(cmd.request, result: receipt(sent ? "unknown" : "refused", "unknown", failure.code))
            let unsafe = ["ISOLATION_BREACH","STALE_TARGET","FOCUS_MISMATCH","DISPLAY_CHANGED","PERMISSION_REQUIRED",
                          "TARGET_AMBIGUOUS","UNSAFE_DIALOG","RELEASE_UNKNOWN","OUT_OF_SCOPE","PLACEMENT_FAILED","RECOVERY_WRITE_FAILED",
                          "WINDOW_ESCAPED","WINDOW_CENSUS_FAILED","BROWSER_PIPE_FAILED","BACKGROUND_LAUNCH_FAILED"]
            // After a system drag the button is up again and nothing moved. A busy app has lost nothing, and a covered one got nothing.
            if s.gate.phase == .running && !["SYSTEM_DRAG", "APP_BUSY", "OCCLUDED", "OCCLUDED_MIDWAY", "MENU_CLOSED", "WINDOW_MOVED", "SCREEN_LOCKED", "SCREEN_LOCKED_MIDWAY", "WINDOWS_ASIDE", "WINDOWS_ASIDE_MIDWAY", "DISPLAYS_ASLEEP"].contains(failure.code) && (sent || s.device?.lease == nil && s.device != nil || unsafe.contains(failure.code) ||
                (cmd.op == "launch" && (s.app != nil || s.browser != nil))) {
                interrupt(s, reason: failure.code)
            }
            onChange?()
            throw failure
        }
    }

    func takeOver(_ s: DesktopSession) throws {
        guard !holding else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase == .running || s.gate.phase == .paused else { throw DesktopError("CONTROL_REVOKED") }
        interrupt(s, reason: "MANUAL", human: true, manual: s.gate.external == nil && s.gate.pending == nil && !s.scanning)
        guard s.gate.phase == .manual else { throw DesktopError("WAIT_FOR_QUIESCENCE") }
    }
    private func checkResume(_ s: DesktopSession, human: Bool) throws {
        guard !holding else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase == .paused || s.gate.phase == .manual, !s.gate.human || human,
              s.gate.pending == nil, s.gate.external == nil, !s.scanning else { throw DesktopError("CONTROL_REVOKED") }
        guard !locked || s.targets.isEmpty else { throw DesktopError("SCREEN_LOCKED") }
        guard !s.displaced() else { throw DesktopError("WINDOWS_ASIDE") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
        guard s.scopePID.map(FrontProcess.holdsFront) != true else { throw DesktopError("ISOLATION_BREACH") }
    }
    func resume(_ s: DesktopSession, human: Bool) throws {
        try checkResume(s, human: human)
        if s.gate.phase == .manual { s.releaseInput(); try store.save(s.journal) }
        guard s.journal.pendingRelease == false else { throw DesktopError("ISOLATION_BREACH") }
        for target in s.targets.values { try target.check(s.reach); target.taken = false }
        try s.gate.resume(generation: s.gate.generation, byHuman: human)
        s.strays.forgive()
        Task { await holdBorrowed(s) }
        s.controllerHandoff = nil
        s.incident = nil
        s.unsettled = nil
        s.deadline = now + s.ttl
        s.dirty = true
        onChange?()
    }

    /// The tasks that quitting would end, with those that wait for their next test.
    package var taskNames: [String] {
        (sessions.values.filter { $0.endedAt == nil } + reservations.values.filter { $0.child == nil }.map(\.base))
            .sorted { $0.opened < $1.opened }.map(\.task)
    }

    /// The tasks that an update would end, and those with a video that it would stop.
    package var cutByUpdate: Set<String> {
        let videos = sessions.values.compactMap { $0.stream?.movie == nil ? nil : $0.stream?.id }
        return Set(videos + (sessions.values.filter(\.endsWithOffstage).map(\.id) + reservations.values.map(\.base.id)).map(\.uuidString))
    }

    /// Those that an update would end. The others go on afterwards.
    package var tasksThatEnd: [String] {
        (sessions.values.filter(\.endsWithOffstage) + reservations.values.filter { $0.child == nil }.map(\.base))
            .sorted { $0.opened < $1.opened }.map(\.task)
    }

    /// Offstage is about to restart for an update.
    package func pauseForRestart() async {
        guard !stopping else { return }
        (stopping, restarting) = (true, true)
        let ending = sessions.values.filter(\.endsWithOffstage)
        for s in ending { interrupt(s, reason: "SHUTDOWN", human: true) }
        await endApps(of: ending)
        for s in ending { _ = try? await close(s) }
        for item in Array(reservations.values) where item.child == nil { _ = try? await closeReservation(item) }
        _ = await waitUntil(5) { !self.holding && self.sessions.values.allSatisfy { $0.gate.pending == nil && !$0.scanning } }
        for s in sessions.values where s.endedAt == nil {
            s.releaseInput()
            if let stream = s.stream { (s.finishingFeed, s.stream, s.streamTarget) = (stream.stop(), nil, nil) }
            // The agent asks for its video later. One that the user started goes to their folder now.
            if s.keepsMovie { _ = try? await finishFeed(s) } else { _ = await s.finishingFeed?.value }
            try? store.save(s.journal)
        }
        rest()
    }

    /// With force, the apps of the tasks quit whatever they still have open.
    @discardableResult
    package func shutdown(force: Bool = false) async -> Bool {
        guard !stopping else { return false }
        stopping = true
        rest()
        if force {
            let open = sessions.values.filter { $0.endedAt == nil }
            for s in open { interrupt(s, reason: "SHUTDOWN", human: true) }
            await endApps(of: open)
        }
        for s in sessions.values where s.endedAt == nil {
            interrupt(s, reason: "SHUTDOWN", human: true)
            _ = await waitUntil(3) { s.gate.pending == nil && !s.scanning && s.gate.external == nil }
            _ = try? await close(s)
        }
        for item in Array(reservations.values) where item.child == nil {
            _ = try? await closeReservation(item)
        }
        // A save sheet or a live peer must stay on its display. Removing
        // it here would make macOS move the windows onto a physical screen.
        if !force, !reservations.isEmpty || sessions.values.contains(where: { $0.needsDisplay(recorder) }) {
            stopping = false
            watch()
            return false
        }
        drop(Array(held.keys))
        focus.stop()
        return true
    }
}
