import AppKit

extension DesktopSession {
    func noteActivation(_ pid: pid_t, type: String = "activation") {
        incident = ["type": .string(type), "pid": .int(pid),
                    "helper": .bool(pid != (scopePID ?? pendingPID ?? pid))]
    }

    var dedicated: Bool {
        if case .peer = scope { return true }
        return adapter != .ordinary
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
        guard dedicated, let pid = scopePID ?? pendingPID, let identity = process else { return }
        guard ProcessBirth(pid) == identity else { return } // detach handles a normal exit
        guard let rows = snapshot ?? Windows.visibleWindowSnapshot(includingPanels: true)
        else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        var helpers = Set<pid_t>()
        var unrelated = Set<pid_t>()
        for (id, row) in rows {
            if row.pid != pid {
                if unrelated.contains(row.pid) { continue }
                guard helpers.contains(row.pid) || ownsHelper(row.pid) else {
                    unrelated.insert(row.pid)
                    continue
                }
                helpers.insert(row.pid)
            }
            guard initialArea.contains(row.frame) else {
                incident = ["type": "windowOutsideArea", "window": .int(id), "pid": .int(row.pid),
                            "helper": .bool(row.pid != pid), "frame": row.frame.desktopValue,
                            "physical": .bool(topology.values.contains(where: { $0.intersects(row.frame) }))]
                throw DesktopError("WINDOW_ESCAPED")
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           front == pid || helpers.contains(front) || ownsHelper(front) {
            noteActivation(front)
            throw DesktopError("ISOLATION_BREACH")
        }
        if let key = FrontProcess.keyboard, key == pid || helpers.contains(key) || ownsHelper(key) {
            noteActivation(key, type: "keyboard")
            throw DesktopError("ISOLATION_BREACH")
        }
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

    var needsDisplay: Bool {
        guard endedAt == nil, dedicated else { return false }
        if let pid = scopePID ?? pendingPID, let process, ProcessBirth(pid) == process { return true }
        return hasVisibleHelpers || gate.pending != nil || gate.external != nil || !displayVacant
    }

    /// Do not unplug a display from underneath an unbound window. This
    /// includes a launcher that has not called attach yet.
    var displayVacant: Bool {
        guard CGDisplayIsActive(display) != 0 else { return true }
        guard let rows = Windows.visibleWindowSnapshot() else { return false }
        let bounds = CGDisplayBounds(display)
        return !rows.values.contains { bounds.intersects($0.frame) }
    }
}

extension DesktopService {
    /// An external action holds the delivery gate, so its AX scan is delayed.
    /// Revoke disappearing surfaces immediately, including during that gap.
    func inspectWindows(_ s: DesktopSession) throws {
        guard s.dedicated, let pid = s.scopePID ?? s.pendingPID, s.process == ProcessBirth(pid) else { return }
        guard let rows = Windows.visibleWindowSnapshot(includingPanels: true) else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        try s.checkBoundary(rows)
        guard s.gate.phase == .running, s.gate.pending == nil, !s.scanning else { return }
        let missing = s.targets.values.filter { rows[$0.number] == nil }
        if !missing.isEmpty {
            for target in missing { try s.suspend(target, explicit: false) }
            try store.save(s.journal)
            onChange?()
        }
    }

    func validateConnection(_ cmd: DesktopRequest, _ s: DesktopSession) throws {
        try cmd.validate(now: Date().timeIntervalSince1970)
        try s.gate.check(cmd.generation)
        guard now < s.deadline, !allocating else { throw DesktopError("CONTROL_REVOKED") }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw DesktopError("PERMISSION_REQUIRED") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
    }

    func rebind(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        let number = try cmd.args.int("window", 1...Int(UInt32.max))
        let previous = cmd.args["previous"] == nil ? number : try cmd.args.int("previous", 1...Int(UInt32.max))
        guard s.dedicated, let target = s.suspended[previous], s.targets[number] == nil,
              let pid = s.scopePID, target.pid == pid, ProcessBirth(pid) == target.birth,
              s.process == target.birth, s.app?.isActive == false else { throw DesktopError("WINDOW_UNAVAILABLE") }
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
