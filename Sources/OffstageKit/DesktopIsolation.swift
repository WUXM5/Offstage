import AppKit

extension DesktopSession {
    func noteActivation(_ pid: pid_t, type: String = "activation") {
        incident = ["type": .string(type), "pid": .int(pid),
                    "helper": .bool(pid != (scopePID ?? pendingPID ?? pid))]
        incident?["application"] = mac.app(pid)?.localizedName.map(DesktopValue.string)
    }

    var dedicated: Bool {
        switch scope {
        case .peer, .run: true
        case .borrow, .launch: adapter != .ordinary
        }
    }

    /// Offstage or a cooperating launcher started the app for this task.
    var owned: Bool {
        if case .borrow = scope { return false }
        return true
    }

    /// A helper may revoke control, but ancestry alone can never grant it
    /// input or capture. Pin both ends to their birth times across PID reuse.
    func ownsHelper(_ candidate: pid_t) -> Bool {
        guard dedicated, let root = scopePID ?? pendingPID, candidate != root else { return false }
        if let known = children[candidate] {
            if ProcessBirth(candidate) == known { return true }
            children[candidate] = nil
        }
        guard let birth = process ?? ProcessBirth(root), let other = ProcessBirth(candidate),
              other.started >= birth.started else { return false }
        var pid = candidate
        var seen = Set<pid_t>()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        while pid > 1, seen.insert(pid).inserted {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), let parent = pid_t(exactly: info.pbi_ppid) else { break }
            if parent == root || children[parent].map({ ProcessBirth(parent) == $0 }) == true {
                guard ProcessBirth(root) == birth, ProcessBirth(candidate) == other else { return false }
                children[candidate] = other
                return true
            }
            pid = parent
        }
        return false
    }

    /// Check *all* visible windows of dedicated peers, even without follow,
    /// including panels that a window-only AX query may omit. Borrowed
    /// windows do not give us ownership of the user's other documents.
    func checkBoundary(_ snapshot: [Int: Windows.VisibleWindow]? = nil) throws {
        guard owned, let pid = scopePID ?? pendingPID, let identity = process else { return }
        guard ProcessBirth(pid) == identity else { return } // detach handles a normal exit
        guard let rows = snapshot ?? Windows.visibleWindowSnapshot(includingPanels: true)
        else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        let helpers = Set(rows.values.map(\.pid)).filter { $0 != pid && ownsHelper($0) }
        let escaped = gather(rows) { $0 == pid || helpers.contains($0) }
        guard dedicated else { return }
        if let (id, row) = escaped {
            let fits = row.frame.width <= reach.width && row.frame.height <= reach.height
            incident = ["type": fits ? "windowOutsideArea" : "windowTooLarge", "window": .int(id), "pid": .int(row.pid),
                        "helper": .bool(row.pid != pid), "frame": row.frame.desktopValue,
                        "physical": .bool(isPhysical(row.frame))]
            throw DesktopError("WINDOW_ESCAPED")
        }
        if let front = FrontProcess.current ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
           front == pid || helpers.contains(front) || ownsHelper(front) {
            noteActivation(front)
            throw DesktopError("ISOLATION_BREACH")
        }
        if let key = FrontProcess.keyboard, key == pid || helpers.contains(key) || ownsHelper(key) {
            noteActivation(key, type: "keyboard")
            throw DesktopError("ISOLATION_BREACH")
        }
    }

    /// Move the task's windows that opened elsewhere onto its display. Returns
    /// one that stayed outside.
    @discardableResult
    func gather(_ rows: [Int: Windows.VisibleWindow], owns: (pid_t) -> Bool) -> (Int, Windows.VisibleWindow)? {
        let now = mac.uptime, spread = spread(rows)
        func find(_ id: Int, of pid: pid_t) -> AXUIElement? {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            return AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self)?.first { Windows.id(of: $0) == id }
        }
        var outside = Set<Int>()
        var escaped: (Int, Windows.VisibleWindow)?
        for (id, row) in rows where !holds(row.frame, layer: row.layer) && owns(row.pid) {
            let dialog = Windows.content(of: id, row)
            // Only its shadow reaches past the edge.
            if let dialog, reach.contains(dialog.frame) { continue }
            // WindowServer shows it elsewhere for the moment. Its app knows where it belongs.
            if spread, find(dialog?.id ?? id, of: row.pid).flatMap(AX.frame).map(reach.contains) != false { continue }
            outside.insert(id)
            // An ordinary launch places its own windows during a scan.
            if !dedicated && scanning { continue }
            if !strays.admit(id, at: row.frame, now: now) { escaped = (id, row) }
            guard strays.shouldMove(id, now: now) else { continue }
            // A window can be on screen a moment before Accessibility lists it.
            guard let window = find(dialog?.id ?? id, of: row.pid) else { continue }
            // WindowServer reports a scaled frame while a window animates in.
            guard let frame = AX.frame(window), !reach.contains(frame) else { continue }
            strays.moved(id, now: now)
            bring(window, from: frame, to: targets[id]?.frame)
        }
        for item in strays.settle(outside: outside, visible: Set(rows.keys), now: now) where isPhysical(item.from) {
            returned.append(.object(["window": .int(item.window), "from": item.from.desktopValue,
                                     "elapsedMs": .int(Int(item.elapsed * 1000))]))
            if returned.count > 20 { returned.removeFirst() }
        }
        return escaped
    }

    /// Accessibility announces a new window before most apps draw it, and a move about when WindowServer shows it (26.6.2, 27.2).
    func receive(_ notice: WindowWatch.Notice) {
        guard owned, dedicated || !scanning else { return }
        func outside(_ window: AXUIElement, as role: String? = nil) -> CGRect? {
            AXUIElementSetMessagingTimeout(window, 0.25)
            guard let seen = AX.look(window), !seen.minimized, role == nil || role == seen.role else { return nil }
            return seen.frame.isEmpty || reach.contains(seen.frame) ? nil : seen.frame
        }
        switch notice {
        case .opened(let window):
            if let frame = outside(window) { bring(window, from: frame) }
        case .moved(let window):
            // The agent or the user is dragging it. Apps also announce moves of other things than windows.
            guard device?.pressed != true, let frame = outside(window, as: kAXWindowRole) else { return }
            // An app that insists would move it again at once, and so on without end. The next look has a limit for that.
            let id = Windows.id(of: window), now = mac.uptime
            guard now - recalled[id, default: -.infinity] > 1 else { return }
            recalled = recalled.filter { now - $0.value <= 1 }
            recalled[id] = now
            bring(window, from: frame, to: targets[id]?.frame)
        case .other: break
        }
    }

    /// WindowServer opens a new window on the task's display. When it has no title bar its app never hears of that, and then opens its
    /// menus and takes its pictures where it believes the window is. Setting the position it has now tells the app (26.6.2, 27.2).
    func inform(_ rows: [Int: Windows.VisibleWindow], owns: (pid_t) -> Bool) {
        informed.formIntersection(rows.keys)
        unchecked = unchecked.filter { rows[$0.key] != nil }
        for (id, row) in rows where row.layer == 0 && !informed.contains(id) && reach.contains(row.frame) && owns(row.pid) {
            let last = unchecked[id], looks = (last?.looks ?? 0) + 1, silent = last?.silent ?? 0
            unchecked[id] = (row.frame, looks, silent)
            // It is still opening or on the move.
            guard last?.frame == row.frame else { continue }
            // Its app may never answer.
            guard silent < 10 || looks % 30 == 0 else { continue }
            let app = AXUIElementCreateApplication(row.pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            guard let windows = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self) else {
                unchecked[id]?.silent += 1
                continue
            }
            let window = windows.first { Windows.id(of: $0) == id }, frame = window.flatMap(AX.frame)
            // Accessibility can list it later than WindowServer shows it. Some it never lists.
            guard frame?.size == row.frame.size || looks >= 10 else { continue }
            unchecked[id] = nil
            informed.insert(id)
            guard let window, let frame, frame.size == row.frame.size, frame.origin != row.frame.origin else { continue }
            var origin = row.frame.origin
            AX.set(window, kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)!)
        }
    }

    /// The program that belongs to the task while its process is unknown.
    var program: URL? {
        guard scopePID == nil, pendingPID == nil else { return nil }
        switch scope {
        case .borrow, .run: return nil
        case .peer(let url): return url
        case .launch(let url): return launching ? Bundle(url: url)?.executableURL?.resolvingSymlinksInPath() : nil
        }
    }

    /// New windows of this process open on the task's display from the start.
    /// WindowServer ignores a process that has not connected yet, so repeat it
    /// for a while.
    /// Until the process is through with `NSApplication.init`, WindowServer answers by keeping one of its ports for good, also
    /// after it quit. A night of tests left 305,832 of them, and macOS ended the login session (26.7.1, 0.10.4). Any fixed time is too
    /// short on a busy Mac (0.10.6). The last thing `init` does is to start a thread with a name of its own, and the first window needs
    /// three times as much work again (26.6.2).
    func confine(_ pid: pid_t) {
        let now = mac.uptime
        guard let since = confined[pid] else {
            confined[pid] = now
            return mac.assignSoon(pid, to: display)
        }
        if now - since < 5, now - since >= Self.assignableWithin || mac.assignable(pid) { Windows.assign(pid, to: display) }
    }
    /// A program without AppKit never gets that thread.
    nonisolated static let assignableWithin: TimeInterval = 1

    /// The same place on the task's display as on the screen it is on.
    private func destination(for frame: CGRect) -> CGRect {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let screen = VirtualScreen.origins().keys.map { CGDisplayBounds($0) }.first { $0.contains(center) }
        return StrayWindows.destination(for: frame, on: screen, in: initialArea)
    }

    /// Take a new window of a borrowed app along. Returns where it goes when the task ends.
    fileprivate func adopt(_ window: AXUIElement, _ number: Int, at frame: CGRect, pid: pid_t, birth: ProcessBirth) -> ReturnPoint? {
        var from = topology.first { $0.value.contains(CGPoint(x: frame.midX, y: frame.midY)) }?.key, original = frame, assigned = frame
        if from != nil {
            assigned = destination(for: frame)
            guard AX.settable(window, kAXPositionAttribute), assigned.size == frame.size || AX.settable(window, kAXSizeAttribute) else { return nil }
        } else {
            // It opened next to the borrowed window. Its place is on the screen that one came from, below the menu bar.
            guard reach.contains(frame), let home = journal.windows.first?.display, let screen = topology[home] else { return nil }
            from = home
            original = StrayWindows.destination(for: frame, on: reach, in: CGRect(x: screen.minX, y: screen.minY + 40, width: screen.width, height: screen.height - 40))
            original.size = frame.size
        }
        return ReturnPoint(pid: pid, birth: birth, window: number, original: original, minimized: false, display: from, assigned: assigned, adopted: true)
    }

    private func bring(_ window: AXUIElement, from frame: CGRect, to place: CGRect? = nil) {
        let target = place ?? destination(for: frame)
        // The user sees the window until this arrives, so ask nothing more.
        guard target.size != frame.size else { return AX.move(window, to: target.origin) }
        AX.arrange(window, from: frame, to: target, resizable: AX.settable(window, kAXSizeAttribute))
    }

    func holds(_ frame: CGRect, layer: Int) -> Bool {
        StrayWindows.isHome(frame, layer: layer, in: reach, physical: Array(topology.values))
    }

    private func isPhysical(_ frame: CGRect) -> Bool { topology.values.contains { $0.intersects(frame) } }

    /// Displays changed. Stay with this one unless it went away.
    func follow(_ recorder: Recorder) throws {
        guard let d = try? recorder.managedDisplay(screen), d.id == display, isConnected(display),
              CGDisplayIsMain(display) == 0, CGDisplayIsInMirrorSet(display) == 0,
              CGDisplayBounds(display).contains(d.area) else { throw DesktopError("DISPLAY_CHANGED") }
        anchor(d.area)
        strays.restart()
        confined.removeAll()
    }

    /// Discard every capability that referred to the old visible surface.
    /// A returning window receives a new reference, even with the same CG ID.
    func suspend(_ target: DesktopTarget, explicit: Bool) throws {
        guard dedicated, targets[target.number] === target else { throw DesktopError("INVALID_SCOPE") }
        changeLayout()
        targets[target.number] = nil
        retiredRefs.insert(target.ref)
        suspended[target.number] = target
        if explicit { explicitRebind.insert(target.number) }
        guard !journal.pendingRelease else { throw DesktopError("RELEASE_UNKNOWN") }
    }

    func discardBindings() {
        targets.removeAll()
        suspended.removeAll()
        explicitRebind.removeAll()
        children.removeAll()
    }

    var hasVisibleHelpers: Bool {
        guard !children.isEmpty else { return false }
        guard let rows = Windows.visibleWindowSnapshot(includingPanels: true) else { return true }
        return rows.values.contains { row in
            guard let identity = children[row.pid] else { return false }
            return ProcessBirth(row.pid) == identity
        }
    }

    func needsDisplay(_ recorder: Recorder) -> Bool {
        guard endedAt == nil, dedicated else { return false }
        if let pid = scopePID ?? pendingPID, let process, ProcessBirth(pid) == process { return true }
        return hasVisibleHelpers || gate.pending != nil || gate.external != nil || !displayVacant(recorder)
    }

    /// Do not unplug a display from underneath an unbound window. This
    /// includes a launcher that has not called attach yet.
    func displayVacant(_ recorder: Recorder) -> Bool {
        guard isConnected(display) else { return true }
        guard let rows = Windows.visibleWindowSnapshot() else { return false }
        return recorder.isClear(CGDisplayBounds(display), in: rows)
    }
}

extension DesktopService {
    /// An external action holds the delivery gate, so its AX scan is delayed.
    /// Revoke disappearing surfaces immediately, including during that gap.
    func inspectWindows(_ s: DesktopSession, _ snapshot: [Int: Windows.VisibleWindow]? = nil) throws {
        guard s.owned, let pid = s.scopePID ?? s.pendingPID, s.process == ProcessBirth(pid) else { return }
        guard let rows = snapshot ?? Windows.visibleWindowSnapshot(includingPanels: true) else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        try s.checkBoundary(rows)
        guard s.dedicated, s.gate.phase == .running, s.gate.pending == nil, !s.scanning else { return }
        let missing = s.targets.values.filter { Windows.shown($0.number, as: $0.surface, in: rows) == nil }
        if !missing.isEmpty, !s.spread(rows) {
            for target in missing { try s.suspend(target, explicit: false) }
            try store.save(s.journal)
            onChange?()
        }
    }

    /// Until attach, only the program and its start time are known. Another
    /// waiting task with the same program could own the process just as well.
    private func newcomers(_ s: DesktopSession) -> ((pid_t) -> Bool)? {
        if case .run = s.scope { return s.runs }
        guard let program = s.program else { return nil }
        let others = sessions.values.filter { $0.endedAt == nil && $0 !== s }
        guard !others.contains(where: { $0.program == program }) else { return nil }
        var rules = FocusRules()
        rules.programs = [.init(path: program.path, since: s.opened.timeIntervalSince1970)]
        return { pid in
            !s.existing.contains(pid) && rules.holds(pid) &&
                !others.contains { $0.scopePID == pid || $0.pendingPID == pid || $0.children[pid] != nil || $0.runs(pid) }
        }
    }

    /// Keep every process of the task on its display, as early as possible. Returns those of a run.
    @discardableResult func confine(_ s: DesktopSession) -> [pid_t] {
        guard s.owned else { return [] }
        if let pid = s.scopePID ?? s.pendingPID {
            // Its number is known before it registers when Offstage started it. If it quit first, an app of the user can get that number.
            if s.confined[pid] != nil || mac.apps.contains(where: { $0.processIdentifier == pid }) && ProcessBirth(pid) == s.process { s.confine(pid) }
            for child in s.children.keys { s.confine(child) }
        } else if let mine = newcomers(s) {
            let apps = mac.apps.map(\.processIdentifier).filter(mine)
            // A long run gets the numbers of processes that quit again.
            s.confined = s.confined.filter { apps.contains($0.key) }
            for pid in apps { s.confine(pid) }
            return apps
        }
        return []
    }

    /// A window that an app of a run moves to the user's screen, or opens there late, comes back sooner than with the next look.
    func listen(_ s: DesktopSession, to apps: [pid_t]) {
        guard case .run = s.scope else { return }
        s.watches = s.watches.filter { apps.contains($0.key) }
        s.asked = s.asked.filter { apps.contains($0.key) }
        for pid in apps where s.watches[pid] == nil && !s.asking.contains(pid) {
            // Some never answer. Ask them less often the longer that lasts, up to every 5 s.
            if let last = s.asked[pid], now - last < min((now - (s.confined[pid] ?? now)) / 4, 5) { continue }
            s.asked[pid] = now
            s.asking.insert(pid)
            Task { [weak self, weak s] in
                // It is still starting, or busy. Waiting for it on the main thread held up every other task, and their windows stayed
                // on the user's screen for up to 0.7 s (26.6.2, with slow programs that start all the time).
                let ready = await mac.isReady(pid)
                s?.asking.remove(pid)
                guard ready, let s, s.endedAt == nil, s.watches[pid] == nil, s.runs(pid) else { return }
                let watch = WindowWatch(pid: pid) { [weak self, weak s] notice in
                    guard let self, let s, !displaysMoving, s.gate.phase == .running else { return }
                    s.receive(notice)
                }
                if watch.listening { s.watches[pid] = watch }
            }
        }
    }

    /// How long after the agent's input a new window of a borrowed app still counts as its doing.
    static let aftermath: TimeInterval = 3

    /// A window that a borrowed app opens in answer to the agent belongs to the task and comes to its display.
    /// What the app opens for the user stays where it is.
    func adopt(_ s: DesktopSession, _ rows: [Int: Windows.VisibleWindow]) throws {
        guard case let .borrow(_, pid, birth) = s.scope, s.app != nil else { return }
        let mine = rows.filter { $0.value.pid == pid }
        guard let known = s.known else { s.known = Set(mine.keys); return }
        guard s.follow, s.gate.phase == .running, now - s.lastInput < Self.aftermath, !FrontProcess.holdsFront(pid) else {
            s.known = known.union(mine.keys)
            return
        }
        let fresh = mine.filter { !known.contains($0.key) && $0.value.layer == 0 && !SharingIndicator.fits($0.value.frame.size) }
        guard !fresh.isEmpty else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        // Sheets and popovers are not in this list. They move with their window.
        let windows = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self) ?? []
        for (id, row) in fresh {
            let number = Windows.content(of: id, row)?.id ?? id
            guard let window = windows.first(where: { Windows.id(of: $0) == number }), let frame = AX.frame(window), !AX.isMinimized(window) else { continue }
            s.known?.formUnion([id, number])
            guard let item = s.adopt(window, number, at: frame, pid: pid, birth: birth) else { continue }
            s.journal.windows.append(item)
            try store.save(s.journal)
            s.adopted.insert(number)
            s.dirty = true
            AX.arrange(window, from: frame, to: item.assigned, resizable: item.assigned.size != frame.size)
        }
    }

    /// `offstage run --active`. The app whose window is in front on the display takes itself for the active one,
    /// as it would on a Mac of its own. The user keeps the front and the keyboard.
    func activateFront(_ s: DesktopSession) {
        guard s.active, focus.state == "active", let front = Windows.front(in: s.reach, unless: s.activatedWindow, where: s.runs) else { return }
        guard front.id != s.activatedWindow else { return }
        if let old = s.activatedPID, old != front.pid, let window = s.activatedWindow { _ = FrontProcess.tell(old, active: false, window: window) }
        guard FrontProcess.tell(front.pid, active: true, window: front.id) else { return }
        (s.activatedWindow, s.activatedPID) = (front.id, front.pid)
    }

    func inform(_ s: DesktopSession, _ rows: [Int: Windows.VisibleWindow]) {
        guard s.owned else { return }
        if let pid = s.scopePID ?? s.pendingPID { s.inform(rows) { $0 == pid || s.ownsHelper($0) } }
        else if let mine = newcomers(s) { s.inform(rows, owns: mine) }
    }

    func gatherEarly(_ s: DesktopSession, _ rows: [Int: Windows.VisibleWindow]) {
        guard let mine = newcomers(s) else { return }
        s.gather(rows.filter { row in s.topology.values.contains { $0.intersects(row.value.frame) } }, owns: mine)
    }

    func validateConnection(_ cmd: DesktopRequest, _ s: DesktopSession) throws {
        try cmd.validate(now: Date().timeIntervalSince1970)
        try s.gate.check(cmd.generation)
        guard now < s.deadline, !displaysMoving else { throw DesktopError("CONTROL_REVOKED") }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw DesktopError("PERMISSION_REQUIRED") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
    }

    func rebind(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        let number = try cmd.args.int("window", 1...Int(UInt32.max))
        let previous = cmd.args["previous"] == nil ? number : try cmd.args.int("previous", 1...Int(UInt32.max))
        guard s.dedicated, let target = s.suspended[previous], s.targets[number] == nil,
              let pid = s.scopePID, target.pid == pid, ProcessBirth(pid) == target.birth,
              s.process == target.birth, !FrontProcess.holdsFront(pid) else { throw DesktopError("WINDOW_UNAVAILABLE") }
        guard let rows = Windows.visibleWindowSnapshot(includingPanels: true) else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        try s.checkBoundary(rows)
        guard rows[number]?.pid == pid, previous == number || rows[previous] == nil else { throw DesktopError("WINDOW_UNAVAILABLE") }
        try await scan(s, selected: number)
        try validateConnection(cmd, s)
        guard s.targets[number] != nil else { throw DesktopError("WINDOW_UNAVAILABLE") }
        s.suspended[previous] = nil
        s.explicitRebind.remove(previous)
    }
}
