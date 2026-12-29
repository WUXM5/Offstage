import AppKit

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
            recorder.displaysLost()
        }
    }

    var state: State { State(recorder: recorder.saved, tasks: service.saved, names: names()) }

    /// Before Offstage takes any request. Returns the names of the displays.
    package func takeOver() async -> [String: String] {
        guard let (link, displays, note) = DisplayLink.takeOver() else { return [:] }
        var state = note.flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        state?.recorder.screens.removeAll { !displays.contains($0.display.display) }
        // One that was being connected
        for id in displays.subtracting(state?.recorder.screens.map(\.display.display) ?? []) { link.tell(.release(id)) }
        guard let state else { return [:] }
        await restore(state)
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

    /// Call it when something changed, and after each request before its answer goes out: what the client was told holds after a crash.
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
        let running: Bool, reason: String?, human: Bool, generation: Int, layout: Int
        let journal: DesktopJournal, host: UUID?, active: Bool, known: Set<Int>?, adopted: Set<Int>, windows: Set<Int>, adapter: String
        let executable: DesktopPeerIdentity?, pid: pid_t?, attached: Bool, process: ProcessBirth?, children: [pid_t: ProcessBirth]
        let returned: [DesktopValue], rules: FocusRules
    }

    /// nil when the task has ended, or depends on this run of Offstage: a strict browser on its pipe, a reservation on its order.
    var saved: Saved? {
        guard endedAt == nil, reservation == nil, adapter != .chrome else { return nil }
        return Saved(id: id, owner: owner, task: task, screen: screen, display: display, borrowed: borrowed, scope: scope, follow: follow,
                     title: titleFilter, existing: existing, ttl: ttl, opened: opened, deadline: deadline, running: gate.phase == .running,
                     reason: gate.reason, human: gate.human, generation: gate.generation, layout: gate.layout, journal: journal, host: host,
                     active: active, known: known, adopted: adopted, windows: kept.union(targets.keys).union(suspended.keys), adapter: adapter.rawValue,
                     executable: executable, pid: scopePID ?? pendingPID, attached: app != nil, process: process, children: children,
                     returned: returned, rules: rules)
    }

    convenience init(_ saved: Saved, area: CGRect) {
        self.init(id: saved.id, name: saved.task, screen: saved.screen, display: saved.display, area: area, borrowed: saved.borrowed,
                  scope: saved.scope, follow: saved.follow, title: saved.title, existing: saved.existing, ttl: saved.ttl, opened: saved.opened,
                  now: mac.uptime, owner: saved.owner)
        gate = DesktopGate(generation: saved.generation, layout: saved.layout)
        // The client of a command only reports that it is there. An agent has to look at its windows again.
        if !saved.running || saved.scope != .run {
            gate.interrupt(.paused, reason: saved.running ? "RESTARTED" : saved.reason ?? "RESTARTED", byHuman: saved.human)
            if !saved.running { deadline = saved.deadline }
        }
        (journal, host, active, known, adopted, kept) = (saved.journal, saved.host, saved.active, saved.known, saved.adopted, saved.windows)
        (adapter, executable, children, returned, rules) = (DesktopAdapter(rawValue: saved.adapter) ?? .ordinary, saved.executable, saved.children, saved.returned, saved.rules)
        guard let pid = saved.pid, let birth = saved.process, ProcessBirth(pid) == birth else { return }
        process = birth
        if saved.attached { app = mac.app(pid) }
        if app == nil { pendingPID = pid }
    }
}

extension DesktopService {
    var saved: [DesktopSession.Saved] { sessions.values.compactMap(\.saved).sorted { $0.opened < $1.opened } }

    /// The tasks go on where they were. Their apps never stopped.
    func restore(_ tasks: [DesktopSession.Saved]) {
        for item in tasks where item.host == nil || tasks.contains(where: { $0.id == item.host }) {
            guard let (display, area) = try? recorder.managedDisplay(item.screen), display == item.display else { continue }
            let s = DesktopSession(item, area: area)
            sessions[s.id] = s
            guard let pid = s.scopePID ?? s.pendingPID else { continue }
            try? recorder.claimProcess(pid, owner: s.id)
            if s.app != nil { watchWindows(s, pid) }
        }
        watch()
        onChange?()
    }
}
