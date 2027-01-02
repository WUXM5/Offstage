import AppKit
import ScreenCaptureKit

/// Steps are explicit owner reports, independent of input counts and test results.
package struct TaskProgress: Equatable, Sendable {
    package let completed: Int
    package let total: Int

    init(_ args: DesktopFields) throws {
        total = try args.int("total", 1...1_000_000)
        completed = try args.int("completed", 0...total)
    }
}

/// Read-only projection for the local operator. No credentials or AX handles.
package struct DesktopOverview: Identifiable, Equatable {
    /// A reserved display keeps its id from one test to the next.
    package let id: String
    /// nil while a reserved display waits for its next test.
    let session: UUID?
    /// A command under `offstage run`. It can be watched and ended, but not paused or taken over.
    package let command: Bool
    package var waiting: Bool { session == nil }
    package let screen: String
    package let name: String
    package let opened: Date
    package let progress: TaskProgress?
    package let application: String
    package let phase: String
    package let generation: Int
    package let layout: DesktopLayout
    package let point: CGPoint?
    package let lastAction: String
    package let reason: String?
    package let inFlight: Bool
    package let recording: Bool
    package let subscribed: Bool
    /// What an `ISOLATION_BREACH` was about.
    package var cause: String? = nil
    package var minutesLeft: Int? = nil
    /// Its app
    package var pid: pid_t? = nil
    package var manual: Bool { phase == "manual" }
    package var canStop: Bool { phase != "closing" && phase != "closed" }
}

extension DesktopService {
    package enum OperatorAction { case pause, takeOver, leave, handBack, stop, record, finishMovie, bringHere }

    package var overview: [DesktopOverview] {
        let shown = sessions.values.filter { $0.endedAt == nil && $0.host == nil }
        // 有两扇以上才要排前后。只查一次：每个任务各查一遍的话，几十个任务时主线程会一直卡着
        let order = shown.contains { $0.targets.count > 1 } ? (CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]])?
            .compactMap { $0[kCGWindowNumber as String] as? Int } ?? [] : []
        let waiting = reservations.values.filter { $0.child == nil && !$0.closing }.map(\.base)
        func opened(_ s: DesktopSession) -> Date { s.reservation.flatMap { reservations[$0]?.base.opened } ?? s.opened }
        return (shown + waiting).sorted { opened($0) < opened($1) }.map { s in
            let waits = sessions[s.id] == nil
            func place(_ target: DesktopTarget) -> Int { order.firstIndex(of: target.surface ?? target.number) ?? Int.max }
            let targets = s.targets.values.sorted { place($0) < place($1) }
            let windows = targets.map { target in
                DesktopWindow(id:target.number,pid:target.pid,title:target.title.isEmpty ? "#\(target.number)" : target.title,
                    frame:target.frame.offsetBy(dx:-s.initialArea.minX,dy:-s.initialArea.minY),resizable:false)
            }
            var command = false
            if case .run = s.scope { command = true }
            return DesktopOverview(id:(s.reservation ?? s.id).uuidString,session:waits ? nil : s.id,command:command,screen:s.screen,name:s.task,opened:s.opened,progress:s.progress,application:s.app?.localizedName ?? "",
                phase:waits ? "waiting" : s.gate.phase.rawValue,generation:s.gate.generation,
                layout:DesktopLayout(area:s.initialArea,windows:windows,temporary:true,arrangement:nil),
                point:s.device?.position,lastAction:s.lastAction,reason:s.gate.reason,
                inFlight:s.gate.pending != nil || s.gate.external != nil,
                recording:s.movieFile != nil,subscribed:s.stream != nil,cause:s.incident?["type"]?.text,minutesLeft:s.minutesLeft,pid:s.scopePID)
        }
    }

    private func current(_ snapshot: DesktopOverview) throws -> DesktopSession {
        guard let key = snapshot.session, let s = sessions[key], s.endedAt == nil,
              s.gate.generation == snapshot.generation else { throw DesktopError("CONTROL_REVOKED") }
        return s
    }

    /// The monitor includes exactly the windows for which this session has a
    /// verified binding, and the menus they opened. A filter on the app would mark its windows on the user's screen as shared too.
    /// Without a binding, as with a command or a test that has not attached yet, it shows the display. That holds nothing of the user's.
    /// Behind the windows comes what the display itself shows there: the wallpaper, or a background that was chosen for it.
    package func monitor(_ snapshot: DesktopOverview, with menus: Set<Int> = []) async throws -> PreviewSource {
        guard let s = try snapshot.waiting ? UUID(uuidString: snapshot.id).flatMap({ reservations[$0]?.base }) : current(snapshot)
        else { throw DesktopError("CONTROL_REVOKED") }
        let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
        try s.displayCheck(recorder)
        guard let display = content.displays.first(where: { $0.displayID == s.display }), s.endedAt == nil else { throw DesktopError("DISPLAY_CHANGED") }
        let bounds = CGDisplayBounds(s.display), corner = bounds.origin
        if snapshot.layout.windows.isEmpty {
            return PreviewSource(filter: SCContentFilter(display: display, excludingWindows: []),
                                 rect: s.initialArea.offsetBy(dx: -corner.x, dy: -corner.y), size: s.initialArea.size, showsCursor: false)
        }
        let windows = try snapshot.layout.windows.map { item -> SCWindow in
            guard let target = s.targets[item.id], item.pid == target.pid,
                  let found = content.windows.first(where: { Int($0.windowID) == target.picture.number && $0.owningApplication?.processID == item.pid }),
                  found.frame == target.picture.frame else { throw DesktopError("STALE_TARGET") }
            try target.check(s.reach,background:false)
            return found
        }
        let icons = Int(CGWindowLevelForKey(.desktopIconWindow))
        let desktop = content.windows.filter { $0.frame == bounds && ($0.windowLayer < icons || $0.windowLayer == icons + 1) }
        let filter = SCContentFilter(display:display,including:desktop + windows + content.windows.filter { menus.contains(Int($0.windowID)) })
        return PreviewSource(filter:filter,rect:s.initialArea.offsetBy(dx:-corner.x,dy:-corner.y),size:s.initialArea.size,showsCursor:false)
    }

    package func menus(_ snapshot: DesktopOverview) -> Set<Int> {
        guard let s = try? current(snapshot) else { return [] }
        let bound = Set(s.targets.keys)
        return snapshot.layout.windows.compactMap { s.targets[$0.id] }.reduce(into: []) { out, target in
            for (id, menu) in Windows.popups(above: target, bound: bound) where s.holds(menu.frame, layer: menu.layer) { out.insert(id) }
        }
    }

    package func leave(_ item: DesktopOverview) {
        guard let s = try? current(item), s.gate.phase == .manual else { return }
        interrupt(s, reason:"PAUSED",human:true)
    }

    @discardableResult
    package func operate(_ action: OperatorAction, on item: DesktopOverview, window: Int? = nil) async throws -> String? {
        if item.waiting {
            guard action == .stop, let reservation = UUID(uuidString: item.id).flatMap({ reservations[$0] }) else { throw DesktopError("CONTROL_REVOKED") }
            _ = try await closeReservation(reservation)
            return nil
        }
        var s = try current(item)
        if action == .handBack { try await regain(s, human: true) }
        else if action == .takeOver { _ = await waitUntil(20) { !self.holding } }
        s = try current(item)
        switch action {
        case .pause:
            guard s.gate.phase == .running else { throw DesktopError("CONTROL_REVOKED") }
            interrupt(s, reason:"PAUSED",human:true)
        case .takeOver: try takeOver(s)
        case .leave: leave(item)
        case .handBack:
            if s.gate.phase == .manual { leave(item) }
            try resume(s,human:true)
        case .bringHere: try bringHere(s)
        case .stop:
            return try await close(s)["movie"]?.text
        case .record:
            guard let window, let target = s.targets[window] else { throw DesktopError("STALE_TARGET") }
            _ = try await dispatch(DesktopRequest("record",generation:s.gate.generation,
                args:["target":.string(target.ref),"cursor":true]),session:s)
            s.keepsMovie = true
        case .finishMovie:
            guard s.movieFile != nil else { throw DesktopError("NO_STREAM") }
            if s.gate.phase == .running {
                return try await dispatch(DesktopRequest("stop-recording",generation:s.gate.generation),session:s)["movie"]?.text
            }
            guard s.gate.phase == .paused || s.gate.phase == .manual, s.gate.pending == nil else { throw DesktopError("OCCUPIED") }
            if let stream = s.stream { s.finishingFeed = stream.stop(); s.stream = nil; s.streamTarget = nil }
            let result = try await finishFeed(s)
            onChange?()
            return result["movie"]?.text
        }
        return nil
    }

    /// Cleanup stopped because the app is still open, usually on a save dialog.
    /// Dialogs never receive forwarded input, so put its windows on the user's
    /// screen and let them answer there. Cleanup is retried afterwards.
    private func bringHere(_ s: DesktopSession) throws {
        guard s.gate.phase == .attention, let app = s.app, let pid = s.scopePID, ProcessBirth(pid) == s.process,
              let real = NSScreen.screens.first(where: { !VirtualScreen.owns($0) }) else { throw DesktopError("CONTROL_REVOKED") }
        Windows.assign(pid, to: nil)
        let top = NSScreen.screens[0].frame.maxY, room = real.visibleFrame
        var windows = s.targets.values.filter { ProcessBirth($0.pid) == $0.birth && Windows.id(of: $0.element) == $0.number }.map(\.element)
        // After a restart the task has not listed its windows yet.
        if windows.isEmpty {
            windows = (AX.value(AXUIElementCreateApplication(pid), kAXWindowsAttribute, as: [AXUIElement].self) ?? []).filter { AX.frame($0).map(s.reach.intersects) == true }
        }
        for window in windows {
            guard let frame = AX.frame(window) else { continue }
            var origin = CGPoint(x: room.midX - min(frame.width, room.width) / 2, y: top - room.maxY + max(0, (room.height - frame.height) / 3))
            if let value = AXValueCreate(.cgPoint, &origin) { AX.set(window, kAXPositionAttribute, value) }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        app.activate()
    }

    /// Local events are scoped through the same process/window binding as agent
    /// input. A delayed NSView callback cannot inject after a handback.
    package func manualInput(_ action: VirtualInput.Action, window: Int, on item: DesktopOverview, manner: VirtualInput.Manner = .init()) throws {
        let s = try current(item)
        guard !holding else { throw DesktopError("OCCUPIED") }
        guard s.gate.phase == .manual, s.gate.pending == nil, s.gate.external == nil,
              let target = s.targets[window] else { throw DesktopError("CONTROL_REVOKED") }
        if s.controllerHandoff != nil { s.controllerHandoff = nil; onChange?() }
        do {
            try s.displayCheck(recorder)
            try s.checkBoundary()
            // A click can resize the window, and so does the user at its edge.
            if let rows = Windows.visibleWindowSnapshot(includingPanels: true) { try track(s, rows) }
            guard try s.agrees(target) else {
                // The pointer moves on soon.
                if case .move = action { return }
                throw DesktopError("STALE_TARGET")
            }
            if s.manualWindow != window {
                guard s.device?.pressed != true, s.device?.keysHeld ?? 0 == 0 else { throw DesktopError("INVALID_SEQUENCE") }
                s.releaseInput()
                s.device = try VirtualInput(recorder:recorder,screen:s.screen,pid:target.pid,window:window,element:target.element,surface:target.surface,
                                            tasks:{ [weak s] in Set(s?.targets.values.map { $0.surface ?? $0.number } ?? []) })
                s.pointerTarget = target.ref
                s.manualWindow = window
            }
            guard let device = s.device, let lease = device.lease else { throw DesktopError("CONTROL_REVOKED") }
            switch action {
            case .keyDown, .text: try target.checkKeyFocus()
            case .down where s.activatedWindow != window && canActivate(s):
                if FrontProcess.tell(target.pid, active: true, window: window) { s.activatedWindow = window }
            default: break
            }
            try perform(action, device:device, lease:lease, session:s, manner:manner)
            updateCursor(s,target)
            // The window may have followed the pointer.
            if case .up = action { onChange?() }
        } catch VirtualInput.Refusal.occluded {
            // Nothing was sent, and the next one can work.
            throw Self.failure(VirtualInput.Refusal.occluded)
        } catch {
            interrupt(s, reason:Self.failure(error).code,human:true)
            throw Self.failure(error)
        }
    }

    package func releaseManualInput(on item: DesktopOverview) {
        guard let s = try? current(item), s.gate.phase == .manual else { return }
        s.releaseInput()
        do { try store.save(s.journal) }
        catch { interrupt(s, reason:"RECOVERY_WRITE_FAILED",human:true) }
        if s.journal.pendingRelease { interrupt(s,reason:"RELEASE_UNKNOWN",human:true) }
    }
}
