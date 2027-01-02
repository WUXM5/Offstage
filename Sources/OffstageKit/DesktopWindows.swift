import AppKit
import ApplicationServices
import OSLog

private let windowLog = Logger(subsystem: "Offstage", category: "DesktopWindows")
private struct ScannedWindow {
    let id: Int
    let element: AXUIElement
    let normal: Bool
}

/// While anything captures a window, AppKit puts a small badge in its corner. Some versions publish it
/// as a separate AXDialog. Its button appears late, and not at all while the app is busy.
enum SharingIndicator {
    /// Too small to ask the user anything. If a button does turn up, the next scan sees it.
    static func fits(_ size: CGSize) -> Bool { size.width <= 80 && size.height <= 24 }

    static func matches(frame: CGRect, windows: [CGRect], modal: Bool?, main: Bool?, focused: Bool?,
                        children: Int, sharingButton: Bool) -> Bool {
        guard modal != true, main != true, focused != true, !frame.isEmpty,
              windows.contains(where: { window in
                  window.contains(frame) && frame.minY - window.minY <= frame.height &&
                      frame.minX - window.minX <= frame.height
              }) else { return false }
        return children == 0 ? fits(frame.size) : children == 1 && sharingButton
    }
}

extension DesktopService {
    func connect(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        if let h = s.halfway, s.app != nil, h.operation == cmd.op, h.args.filter({ $0.key != "wait" }) == cmd.args.filter({ $0.key != "wait" }) {
            return try await finishConnecting(cmd, s, selected: h.selected, owned: h.owned, again: true)
        }
        guard s.app == nil else { throw DesktopError("OCCUPIED") }
        let app: NSRunningApplication
        let selected: Int?
        let born: ProcessBirth
        var owned = false
        switch (s.scope, cmd.op) {
        case let (.borrow(number, pid, identity), "bind"):
            guard let live = mac.app(pid), ProcessBirth(pid) == identity
            else { throw DesktopError("STALE_TARGET") }
            app = live
            born = identity
            selected = number
        case (.peer, "bind"):
            guard let window = s.chosen else { throw DesktopError("INVALID_SCOPE") }
            guard let live = mac.app(window.pid), ProcessBirth(window.pid) == window.birth else { throw DesktopError("STALE_TARGET") }
            app = live
            born = window.birth
            selected = window.number
        case let (.peer(url), "attach"):
            let result = try await readyPeer(cmd, s, url: url)
            app = result.0
            born = result.1
            selected = result.2
        case let (.launch(url), "launch"):
            (app, born) = try await launchApp(cmd, s, url: url)
            owned = true
            selected = nil
        case (.peer, "launch"): throw DesktopError("NEEDS_APP")
        default: throw DesktopError("INVALID_SCOPE")
        }
        let pid = app.processIdentifier
        try recorder.claimProcess(pid, owner: s.id)
        s.app = app
        s.process = born
        s.pendingPID = nil
        if owned {
            s.journal.launched = pid
            s.journal.birth = born
            try store.save(s.journal)
        }
        if s.activated.contains(born) {
            s.noteActivation(pid)
            throw DesktopError("ISOLATION_BREACH")
        }
        try await finishConnecting(cmd, s, selected: selected, owned: owned)
    }

    /// The app is the task's. Wait for its windows.
    private func finishConnecting(_ cmd: DesktopRequest, _ s: DesktopSession, selected: Int?, owned: Bool, again: Bool = false) async throws {
        s.halfway = nil
        do { try await waitForWindows(cmd, s, selected: selected, owned: owned, again: again) }
        catch {
            if s.targets.isEmpty, excuse(s, Self.failure(error).code) != nil { s.halfway = .init(operation: cmd.op, args: cmd.args, selected: selected, owned: owned) }
            throw error
        }
    }

    private func waitForWindows(_ cmd: DesktopRequest, _ s: DesktopSession, selected: Int?, owned: Bool, again: Bool) async throws {
        guard let app = s.app, let born = s.process else { throw DesktopError("STALE_TARGET") }
        let pid = app.processIdentifier
        try validateConnection(cmd, s)
        if owned {
            let limit = now + 5
            while !app.isFinishedLaunching {
                try validateConnection(cmd, s)
                guard now < limit, !app.isTerminated, ProcessBirth(pid) == born else { throw DesktopError("BACKGROUND_LAUNCH_FAILED") }
                try await Task.sleep(for: .milliseconds(45))
            }
        }
        watchWindows(s, pid)
        // The first attempt can have opened its window already.
        if !again || Windows.visibleWindowSnapshot(includingPanels: true)?.values.contains(where: { $0.pid == pid }) != true {
            if s.adapter == .hidden { try await revealHidden(cmd, s) }
            if s.adapter == .chrome { try await browserWindow(cmd, s); return }
        }
        let until = now + 6
        repeat {
            try validateConnection(cmd, s)
            try await scan(s, selected: selected)
            try validateConnection(cmd, s)
            if !s.targets.isEmpty { return }
            guard s.app != nil else { throw DesktopError("STALE_TARGET") }
            try await Task.sleep(for: .milliseconds(65))
        } while now < until
        throw DesktopError("STALE_TARGET")
    }

    func watchWindows(_ s: DesktopSession, _ pid: pid_t) {
        s.watch = WindowWatch(pid: pid) { [weak self, weak s] notice in
            guard let self, let s else { return }
            s.dirty = true
            guard !displaysMoving, s.gate.phase == .running || s.gate.phase == .manual || s.gate.phase == .paused else { return }
            // Sooner than the next check, so that the user sees less of it.
            if case .opened = notice, !s.owned, let rows = Windows.visibleWindowSnapshot(includingPanels: true) { try? adopt(s, rows) }
            s.receive(notice)
            guard s.dedicated, s.gate.phase != .paused else { return }
            do { try inspectWindows(s) }
            catch { stopped(s, error) }
        }
    }

    func detach(_ s: DesktopSession) throws {
        guard let pid = s.scopePID ?? s.pendingPID else { return }
        guard s.app?.isTerminated == true || ProcessBirth(pid) != s.process
        else { throw DesktopError("STILL_RUNNING") }
        guard !s.hasVisibleHelpers else { throw DesktopError("STILL_RUNNING") }
        s.changeLayout()
        s.watch = nil
        s.discardBindings()
        s.journal.windows.removeAll()
        s.journal.launched = nil
        s.journal.birth = nil
        // Once the original process has exited no held event can reach it.
        s.journal.pendingRelease = false
        try store.save(s.journal)
        recorder.dropProcess(pid, owner: s.id)
        s.app = nil
        s.process = nil
        s.pendingPID = nil
        onChange?()
    }

    func scan(_ s: DesktopSession, selected: Int? = nil) async throws {
        guard !displaysMoving, !s.scanning, s.gate.phase == .running, s.gate.external == nil, let app = s.app,
              let birth = s.process else { return }
        s.scanning = true
        s.dirty = false
        defer { s.scanning = false; s.lastScan = now }
        let pid = app.processIdentifier
        let epoch = s.gate.generation
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        let start = now
        try s.gate.check(epoch)
        guard !app.isTerminated, birth == ProcessBirth(pid) else { try detach(s); return }
        guard !FrontProcess.holdsFront(pid) else { throw DesktopError("ISOLATION_BREACH") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
        guard let list = AX.value(root, kAXWindowsAttribute, as: [AXUIElement].self) else {
            if s.dedicated, let rows = Windows.visibleWindowSnapshot(includingPanels: true), !s.spread(rows),
               !s.targets.values.contains(where: { rows[$0.surface ?? $0.number] != nil }) {
                for target in Array(s.targets.values) { try s.suspend(target, explicit: false) }
                s.unsettled = nil
                return
            }
            // A busy app has not lost its windows. WindowServer still says where they are.
            if AX.isBusy(root) { s.unsettled = nil }
            else if !s.targets.isEmpty && !s.stillSettling() { throw DesktopError("STALE_TARGET") }
            return
        }
        let windows = list.compactMap { el -> ScannedWindow? in
            let id = Windows.id(of: el)
            guard id > 0, Windows.pid(of: el) == pid else { return nil }
            return ScannedWindow(id: id, element: el, normal: Windows.isNormal(el))
        }
        guard var visible = Windows.visibleWindowSnapshot(includingPanels: true) else { throw DesktopError("WINDOW_CENSUS_FAILED") }
        try s.checkBoundary(visible)
        // They come back by themselves, and keep their targets.
        if s.displaced(visible) { s.unsettled = nil; return }
        try adopt(s, visible)
        var surfaces: [Int: Int] = [:]
        for (id, row) in visible where row.pid == pid && !windows.contains(where: { $0.id == id }) {
            guard let dialog = Windows.content(of: id, row), windows.contains(where: { $0.id == dialog.id }) else { continue }
            surfaces[dialog.id] = id
            visible[dialog.id] = .init(pid: pid, frame: dialog.frame, layer: row.layer)
        }
        let dialogs = try dialogs(windows, visible: visible, pid: pid, session: s, since: start)
        // Or the user locked the screen in the meantime.
        let gone = s.targets.contains { id, target in
            !windows.contains { $0.id == id && ($0.normal || dialogs.contains(id)) && CFEqual(target.element, $0.element) }
        }
        guard !(gone ? lockedJustNow : locked) else { s.dirty = true; throw DesktopError("SCREEN_LOCKED") }
        // It stopped answering halfway, so windows are missing from the list that are still there.
        if StuckApps.contains(root) { s.unsettled = nil; return }
        let gated = s.dedicated
        if gated {
            // orderOut may remove the AX window while WindowServer still
            // draws the closing animation. No input is safe in either gap.
            for target in Array(s.targets.values) where visible[target.number] == nil ||
                !windows.contains(where: { $0.id == target.number && ($0.normal || dialogs.contains($0.id)) && CFEqual(target.element, $0.element) }) ||
                AX.isMinimized(target.element) {
                try s.suspend(target, explicit: false)
                onChange?()
            }
        }
        try track(s, visible)
        var candidates: [(Int, AXUIElement)] = []
        for window in windows where window.normal || dialogs.contains(window.id) {
            let id = window.id, el = window.element
            if s.strays.contains(id) { continue }
            if let target = s.targets[id] {
                do { try target.check(s.reach, held: s.drags(target)) }
                catch let error as DesktopError where error.code == "APP_BUSY" { return }
                catch let error as DesktopError where error.code == "STALE_TARGET" && ProcessBirth(pid) == birth {
                    guard s.stillSettling() else { throw error }
                    return
                }
                continue
            }
            if let previous = s.suspended[id] {
                guard selected == id || !s.explicitRebind.contains(id) else { continue }
                if selected != id && !CFEqual(previous.element, el) {
                    s.explicitRebind.insert(id)
                    continue
                }
                guard !AX.isMinimized(el), visible[id]?.pid == pid else { continue }
            } else {
                let known = Array(s.targets.values) + Array(s.suspended.values)
                // An app can ask something before its first window opens.
                let initialLaunch = ownedLaunch(s) && known.allSatisfy(\.dialog) && (s.gate.pending != nil || !known.isEmpty)
                guard selected == id || (selected == nil && (s.kept.contains(id) || s.follow && (s.owned || s.adopted.contains(id)) || initialLaunch || dialogs.contains(id))) else { continue }
            }
            if let filter = s.titleFilter, !dialogs.contains(id), !AX.title(el).contains(filter) { continue }
            if gated && AX.isMinimized(el) { continue }
            if !AX.isMinimized(el) && visible[id]?.pid != pid { continue }
            candidates.append((id, el))
        }
        for (id, target) in s.targets where !windows.contains(where: { $0.id == id }) {
            guard visible[id] == nil, Windows.id(of: target.element) != id else {
                guard s.stillSettling() else { throw DesktopError("STALE_TARGET") }
                return
            }
            s.changeLayout()
            s.targets[id] = nil
            onChange?()
        }
        s.unsettled = nil
        if !s.follow && candidates.filter({ !dialogs.contains($0.0) }).count > 1 { throw DesktopError("TARGET_AMBIGUOUS") }
        for (id, el) in candidates {
            try s.gate.check(epoch)
            guard !FrontProcess.holdsFront(pid), ProcessBirth(pid) == birth, Windows.id(of: el) == id,
                  AX.value(el, "AXFullScreen", as: Bool.self) != true,
                  let original = AX.frame(el), !original.isEmpty else { throw DesktopError("STALE_TARGET") }
            let area = s.initialArea
            let minimized = AX.isMinimized(el)
            var frame = original
            if !s.reach.contains(original) || minimized {
                // Connecting displays can push a new window aside. checkBoundary is bringing it back.
                if gated, !minimized, s.stillSettling() { return }
                guard !gated, original.width <= area.width, original.height <= area.height,
                      AX.settable(el, kAXPositionAttribute) else { throw DesktopError("OUT_OF_SCOPE") }
                let cascade = CGFloat(s.targets.count % 5 * 24)
                frame.origin = CGPoint(x: floor(min(area.maxX - frame.width, area.midX - frame.width/2 + cascade)),
                                       y: floor(min(area.maxY - frame.height, area.midY - frame.height/2 + cascade)))
                if case .borrow = s.scope, !s.adopted.contains(id) {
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
            var moves = frame != original || minimized
            // macOS puts an alert of a background app in the corner of the display, with its shadow on the next one.
            // The shadow takes 75 points on each side (27.2). It is still growing now.
            if !moves, surfaces[id] != nil, !s.reach.contains(original.insetBy(dx: -75, dy: -75)), AX.settable(el, kAXPositionAttribute) {
                frame.origin = CGPoint(x: floor(area.midX - frame.width / 2), y: floor(area.midY - frame.height / 2))
                AX.arrange(el, from: original, to: frame, resizable: false)
                moves = true
            }
            // AppKit can report the final rect while WindowServer still animates
            // the border. Wait for consecutive exact matches, never widen the hit box.
            // The app may still move or resize a window that it opened by itself, for as long as it likes.
            // Follow that for a moment, then look again with the next scan. Input waits for a scan to end.
            // A dialog can take seconds to appear on a busy Mac.
            let waits = moves && !dialogs.contains(id) || selected == id || s.targets.isEmpty
            let limit = now + (waits ? 2.5 : 0.8)
            var stableSince: TimeInterval?, settled = true, drawn: CGRect?
            while true {
                try s.gate.check(epoch)
                try s.checkBoundary()
                guard ProcessBirth(pid) == birth, Windows.id(of:el) == id, !FrontProcess.holdsFront(pid) else {
                    throw DesktopError("STALE_TARGET")
                }
                let rows = Windows.visibleWindows(dialogs: dialogs.contains(id))
                let shown = Windows.shown(id, as: surfaces[id], in: rows), reported = AX.frame(el)
                let last = drawn
                drawn = rows[surfaces[id] ?? id]?.frame
                if reported == frame, let shown, shown.pid == pid, shown.frame == frame, drawn == last {
                    if let start = stableSince {
                        if now - start >= 0.30 { break }
                    } else { stableSince = now }
                } else {
                    stableSince = nil
                    if !moves, let reported, s.reach.contains(reported) { frame = reported }
                }
                guard now < limit else {
                    guard waits else { settled = false; break }
                    windowLog.error("PLACEMENT_FAILED window=\(id) reported=\(String(describing: reported), privacy: .public) shown=\(String(describing: shown?.frame), privacy: .public) wanted=\(String(describing: frame), privacy: .public)")
                    throw DesktopError("PLACEMENT_FAILED")
                }
                try await Task.sleep(for:.milliseconds(45))
            }
            guard settled else { s.dirty = true; continue }
            try s.displayCheck(recorder)
            let target = DesktopTarget(element: el, number: id, pid: pid, birth: birth,
                placement: moves ? "moved" : "inside", frame: frame, dialog: dialogs.contains(id),
                surface: surfaces[id])
            try target.check(s.reach)
            s.changeLayout()
            s.targets[id] = target
            s.suspended[id] = nil
            s.explicitRebind.remove(id)
            onChange?()
        }
        guard !s.journal.pendingRelease || s.device != nil else { throw DesktopError("RELEASE_UNKNOWN") }
    }

    /// The app moved or resized a window by itself. The task goes on with the window where it is now, and only what the agent measured
    /// before is stale.
    func track(_ s: DesktopSession, _ rows: [Int: Windows.VisibleWindow], bringing: Bool = true) throws {
        // While its edge is dragged, the window changes with every step.
        for target in s.targets.values where !s.drags(target) {
            guard let frame = Windows.shown(target.number, as: target.surface, in: rows)?.frame else { continue }
            let inside = s.reach.contains(frame)
            // Accessibility takes longer to ask, and during Mission Control it says something else.
            guard inside && frame == target.frame || AX.frame(target.element) == frame else { continue }
            guard inside else {
                // gather brings back what an app of the task moved. If a borrowed window is not here any more, somebody took it.
                if bringing, !s.owned, s.mostlyHere(target, rows) { s.bring(target.element, from: frame) }
                continue
            }
            if frame != target.frame { s.follow(target, to: frame); onChange?() }
            // After a crash it is recognized by its place. The agent can have dragged it there, too.
            if let i = s.journal.windows.firstIndex(where: { $0.window == target.number && $0.assigned != frame }) {
                s.journal.windows[i].assigned = frame
                try store.save(s.journal)
            }
        }
    }

    private func ownedLaunch(_ s: DesktopSession) -> Bool {
        if case .launch = s.scope { return true }
        return false
    }

    /// Dialogs that are windows of their own. The agent answers them like any other window of its task.
    /// A sheet belongs to the window it is attached to.
    /// A borrowed app belongs to the user, and so do its dialogs. They open on the user's screen, so control pauses,
    /// unless the agent caused it. See adopt.
    private func dialogs(_ windows: [ScannedWindow], visible: [Int: Windows.VisibleWindow],
                         pid: pid_t, session s: DesktopSession, since start: TimeInterval) throws -> Set<Int> {
        var found = Set<Int>()
        for window in windows where s.targets[window.id]?.dialog != false {
            // Before the first window is bound there are no targets yet.
            let frames = windows.filter { $0.id != window.id }.compactMap { visible[$0.id]?.frame }
            let id = window.id, el = window.element
            // A file panel that leaves the app usable looks like any other window otherwise (26.6.2, 27.2).
            if s.owned || s.adopted.contains(id), ["open-panel", "save-panel"].contains(AX.value(el, kAXIdentifierAttribute, as: String.self)) {
                found.insert(id)
                continue
            }
            let modal = AX.value(el, kAXModalAttribute, as: Bool.self)
            let children = modal == true ? [] : AX.children(el)
            let cause: String
            var badge = "notCandidate"
            var main: Bool?, focused: Bool?
            var sharingButton = false
            if modal == true {
                cause = "AXModal"
            } else if !window.normal, let row = visible[id],
                      AX.value(el, kAXSubroleAttribute, as: String.self) == kAXDialogSubrole {
                if row.pid == pid, s.targets[id] == nil, AX.role(el) == kAXWindowRole {
                    main = AX.value(el, kAXMainAttribute)
                    focused = AX.value(el, kAXFocusedAttribute)
                    sharingButton = children.count == 1 && Windows.pid(of: children[0]) == pid &&
                        AX.role(children[0]) == kAXButtonRole && AX.title(children[0]) == "WindowSharingSessionButton"
                    if SharingIndicator.matches(frame: row.frame, windows: frames, modal: modal, main: main, focused: focused,
                                                children: children.count, sharingButton: sharingButton) { continue }
                    badge = "unrelated"
                }
                cause = "AXDialog"
            } else { continue }
            guard case .borrow = s.scope, !s.adopted.contains(id) else {
                if visible[id]?.pid == pid { found.insert(id) }
                continue
            }
            // It is still opening, and adopt takes it once its two windows are there.
            if s.follow, now - s.lastInput < Self.aftermath { s.dirty = true; continue }
            // Without all answers, it could be the sharing indicator.
            if modal != true, StuckApps.contains(el) { return found }

            // Structural diagnostics only. Titles, field values and session credentials stay private.
            let role = AX.role(el)
            let subrole = AX.value(el, kAXSubroleAttribute, as: String.self) ?? "unknown"
            let size = AX.frame(el).map { NSStringFromSize($0.size) } ?? "unknown"
            let modalState = modal.map(String.init) ?? "unknown"
            let mainState = main.map(String.init) ?? "unknown"
            let focusState = focused.map(String.init) ?? "unknown"
            let scanMs = Int((now - start) * 1000)
            let capture = s.movieFile != nil ? "record" : s.stream != nil ? "subscribe" : "none"
            windowLog.error("""
                UNSAFE_DIALOG cause=\(cause, privacy: .public) pid=\(pid) window=\(id) \
                role=\(role, privacy: .public) subrole=\(subrole, privacy: .public) modal=\(modalState, privacy: .public) \
                visible=\(visible[id] != nil) bound=\(s.targets[id] != nil) size=\(size, privacy: .public) \
                feed=\(capture, privacy: .public) badge=\(badge, privacy: .public) \
                main=\(mainState, privacy: .public) focused=\(focusState, privacy: .public) children=\(children.count) \
                sharingButton=\(sharingButton) scanMs=\(scanMs)
                """)
            throw DesktopError("UNSAFE_DIALOG")
        }
        return found
    }

    /// The task can have moved and resized a borrowed window on its own display. Anywhere else, somebody else put it there.
    private func restore(_ item: ReturnPoint, from reach: CGRect? = nil) async throws {
        guard ProcessBirth(item.pid) == item.birth else { return }
        guard await waitUntil(3, { !StuckApps.contains(item.pid) }) else { throw DesktopError("RESTORE_UNCONFIRMED") }
        if item.adopted == true { return try await giveBack(item) }
        guard let el = try? Windows.find(WindowQuery(id: item.window)), Windows.pid(of: el) == item.pid,
              let current = AX.frame(el), current == item.assigned || current == item.original ||
                reach?.contains(CGPoint(x: current.midX, y: current.midY)) == true,
              let display = item.display, isConnected(display), CGDisplayBounds(display).intersects(item.original)
        else { throw DesktopError("RESTORE_UNCONFIRMED") }
        // An app may keep the new size, and the window still goes back.
        AX.arrange(el, from: current, to: item.original, resizable: current.size != item.original.size && AX.settable(el, kAXSizeAttribute))
        if item.minimized { AX.set(el, kAXMinimizedAttribute, kCFBooleanTrue) }
        guard await waitUntil(1.5, { AX.frame(el)?.origin == item.original.origin && AX.isMinimized(el) == item.minimized })
        else { throw DesktopError("RESTORE_UNCONFIRMED") }
        // Accessibility reports the new frame before WindowServer moves the window. A display
        // removed in between throws the window onto the main display.
        if !item.minimized { _ = await waitUntil(1) { Windows.visibleWindows()[item.window]?.frame == AX.frame(el) } }
    }

    /// A window that opened during the task goes to the user's screen in the size it has now.
    private func giveBack(_ item: ReturnPoint) async throws {
        let app = AXUIElementCreateApplication(item.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = AX.value(app, kAXWindowsAttribute, as: [AXUIElement].self)?.first(where: { Windows.id(of: $0) == item.window }),
              let current = AX.frame(window) else {
            if StuckApps.contains(item.pid) { throw DesktopError("RESTORE_UNCONFIRMED") }
            return
        }
        let place = CGRect(origin: item.original.origin, size: current.size)
        AX.arrange(window, from: current, to: place, resizable: false)
        guard await waitUntil(1.5, { AX.frame(window).map(self.recorder.shows) != true && !StuckApps.contains(item.pid) }) else { throw DesktopError("RESTORE_UNCONFIRMED") }
        _ = await waitUntil(1) { Windows.surface(item.window).map { !self.recorder.shows($0.frame) } ?? true }
    }

    /// Quit what a run left open, so that it does not land on the user's screen. If the command itself
    /// is still running, it goes too.
    private func quit(_ s: DesktopSession, finished: Bool) async -> [DesktopValue] {
        // Taken before the first one quits, because its children can only be recognized through it.
        func running() -> [pid_t: ProcessBirth] {
            Dictionary(uniqueKeysWithValues: RunMark.processes(s.rules).compactMap { pid in ProcessBirth(pid).map { (pid, $0) } })
        }
        var left = running()
        if finished {
            // The last app may have started a moment ago and not be known as one yet.
            _ = await waitUntil(2) {
                left = running()
                return !left.values.contains { Date().timeIntervalSince1970 - $0.started < 2 }
            }
            left = left.filter { mac.app($0.key) != nil }
        }
        let names = left.keys.compactMap { mac.app($0)?.localizedName }
        await end(left)
        return names.map(DesktopValue.string)
    }

    /// Ask them to quit, then make them.
    private func end(_ processes: [pid_t: ProcessBirth]) async {
        var left = processes
        func gone() -> Bool {
            left = left.filter { ProcessBirth($0.key) == $0.value }
            return left.isEmpty
        }
        for pid in left.keys where mac.app(pid)?.terminate() != true { kill(pid, SIGTERM) }
        if !(await waitUntil(3) { gone() }) {
            for pid in left.keys { kill(pid, SIGKILL) }
            _ = await waitUntil(2) { gone() }
        }
    }

    /// The user chose to quit although apps of these tasks are open. A borrowed app is the user's own and stays.
    func endApps(of sessions: [DesktopSession]) async {
        var processes: [pid_t: ProcessBirth] = [:]
        for s in sessions where s.owned {
            if let pid = s.scopePID ?? s.pendingPID ?? s.browser?.pid { processes[pid] = s.process }
            processes.merge(s.children) { a, _ in a }
        }
        await end(processes)
    }

    func close(_ s: DesktopSession, finished: Bool = false) async throws -> DesktopFields {
        if s.endedAt != nil { return ["closed": true] }
        // Its window could not go back to the user.
        guard s.owned || !locked else { throw DesktopError("SCREEN_LOCKED") }
        guard await waitUntil(20, { !self.holding }) else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase != .closing && s.endedAt == nil else { throw DesktopError("OCCUPIED") }
        if s.gate.pending != nil || s.gate.external != nil || s.scanning {
            interrupt(s, reason: "STOPPING", human: true)
            guard await waitUntil(2, { s.gate.pending == nil && s.gate.external == nil && !s.scanning }),
                  s.gate.phase == .paused else { throw DesktopError("WAIT_FOR_QUIESCENCE") }
        }
        let owned = s.adapter != .ordinary && s.gate.phase == .running && s.app != nil && !s.targets.isEmpty
        let clean = (s.gate.phase == .retiring || owned) && s.interruptions == 0
        s.gate.interrupt(.closing, reason: "STOPPING")
        if !s.owned, let pid = s.scopePID, held[pid] != nil { drop([pid]); await syncFocus() }
        s.changeLayout()
        s.watch = nil
        s.watches = [:]
        var result: DesktopFields = [:]
        do {
            try store.save(s.journal)
            if s.finishingFeed != nil { result = try await finishFeed(s) }
            if case .run = s.scope {
                result["quit"] = await .array(quit(s, finished: finished))
                for inner in sessions.values where inner.host == s.id { _ = try? await close(inner) }
            }
            if case .peer = s.scope, s.pendingPID != nil { try detach(s) }
            if let browser = s.browser {
                browser.requestClose()
                guard await waitUntil(4, { ProcessBirth(browser.pid) != browser.birth }) else { throw DesktopError("APP_STILL_OPEN") }
                s.journal.launched = nil
                s.journal.birth = nil
                s.browser = nil
                s.pendingPID = nil
            }
            if let pid = s.scopePID, let app = s.app, ProcessBirth(pid) == s.process {
                switch s.scope {
                case .launch:
                    _ = app.terminate()
                    guard await waitUntil(3, { app.isTerminated || ProcessBirth(pid) != s.process })
                    else { throw DesktopError("APP_STILL_OPEN") }
                    s.journal.launched = nil
                    s.journal.birth = nil
                // The command still has its app, and the run cleans up.
                case .peer: if s.host == nil { throw DesktopError("STILL_RUNNING") }
                case .borrow, .run: break
                }
            }
            if s.app != nil && (s.app?.isTerminated == true || s.scopePID.flatMap(ProcessBirth.init) != s.process) { try detach(s) }
            try store.removeProfile(&s.journal)
            for item in s.journal.windows { try await restore(item, from: s.reach) }
            s.journal.windows.removeAll()
            try store.save(s.journal)
            guard !s.journal.pendingRelease else { throw DesktopError("RELEASE_UNKNOWN") }
            if s.dedicated && !s.borrowed && s.host == nil {
                guard await waitUntil(1, { s.displayVacant(self.recorder) }) else { throw DesktopError("OCCUPIED") }
            }
            if let id = s.reservation {
                guard let item = reservations[id] else { throw DesktopError("RESERVATION_REVOKED") }
                try item.finish(s.id, clean: clean, now: now)
                result["reusable"] = .bool(clean)
            } else if s.host == nil {
                // Clearing the list takes one call per running app. While a
                // display disconnects, those calls hold up every other app.
                s.vacated = true
                await syncFocus()
                let before = DesktopTransition()
                try await recorder.returnDesktop(s.screen, owner: s.id, borrowed: s.borrowed)
                lastTransition = before.measure("release")
                result["transition"] = lastTransition
            }
            if let pid = s.scopePID { recorder.dropProcess(pid, owner: s.id) }
            result["displayParked"] = .bool(recorder.parkedDisplays.contains(s.screen))
            s.app = nil
            s.discardBindings()
            s.gate.interrupt(.closed, reason: "CLOSED")
            s.endedAt = now
            SavedFiles.ended(store.folder.appendingPathComponent(s.id.uuidString, isDirectory: true))
            retireGrant(s)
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
        try store.removeProfile(&entry)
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
