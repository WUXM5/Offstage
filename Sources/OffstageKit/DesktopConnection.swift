import AppKit

extension DesktopService {
    /// Only registration, initialization and visibility are transient. An
    /// existing process, wrong executable or changed birth is a hard refusal.
    func readyPeer(_ cmd: DesktopRequest, _ s: DesktopSession, url: URL) async throws -> (NSRunningApplication, ProcessBirth, Int) {
        let pid = pid_t(try cmd.args.int("pid", 1...Int(Int32.max)))
        let number = try cmd.args.int("window", 1...Int(UInt32.max))
        let wait = cmd.args["wait"] == nil ? 4000 : try cmd.args.int("wait", 0...15000)
        let start = now, limit = start + TimeInterval(wait) / 1000
        var stage = "identity"
        var attempts = 0
        defer {
            s.attachment = ["stage": .string(stage), "attempts": .int(attempts), "waitedMs": .int(Int((now - start) * 1000))]
        }
        if let pending = s.pendingPID {
            stage = "pendingPeer"
            if ProcessBirth(pending) != s.process { try detach(s) }
            else if pending != pid { throw DesktopError("OCCUPIED") }
        }
        if let id = s.reservation {
            stage = "reservation"
            guard let item = reservations[id], item.child == s.id else { throw DesktopError("RESERVATION_REVOKED") }
            guard item.targets.contains(where: { $0.app == nil && $0.peer == s.executable })
            else { throw DesktopError("INSTANCE_MISMATCH") }
        }
        stage = "preexisting"
        guard !s.existing.contains(pid) else { throw DesktopError("INSTANCE_MISMATCH") }
        stage = "birth"
        guard let born = ProcessBirth(pid), born.started >= s.opened.timeIntervalSince1970 else { throw DesktopError("INSTANCE_MISMATCH") }
        stage = "executableChanged"
        guard try DesktopPeerIdentity(url) == s.executable else { throw DesktopError("INSTANCE_MISMATCH") }
        var path = [CChar](repeating: 0, count: 4096)
        stage = "executable"
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path == url.path,
              ProcessBirth(pid) == born else { throw DesktopError("INSTANCE_MISMATCH") }
        // A late window still needs its display after a readiness timeout.
        // Pin the process before the first await, without granting a target.
        try recorder.claimProcess(pid, owner: s.id)
        s.pendingPID = pid
        s.process = born
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.18)
        repeat {
            attempts += 1
            stage = "processExited"
            guard ProcessBirth(pid) == born else { throw DesktopError("INSTANCE_MISMATCH") }
            stage = "activation"
            // Say so once. After `resume` it may be attached, as long as it stays in the background.
            if s.activated.remove(born) != nil {
                s.noteActivation(pid)
                throw DesktopError("ISOLATION_BREACH")
            }
            stage = "isolation"
            try validateConnection(cmd, s)
            stage = "registration"
            if let app = mac.app(pid), !app.isTerminated,
               let file = app.executableURL?.resolvingSymlinksInPath() {
                stage = "executable"
                guard file.path == url.path else { throw DesktopError("INSTANCE_MISMATCH") }
                stage = "activation"
                guard !FrontProcess.holdsFront(pid) else { throw DesktopError("ISOLATION_BREACH") }
                stage = "launching"
                if app.isFinishedLaunching {
                    stage = "windowVisible"
                    if let row = Windows.visibleWindows()[number] {
                        stage = "windowOwner"
                        guard row.pid == pid else { throw DesktopError("INSTANCE_MISMATCH") }
                        stage = "accessibility"
                        if let windows = AX.value(root, kAXWindowsAttribute, as: [AXUIElement].self),
                           windows.contains(where: { Windows.pid(of: $0) == pid && Windows.id(of: $0) == number }) {
                            stage = "revalidate"
                            try validateConnection(cmd, s)
                            guard ProcessBirth(pid) == born, try DesktopPeerIdentity(url) == s.executable else { throw DesktopError("INSTANCE_MISMATCH") }
                            stage = "ready"
                            return (app, born, number)
                        }
                    }
                }
            }
            guard now < limit else { throw DesktopError("INSTANCE_NOT_READY") }
            try await Task.sleep(for: .milliseconds(50))
        } while true
    }

    func launchApp(_ cmd: DesktopRequest, _ s: DesktopSession, url: URL) async throws -> (NSRunningApplication, ProcessBirth) {
        let arguments = try cmd.args.strings("arg")
        let mark = s.host.map { [RunMark.variable: $0.uuidString] } ?? [:]
        let environment = try cmd.args.strings("env").reduce(into: mark) { out, item in
            guard let at = item.firstIndex(of: "="), at != item.startIndex else { throw DesktopError("INVALID_ARGUMENT") }
            out[String(item[..<at])] = String(item[item.index(after: at)...])
        }
        // A strict launch depends on arguments of its own.
        guard s.adapter == .ordinary ? cmd.args.keys.allSatisfy({ ["arg", "env"].contains($0) }) : arguments.isEmpty && cmd.args["env"] == nil,
              cmd.args.isEmpty || s.adapter != .hidden else { throw DesktopError("INVALID_ARGUMENT") }
        if s.adapter != .ordinary {
            guard DesktopAdapter.supported(url) == s.adapter, let pinned = s.executable,
                  try DesktopPeerIdentity(pinned.url) == pinned else { throw DesktopError("INSTANCE_MISMATCH") }
            guard s.adapter.available(url) else { throw DesktopError("OCCUPIED") }
        }
        try validateConnection(cmd, s)
        s.launching = true
        defer { s.launching = false }
        await syncFocus()
        try validateConnection(cmd, s)
        let start = Date().timeIntervalSince1970
        let app: NSRunningApplication
        if s.adapter == .chrome {
            guard let executable = s.executable, s.browser == nil, s.journal.browserProfile == nil else { throw DesktopError("OCCUPIED") }
            _ = try ChromeSession.url(cmd.args)
            let frame = try browserFrame(s, index: 0, args: cmd.args)
            let profile = store.profile(s.id)
            guard !FileManager.default.fileExists(atPath: profile.path) else { throw DesktopError("OCCUPIED") }
            s.journal.browserProfile = true
            try store.save(s.journal)
            try DesktopStore.prepare(profile)
            let browser = try ChromeSession(executable: executable.url, profile: profile, frame: frame)
            s.browser = browser
            s.pendingPID = browser.pid
            s.process = browser.birth
            s.journal.launched = browser.pid
            s.journal.birth = browser.birth
            confine(s)
            try store.save(s.journal)
            await syncFocus()
            try await browser.ready { try self.validateConnection(cmd, s) }
            guard let running = mac.app(browser.pid), ProcessBirth(browser.pid) == browser.birth
            else { throw DesktopError("BACKGROUND_LAUNCH_FAILED") }
            app = running
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.activates = false
            config.hides = s.adapter == .hidden
            config.addsToRecentItems = false
            config.allowsRunningApplicationSubstitution = false
            config.arguments = arguments
            config.environment = environment
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        let pid = app.processIdentifier
        guard !s.existing.contains(pid), let birth = ProcessBirth(pid),
              birth.started >= start, app.bundleURL?.resolvingSymlinksInPath().path == url.path,
              s.executable == nil || app.executableURL?.resolvingSymlinksInPath().path == s.executable?.url.path
        else { throw DesktopError("INSTANCE_MISMATCH") }
        // Leave no gap between the program rule and the process rule.
        s.pendingPID = pid
        s.process = birth
        return (app, birth)
    }

    private func browserFrame(_ s: DesktopSession, index: Int, args: DesktopFields) throws -> CGRect {
        guard let workspace = s.workspace,
              let frame = try workspace.globalFrame(ChromeSession.frame(in: workspace.usable, index: index, args: args))
        else { throw DesktopError("DISPLAY_CHANGED") }
        return frame
    }

    func browserWindow(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        guard let browser = s.browser, browser.pid == s.scopePID, browser.birth == s.process,
              s.adapter == .chrome, cmd.op == "launch" || s.follow else { throw DesktopError("INVALID_SCOPE") }
        guard !s.targets.isEmpty || s.suspended.isEmpty, s.device?.pressed != true, s.device?.keysHeld ?? 0 == 0 else { throw DesktopError("OCCUPIED") }
        let previous = Set(s.targets.keys)
        let frame = try browserFrame(s, index: previous.count, args: cmd.args)
        try await browser.create(url: ChromeSession.url(cmd.args), frame: frame) { try self.validateConnection(cmd, s) }
        let limit = now + 5
        repeat {
            try validateConnection(cmd, s)
            try await scan(s)
            let added = Set(s.targets.keys).subtracting(previous)
            if !added.isEmpty {
                guard added.count == 1, let id = added.first, s.targets[id]?.frame == frame else { throw DesktopError("PLACEMENT_FAILED") }
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        } while now < limit
        throw DesktopError("BACKGROUND_LAUNCH_FAILED")
    }
}
