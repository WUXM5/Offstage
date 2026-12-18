import AppKit
import ApplicationServices
import OSLog

private let windowLog = Logger(subsystem: "Offstage", category: "DesktopWindows")
private struct ScannedWindow {
    let id: Int
    let element: AXUIElement
    let normal: Bool
}

/// Some AppKit versions publish the sharing badge as a separate AXDialog.
/// Its button can appear a few frames after the window itself.
enum SharingIndicator {
    case confirmed, pending, unrelated

    static func identify(frame: CGRect, targets: [CGRect], modal: Bool?, main: Bool?, focused: Bool?,
                         children: Int, sharingButton: Bool) -> Self {
        guard modal == false, main == false, focused == false, !frame.isEmpty,
              targets.contains(where: { target in
                  target.contains(frame) && frame.minY - target.minY <= frame.height &&
                      frame.minX - target.minX <= frame.height
              }) else { return .unrelated }
        if children == 0 { return .pending }
        return children == 1 && sharingButton ? .confirmed : .unrelated
    }
}

extension DesktopService {
    func connect(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        guard s.app == nil else { throw DesktopError("OCCUPIED") }
        let app: NSRunningApplication
        let selected: Int?
        let born: ProcessBirth
        var owned = false
        switch (s.scope, cmd.op) {
        case let (.borrow(number, pid, identity), "bind"):
            guard let live = NSRunningApplication(processIdentifier: pid), ProcessBirth(pid) == identity
            else { throw DesktopError("STALE_TARGET") }
            app = live
            born = identity
            selected = number
        case let (.peer(url), "attach"):
            if let id = s.reservation {
                guard let item = reservations[id], item.child == s.id else { throw DesktopError("RESERVATION_REVOKED") }
                try item.checkPeer(url.path)
            }
            let pid = pid_t(try cmd.args.int("pid", 1...Int(Int32.max)))
            guard !s.existing.contains(pid), let live = NSRunningApplication(processIdentifier: pid),
                  let b = ProcessBirth(pid), b.started >= s.opened.timeIntervalSince1970,
                  live.executableURL?.resolvingSymlinksInPath().path == url.path
            else { throw DesktopError("INSTANCE_MISMATCH") }
            app = live
            born = b
            selected = try cmd.args.int("window", 1...Int(UInt32.max))
        case let (.launch(url), "launch"):
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.activates = false
            config.addsToRecentItems = false
            let start = Date().timeIntervalSince1970
            let live = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            guard !s.existing.contains(live.processIdentifier), let b = ProcessBirth(live.processIdentifier),
                  b.started >= start, live.bundleURL?.resolvingSymlinksInPath().path == url.path
            else { throw DesktopError("INSTANCE_MISMATCH") }
            app = live
            born = b
            owned = true
            selected = nil
        default: throw DesktopError("INVALID_SCOPE")
        }
        let pid = app.processIdentifier
        try recorder.claimProcess(pid, owner: s.id)
        s.app = app
        s.process = born
        if owned {
            s.journal.launched = pid
            s.journal.birth = born
            try store.save(s.journal)
        }
        if owned {
            guard await waitUntil(4, { app.isFinishedLaunching || app.isTerminated }),
                  !app.isTerminated, ProcessBirth(pid) == born else { throw DesktopError("INSTANCE_MISMATCH") }
        }
        s.watch = WindowWatch(pid: pid) { [weak s] in s?.dirty = true }
        let until = now + 6
        repeat {
            try cmd.validate(now: Date().timeIntervalSince1970)
            try s.gate.check(cmd.generation)
            try await scan(s, selected: selected)
            if !s.targets.isEmpty { return }
            guard s.app != nil else { throw DesktopError("STALE_TARGET") }
            try await Task.sleep(for: .milliseconds(65))
        } while now < until
        throw DesktopError("STALE_TARGET")
    }

    func detach(_ s: DesktopSession) throws {
        guard s.scopePID != nil else { return }
        guard let pid = s.scopePID, s.app?.isTerminated == true || ProcessBirth(pid) != s.process
        else { throw DesktopError("STILL_RUNNING") }
        s.changeLayout()
        s.watch = nil
        s.targets.removeAll()
        s.journal.windows.removeAll()
        s.journal.launched = nil
        s.journal.birth = nil
        // Once the original process has exited no held event can reach it.
        s.journal.pendingRelease = false
        try store.save(s.journal)
        recorder.dropProcess(pid, owner: s.id)
        s.app = nil
        s.process = nil
        onChange?()
    }

    func scan(_ s: DesktopSession, selected: Int? = nil) async throws {
        guard !allocating, !s.scanning, s.gate.phase == .running, s.gate.external == nil, let app = s.app,
              let birth = s.process else { return }
        s.scanning = true
        s.dirty = false
        defer { s.scanning = false; s.lastScan = now }
        let pid = app.processIdentifier
        let epoch = s.gate.generation
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        var windows: [ScannedWindow]
        var visible: [Int: Windows.VisibleWindow]
        let deadline = now + 0.45
        while true {
            try s.gate.check(epoch)
            guard !app.isTerminated, birth == ProcessBirth(pid) else { try detach(s); return }
            guard !app.isActive else { throw DesktopError("ISOLATION_BREACH") }
            try s.displayCheck(recorder)
            guard let list = AX.value(root, kAXWindowsAttribute, as: [AXUIElement].self) else {
                if !s.targets.isEmpty { throw DesktopError("STALE_TARGET") }
                return
            }
            windows = list.compactMap { el in
                let id = Windows.id(of: el)
                guard id > 0, Windows.pid(of: el) == pid else { return nil }
                return ScannedWindow(id: id, element: el, normal: Windows.isNormal(el))
            }
            visible = Windows.visibleWindows()
            if try checkDialogs(windows, visible: visible, pid: pid, session: s, deadline: deadline) { break }
            // Keep input gated and repeat the entire census. Never admit an empty dialog on timeout.
            try await Task.sleep(for: .milliseconds(35))
        }
        let gated: Bool
        if case .peer = s.scope { gated = true } else { gated = false }
        var candidates: [(Int, AXUIElement)] = []
        for window in windows where window.normal {
            let id = window.id, el = window.element
            if let target = s.targets[id] {
                if gated, let rect = AX.frame(el), rect != target.frame, s.initialArea.contains(rect),
                   visible[id]?.frame == rect {
                    s.changeLayout()
                    target.frame = rect
                }
                try target.check(s.initialArea)
                continue
            }
            guard selected == id || (selected == nil && !gated && (s.follow || s.gate.pending != nil && s.targets.isEmpty))
                else { continue }
            if let filter = s.titleFilter, !AX.title(el).contains(filter) { continue }
            if !AX.isMinimized(el) && visible[id]?.pid != pid { continue }
            candidates.append((id, el))
        }
        for (id, target) in s.targets where !windows.contains(where: { $0.id == id }) {
            guard visible[id] == nil, Windows.id(of: target.element) != id else { throw DesktopError("STALE_TARGET") }
            s.changeLayout()
            s.targets[id] = nil
            onChange?()
        }
        if !s.follow && candidates.count > 1 { throw DesktopError("TARGET_AMBIGUOUS") }
        for (id, el) in candidates {
            try s.gate.check(epoch)
            guard !app.isActive, ProcessBirth(pid) == birth, Windows.id(of: el) == id,
                  AX.value(el, "AXFullScreen", as: Bool.self) != true,
                  let original = AX.frame(el), !original.isEmpty else { throw DesktopError("STALE_TARGET") }
            let area = s.initialArea
            let minimized = AX.isMinimized(el)
            var frame = original
            if !area.contains(original) || minimized {
                guard !gated, original.width <= area.width, original.height <= area.height,
                      AX.settable(el, kAXPositionAttribute) else { throw DesktopError("OUT_OF_SCOPE") }
                let cascade = CGFloat(s.targets.count % 5 * 24)
                frame.origin = CGPoint(x: floor(min(area.maxX - frame.width, area.midX - frame.width/2 + cascade)),
                                       y: floor(min(area.maxY - frame.height, area.midY - frame.height/2 + cascade)))
                if case .borrow = s.scope {
                    guard let display = s.topology.first(where: { $0.value.intersects(original) })?.key else {
                        throw DesktopError("OUT_OF_SCOPE")
                    }
                    s.journal.windows.append(ReturnPoint(pid: pid, birth: birth, window: id, original: original,
                        minimized: minimized, display: display, assigned: frame))
                    try store.save(s.journal)
                }
                if minimized { AX.set(el, kAXMinimizedAttribute, kCFBooleanFalse) }
                AX.arrange(el, from: original, to: frame, resizable: false)
            }
            // AppKit can report the final rect while WindowServer still animates
            // the border. Wait for consecutive exact matches, never widen the hit box.
            let limit = now + 2.5
            var stableSince: TimeInterval?
            while true {
                try s.gate.check(epoch)
                guard ProcessBirth(pid) == birth, Windows.id(of:el) == id, !app.isActive else {
                    throw DesktopError("STALE_TARGET")
                }
                if AX.frame(el) == frame, let cg = Windows.visibleWindows()[id], cg.pid == pid, cg.frame == frame {
                    if let start = stableSince {
                        if now - start >= 0.30 { break }
                    } else { stableSince = now }
                } else { stableSince = nil }
                guard now < limit else { throw DesktopError("PLACEMENT_FAILED") }
                try await Task.sleep(for:.milliseconds(45))
            }
            try s.displayCheck(recorder)
            let target = DesktopTarget(element: el, number: id, pid: pid, birth: birth,
                placement: original == frame ? "inside" : "moved", frame: frame)
            try target.check(area)
            s.changeLayout()
            s.targets[id] = target
            onChange?()
        }
        guard !s.journal.pendingRelease || s.device != nil else { throw DesktopError("RELEASE_UNKNOWN") }
    }

    private func checkDialogs(_ windows: [ScannedWindow], visible: [Int: Windows.VisibleWindow],
                              pid: pid_t, session s: DesktopSession, deadline: Double) throws -> Bool {
        var ready = true
        for window in windows {
            let id = window.id, el = window.element
            let modal = AX.value(el, kAXModalAttribute, as: Bool.self)
            let children = modal == true ? [] : AX.children(el)
            let cause: String
            if modal == true {
                cause = "AXModal"
            } else if children.contains(where: { AX.role($0) == kAXSheetRole }) {
                cause = "AXSheet"
            } else if !window.normal, let row = visible[id],
                      AX.value(el, kAXSubroleAttribute, as: String.self) == kAXDialogSubrole {
                if row.pid == pid, s.targets[id] == nil, AX.role(el) == kAXWindowRole {
                    let button = children.count == 1 && Windows.pid(of: children[0]) == pid &&
                        AX.role(children[0]) == kAXButtonRole && AX.title(children[0]) == "WindowSharingSessionButton"
                    let match = SharingIndicator.identify(frame: row.frame, targets: s.targets.values.map(\.frame),
                        modal: modal, main: AX.value(el, kAXMainAttribute), focused: AX.value(el, kAXFocusedAttribute),
                        children: children.count, sharingButton: button)
                    switch match {
                    case .confirmed: continue
                    case .pending where now < deadline:
                        ready = false
                        continue
                    default: break
                    }
                }
                cause = "AXDialog"
            } else { continue }

            // Structural diagnostics only. Titles, field values and session credentials stay private.
            let role = AX.role(el)
            let subrole = AX.value(el, kAXSubroleAttribute, as: String.self) ?? "unknown"
            let size = AX.frame(el).map { NSStringFromSize($0.size) } ?? "unknown"
            let modalState = modal.map(String.init) ?? "unknown"
            let capture = s.movieFile != nil ? "record" : s.stream != nil ? "subscribe" : "none"
            windowLog.error("""
                UNSAFE_DIALOG cause=\(cause, privacy: .public) pid=\(pid) window=\(id) \
                role=\(role, privacy: .public) subrole=\(subrole, privacy: .public) modal=\(modalState, privacy: .public) \
                visible=\(visible[id] != nil) bound=\(s.targets[id] != nil) size=\(size, privacy: .public) \
                feed=\(capture, privacy: .public)
                """)
            throw DesktopError("UNSAFE_DIALOG")
        }
        return ready
    }

    private func restore(_ item: ReturnPoint) async throws {
        guard ProcessBirth(item.pid) == item.birth else { return }
        guard let el = try? Windows.find(WindowQuery(id: item.window)), Windows.pid(of: el) == item.pid,
              let current = AX.frame(el), current == item.assigned || current == item.original,
              let display = item.display, CGDisplayIsActive(display) != 0, CGDisplayBounds(display).intersects(item.original)
        else { throw DesktopError("RESTORE_UNCONFIRMED") }
        AX.arrange(el, from: current, to: item.original, resizable: false)
        if item.minimized { AX.set(el, kAXMinimizedAttribute, kCFBooleanTrue) }
        guard await waitUntil(1.5, { AX.frame(el) == item.original && AX.isMinimized(el) == item.minimized })
        else { throw DesktopError("RESTORE_UNCONFIRMED") }
    }

    func close(_ s: DesktopSession) async throws -> DesktopFields {
        if s.endedAt != nil { return ["closed": true] }
        if allocating {
            guard await waitUntil(6, { !self.allocating }) else { throw DesktopError("OCCUPIED") }
        }
        guard s.gate.phase != .closing && s.endedAt == nil else { throw DesktopError("OCCUPIED") }
        if s.gate.pending != nil || s.gate.external != nil || s.scanning {
            interrupt(s, reason: "STOPPING", human: true)
            guard await waitUntil(2, { s.gate.pending == nil && s.gate.external == nil && !s.scanning }),
                  s.gate.phase == .paused else { throw DesktopError("WAIT_FOR_QUIESCENCE") }
        }
        let clean = s.gate.phase == .retiring && s.interruptions == 0
        s.gate.interrupt(.closing, reason: "STOPPING")
        s.changeLayout()
        s.watch = nil
        var result: DesktopFields = [:]
        do {
            try store.save(s.journal)
            if s.finishingFeed != nil { result = try await finishFeed(s) }
            if let pid = s.scopePID, let app = s.app, ProcessBirth(pid) == s.process {
                switch s.scope {
                case .launch:
                    _ = app.terminate()
                    guard await waitUntil(3, { app.isTerminated || ProcessBirth(pid) != s.process })
                    else { throw DesktopError("APP_STILL_OPEN") }
                    s.journal.launched = nil
                    s.journal.birth = nil
                case .peer: throw DesktopError("STILL_RUNNING")
                case .borrow: break
                }
            }
            if s.app != nil && (s.app?.isTerminated == true || s.scopePID.flatMap(ProcessBirth.init) != s.process) { try detach(s) }
            for item in s.journal.windows { try await restore(item) }
            s.journal.windows.removeAll()
            try store.save(s.journal)
            guard !s.journal.pendingRelease else { throw DesktopError("RELEASE_UNKNOWN") }
            if let id = s.reservation {
                guard let item = reservations[id] else { throw DesktopError("RESERVATION_REVOKED") }
                try item.finish(s.id, clean: clean, now: now)
                result["reusable"] = .bool(clean)
            } else {
                try await recorder.returnDesktop(s.screen, owner: s.id, borrowed: s.borrowed)
            }
            if let pid = s.scopePID { recorder.dropProcess(pid, owner: s.id) }
            result["displayParked"] = .bool(recorder.parkedDisplays.contains(s.screen))
            s.app = nil
            s.targets.removeAll()
            s.gate.interrupt(.closed, reason: "CLOSED")
            s.endedAt = now
            result["closed"] = true
            onChange?()
            return result
        } catch {
            let reason = Self.failure(error).code
            s.gate.interrupt(.attention, reason: reason)
            s.journal.reason = reason
            try store.save(s.journal)
            onChange?()
            throw DesktopError("CLEANUP_PENDING")
        }
    }

    func recover(_ cmd: DesktopRequest) async throws -> DesktopFields {
        guard let id = cmd.session.flatMap(UUID.init(uuidString:)), sessions[id] == nil,
              var entry = try store.load().first(where: { $0.session == id }) else { throw DesktopError("NO_RECOVERY") }
        try cmd.validate(now: Date().timeIntervalSince1970)
        if let pid = entry.launched, ProcessBirth(pid) == entry.birth { throw DesktopError("APP_STILL_OPEN") }
        entry.launched = nil
        entry.birth = nil
        for item in entry.windows {
            try recorder.claimProcess(item.pid, owner: id)
            defer { recorder.dropProcess(item.pid, owner: id) }
            try await restore(item)
        }
        entry.windows.removeAll()
        var result: DesktopFields = ["restored": true, "unconfirmedRelease": .bool(entry.pendingRelease)]
        if let file = entry.recording { result["unconfirmedRecording"] = .string(file) }
        if try cmd.args.flag("acknowledge") {
            entry.pendingRelease = false
            entry.recording = nil
        }
        try store.save(entry)
        result["pending"] = .bool(entry.hasWork)
        return result
    }
}
