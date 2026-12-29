import AppKit
import AVFoundation
import OSLog

/// What Offstage knows about its displays, the windows on them and the tasks. The process that has the displays (see DisplayHolder)
/// keeps a copy in memory for the next run. That can be a later version: a field added here has to be optional.
@MainActor
package final class Handover {
    struct State: Codable, Equatable {
        var recorder: Recorder.Saved
        let tasks: [DesktopSession.Saved]
        let names: [String: String]
    }

    private let recorder: Recorder, service: DesktopService
    /// The names the user gave to displays
    private let names: () -> [String: String]
    private var last: State?
    private var watch: Task<Void, Never>?, ready = false

    package init(recorder: Recorder, service: DesktopService, names: @escaping () -> [String: String] = { [:] }) {
        (self.recorder, self.service, self.names) = (recorder, service, names)
        DisplayLink.onLoss = { [weak self] in
            self?.last = nil
            self?.watch?.cancel()
            self?.watch = nil
            recorder.displaysLost()
            service.displaysLost()
        }
    }

    var state: State { State(recorder: recorder.saved, tasks: service.saved, names: names()) }

    /// Before Offstage takes any request. Returns the names of the displays.
    package func takeOver() async -> [String: String] {
        guard let (link, displays, note) = await DisplayLink.takeOver() else { return [:] }
        var state: State?
        do { state = try note.map { try JSONDecoder().decode(State.self, from: $0) } }
        catch { Logger(subsystem: "Offstage", category: "Handover").error("Cannot read what the last run left: \(error, privacy: .public)") }
        state?.recorder.screens.removeAll { !displays.contains($0.display.display) }
        // One that was being connected
        for id in displays.subtracting(state?.recorder.screens.map(\.display.display) ?? []) { link.tell(.release(id)) }
        guard let state else { return [:] }
        await restore(state)
        if DisplayLink.current !== link { recorder.displaysLost(); service.displaysLost() }
        return state.names
    }

    func restore(_ state: State) async {
        await recorder.restore(state.recorder)
        service.restore(state.tasks)
        recorder.finishRestoring(tasks: Set(service.saved.map(\.id)))
    }

    /// Offstage takes requests now. Clients that waited for it see that the socket of the holder is gone.
    package func start() {
        ready = true
        save()
    }

    /// After each request, before its answer goes out: what the client was told holds after a crash.
    package func settle() async {
        save()
        await DisplayLink.current?.settle()
    }

    /// Call it when something changed.
    package func save() {
        guard ready, let link = DisplayLink.current else { return }
        let state = state
        // Some changes come without a word, such as a helper that an app started.
        if state.recorder.screens.isEmpty { watch?.cancel(); watch = nil }
        else if watch == nil {
            watch = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { self?.save() }
                }
            }
        }
        guard state != last, let note = try? JSONEncoder().encode(state) else { return }
        last = state
        link.tell(.note(note))
    }

    /// Offstage quits now, and the updated one opens.
    package func leave() async {
        save()
        _ = await DisplayLink.current?.ask(.wait(120))
    }
}

extension DesktopSession {
    struct Saved: Codable, Equatable {
        let id: UUID, owner: String, task: String, screen: String, display: UInt32, borrowed: Bool, scope: Scope, follow: Bool
        let title: String?, existing: Set<pid_t>, ttl: Double, opened: Date, deadline: Double
        let phase: String, reason: String?, human: Bool, generation: Int, layout: Int, external: String?, handoff: Int?, chosen: Chosen?
        let movie: URL?, keepsMovie: Bool
        var journal: DesktopJournal
        let host: UUID?, active: Bool, known: Set<Int>?, adopted: Set<Int>, windows: Set<Int>, adapter: String
        let executable: DesktopPeerIdentity?, pid: pid_t?, attached: Bool, process: ProcessBirth?, children: [pid_t: ProcessBirth]
        let returned: [DesktopValue], rules: FocusRules
    }

    /// It depends on this run of Offstage: a strict browser on its pipe, a reservation on its order. One that only gives its display
    /// back is as good as over.
    var endsWithOffstage: Bool { endedAt == nil && !vacated && (reservation != nil || adapter == .chrome) }

    /// nil when there is nothing to go on with.
    var saved: Saved? {
        guard endedAt == nil, !vacated, !endsWithOffstage else { return nil }
        return Saved(id: id, owner: owner, task: task, screen: screen, display: display, borrowed: borrowed, scope: scope, follow: follow,
                     title: titleFilter, existing: existing, ttl: ttl, opened: opened, deadline: deadline, phase: gate.phase.rawValue,
                     reason: gate.reason, human: gate.human, generation: gate.generation, layout: gate.layout, external: gate.external,
                     handoff: controllerHandoff, chosen: chosen, movie: movieFile, keepsMovie: keepsMovie, journal: journal, host: host,
                     active: active, known: known, adopted: adopted, windows: kept.union(targets.keys).union(suspended.keys), adapter: adapter.rawValue,
                     executable: executable, pid: scopePID ?? pendingPID, attached: app != nil, process: process, children: children,
                     returned: returned, rules: rules)
    }

    convenience init(_ saved: Saved, area: CGRect) {
        self.init(id: saved.id, name: saved.task, screen: saved.screen, display: saved.display, area: area, borrowed: saved.borrowed,
                  scope: saved.scope, follow: saved.follow, title: saved.title, existing: saved.existing, ttl: saved.ttl, opened: saved.opened,
                  now: mac.uptime, owner: saved.owner)
        (journal, host, active, known, adopted, kept) = (saved.journal, saved.host, saved.active, saved.known, saved.adopted, saved.windows)
        (adapter, executable, children, returned, rules) = (DesktopAdapter(rawValue: saved.adapter) ?? .ordinary, saved.executable, saved.children, saved.returned, saved.rules)
        // 0.10.6 did not write these down.
        if !rules.runs.isEmpty, rules.since == nil {
            rules.since = saved.opened.timeIntervalSince1970
            rules.programs = Set(rules.programs.map { .init(path: $0.path, since: $0.since, run: saved.id.uuidString) })
            // It also took apps of other runs for its own.
            let runs = rules.runs
            rules.processes = rules.processes.filter { pid, birth in RunMark.of(pid, birth).map(runs.contains) ?? true }
        }
        (controllerHandoff, chosen) = (saved.handoff, saved.chosen)
        if let movie = saved.movie ?? journal.recording.map(URL.init(fileURLWithPath:)) {
            // The agent has not asked for it yet. After a crash the file has no end, and nothing can play it.
            (movieFile, keepsMovie) = (movie, saved.keepsMovie)
            finishingFeed = Task { (try? await AVURLAsset(url: movie).load(.isPlayable)) == true }
        }
        var external = saved.external
        // The journal knows an app from the moment it starts.
        if let pid = saved.pid ?? journal.launched, let birth = saved.process ?? journal.birth, ProcessBirth(pid) == birth {
            process = birth
            if case .launch = saved.scope { app = mac.app(pid) } else if saved.attached { app = mac.app(pid) }
            if app == nil { pendingPID = pid }
        } else { (journal.pendingRelease, external) = (false, nil) }
        var phase = DesktopGate.Phase(rawValue: saved.phase) ?? .paused, reason = saved.reason
        switch phase {
        // The client of a command only reports that it is there. An agent has to look at its windows again.
        case .running where saved.scope == .run: break
        case .running, .retiring, .closing: (phase, reason) = (.paused, "RESTARTED")
        default:
            deadline = saved.deadline
            if phase == .manual { phase = .paused }
        }
        // Offstage crashed while a button or a key was down.
        if journal.pendingRelease { (phase, reason) = (.attention, "RELEASE_UNKNOWN") }
        // The same generation, so the client can go on with what it has.
        gate = DesktopGate(generation: saved.generation, layout: saved.layout, phase: phase, reason: reason, human: saved.human, external: external)
    }
}

extension DesktopService {
    var saved: [DesktopSession.Saved] { sessions.values.compactMap(\.saved).sorted { $0.opened < $1.opened } }

    /// The tasks go on where they were. Their apps never stopped.
    func restore(_ tasks: [DesktopSession.Saved]) {
        // What a task did to windows is on disk before it does it, and can be newer than the copy.
        let written = (try? store.load()) ?? []
        for item in tasks where item.host == nil || tasks.contains(where: { $0.id == item.host }) {
            guard let (display, area) = try? recorder.managedDisplay(item.screen), display == item.display else { continue }
            var item = item
            if let journal = written.first(where: { $0.session == item.id }) { item.journal = journal }
            let s = DesktopSession(item, area: area)
            sessions[s.id] = s
            guard let pid = s.scopePID ?? s.pendingPID else { continue }
            recorder.reclaimProcess(pid, owner: s.id)
            if s.app != nil { watchWindows(s, pid) }
        }
        watch()
        onChange?()
    }

    /// The displays are gone. The next window of a command would open on the user's screen, so its run ends, and its client stops it.
    func displaysLost() {
        for s in sessions.values where s.endedAt == nil && s.scope == .run { Task { _ = try? await close(s) } }
    }
}
