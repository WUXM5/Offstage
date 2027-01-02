import AppKit
import ScreenCaptureKit
import CryptoKit

extension DesktopService {
    private func path(_ s: DesktopSession, _ suffix: String) throws -> URL {
        let dir = store.folder.appendingPathComponent(s.id.uuidString, isDirectory: true)
        try DesktopStore.prepare(store.folder)
        try DesktopStore.prepare(dir)
        return dir.appendingPathComponent(UUID().uuidString + "." + suffix)
    }

    private func validate(_ cmd: DesktopRequest, _ s: DesktopSession, _ target: DesktopTarget,
                          layout: Int, checkScreenAccess: Bool = true, held: Bool = false) throws {
        try cmd.validate(now: Date().timeIntervalSince1970)
        try s.gate.check(cmd.generation)
        guard s.gate.layout == layout, s.targets[target.number] === target, now < s.deadline,
              AXIsProcessTrusted(), !checkScreenAccess || CGPreflightScreenCaptureAccess() else { throw DesktopError("STALE_TARGET") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
        try s.check(target, held: held)
    }

    func observe(_ cmd: DesktopRequest, _ s: DesktopSession) async throws -> DesktopFields {
        let target = try s.target(cmd.args.string("target"))
        let layout = s.gate.layout
        try validate(cmd, s, target, layout: layout)
        switch cmd.op {
        case "controls":
            func menus() -> [CGRect] { Windows.popups(above: target, bound: Set(s.targets.keys)).values.filter(Windows.isMenu).map(\.frame) }
            let menuBar = try cmd.args.flag("menuBar"), before = menus()
            let (items, controls) = try await target.enumerate(in: s.initialArea, menuBar: menuBar)
            try validate(cmd, s, target, layout: layout)
            target.controls = controls
            // A menu can open or close while it reads, and still be in the list.
            if !menuBar { s.menus = before + menus() }
            return ["controls": items]
        case "capabilities":
            let native = WindowEvent.supportsLocalPoint && CGPreflightPostEventAccess()
            let key = native && (try? target.checkKeyFocus()) != nil
            var actions: [DesktopValue] = ["capture","controls","subscribe","record"]
            if native { actions += ["move","relative","down","up","click","drag","scroll"] }
            if key || canActivate(s) { actions += ["key","key-down","key-up","text"] }
            if canActivate(s) { actions += ["activate","deactivate"] }
            return ["actionsAvailable": .array(actions), "firstFrame":"unknown", "clipboard":false, "globalInput":false,
                    "newWindow": .bool(s.adapter == .chrome && s.follow), "suspendWindow": .bool(s.dedicated)]
        default:
            var frame = target.frame, menus: [CGRect] = []
            let source: SCContentFilter, config: SCStreamConfiguration, size: CGSize
            if try cmd.args.flag("popups") || target.surface != nil || !target.sheets.isEmpty {
                // Its menus, popovers and tooltips are windows of their own, and can reach past its edges.
                let found = Windows.popups(above: target, bound: Set(s.targets.keys)).filter { s.holds($0.value.frame, layer: $0.value.layer) }
                let popups = found.mapValues(\.frame)
                menus = found.values.filter(Windows.isMenu).map(\.frame)
                frame = popups.values.reduce(frame) { $0.union($1) }.intersection(s.reach)
                let screen = CGDisplayBounds(s.display)
                let own = target.picture
                source = try await WindowCapture.source(display: s.display, windows: [own.number: own.frame].merging(popups) { a, _ in a })
                size = CGSize(width: frame.width * CGFloat(source.pointPixelScale), height: frame.height * CGFloat(source.pointPixelScale))
                config = WindowCapture.config(size)
                config.sourceRect = frame.offsetBy(dx: -screen.minX, dy: -screen.minY)
            } else {
                source = try await WindowCapture.source(pid: target.pid, number: target.number, frame: frame)
                size = CGSize(width: frame.width * CGFloat(source.pointPixelScale), height: frame.height * CGFloat(source.pointPixelScale))
                config = WindowCapture.config(size)
            }
            try validate(cmd, s, target, layout: layout)
            let image = try await SCScreenshotManager.captureImage(contentFilter: source, configuration: config)
            let data = try await Task.detached { try WindowCapture.png(image) }.value
            try validate(cmd, s, target, layout: layout)
            guard image.width == Int(size.width), image.height == Int(size.height) else { throw DesktopError("CAPTURE_FAILED") }
            let ticket = ImageTicket(target: target.ref, layout: layout, generation: s.gate.generation,
                rect: frame.offsetBy(dx: -s.initialArea.minX, dy: -s.initialArea.minY), size: size, expires: now + 10)
            var out: DesktopFields = ["capture":.string(ticket.id), "pixelWidth":.int(image.width), "pixelHeight":.int(image.height),
                "mimeType":"image/png","cursor":false, "sha256": .string(SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined())]
            if try cmd.args.flag("save") {
                let url = try path(s, "png")
                try data.write(to: url, options: .atomic)
                out["path"] = .string(url.path)
            } else { out["image"] = .string(data.base64EncodedString()) }
            s.gate.ticket = ticket
            s.menus = menus
            return out
        }
    }

    func finishFeed(_ s: DesktopSession) async throws -> DesktopFields {
        guard let pending = s.finishingFeed else { return [:] }
        let ok = await pending.value
        s.finishingFeed = nil
        guard let file = s.movieFile else { return [:] }
        let keep = s.keepsMovie
        (s.movieFile, s.keepsMovie) = (nil, false)
        s.journal.recording = nil
        try store.save(s.journal)
        guard ok else { throw DesktopError("RECORDING_FAILED") }
        if keep { try SavedFiles.keep(file, in: store.folder) }
        return ["movie": .string(file.path)].merging(keep ? [:] : ["expiresInDays": .int(SavedFiles.movieDays)]) { a, _ in a }
    }

    /// The latest picture of a stream. It ends when the window changes or the task pauses.
    func frame(_ cmd: DesktopRequest, _ s: DesktopSession) async throws -> DesktopFields {
        let target = try s.target(cmd.args.string("target"))
        guard let stream = s.stream, s.streamTarget == target.ref else { throw DesktopError("NO_STREAM") }
        s.streamLastRead = now
        var result: DesktopFields = ["stream":.string(stream.id)]
        if let last = try await stream.latest(after: cmd.args["after"]?.integer ?? 0) {
            result["index"] = .int(last.index)
            result["ageMs"] = .int(Int((now - last.created) * 1000))
            result["image"] = .string(last.jpeg.base64EncodedString())
            result["mimeType"] = "image/jpeg"
        }
        return result
    }

    func media(_ cmd: DesktopRequest, _ s: DesktopSession) async throws -> DesktopFields {
        if ["unsubscribe","stop-recording"].contains(cmd.op) {
            guard s.stream != nil || s.finishingFeed != nil, (cmd.op == "stop-recording") == (s.movieFile != nil)
            else { throw DesktopError("NO_STREAM") }
            if let stream = s.stream { s.finishingFeed = stream.stop() }
            s.stream = nil
            s.streamTarget = nil
            return try await finishFeed(s)
        }
        guard s.stream == nil, s.movieFile == nil, s.journal.recording == nil else { throw DesktopError("OCCUPIED") }
        _ = try await finishFeed(s)
        let t = try s.target(cmd.args.string("target"))
        let layout = s.gate.layout
        let fps = cmd.args["fps"] == nil ? 15 : try cmd.args.int("fps", 1...60)
        let picture = t.picture
        let source = try await WindowCapture.source(pid: t.pid, number: picture.number, frame: picture.frame)
        try validate(cmd, s, t, layout: layout)
        let file = try cmd.op == "record" ? path(s, "mp4") : nil
        let show = try cmd.args.flag("cursor")
        let feed = DesktopFeed(pointer: show, movie: file)
        if let file {
            s.journal.recording = file.path
            try store.save(s.journal)
        }
        do {
            try await feed.start(source: source, size: picture.frame.size, fps: fps)
            try validate(cmd, s, t, layout: layout)
        } catch {
            _ = await feed.stop().value
            if let file, !FileManager.default.fileExists(atPath: file.path) {
                s.journal.recording = nil
                try store.save(s.journal)
            }
            throw error
        }
        s.movieFile = file
        s.stream = feed
        s.streamTarget = t.ref
        s.streamLastRead = now
        updateCursor(s, t)
        return ["stream":.string(feed.id), "cursor":.bool(show), "fps":.int(fps)]
    }

    func updateCursor(_ s: DesktopSession, _ t: DesktopTarget) {
        guard let stream = s.stream else { return }
        guard s.streamTarget == t.ref, s.pointerTarget == t.ref, let p = s.device?.position else { stream.position(nil); return }
        let frame = t.picture.frame
        stream.position(CGPoint(x: (p.x + s.initialArea.minX - frame.minX) / frame.width,
                                y: (p.y + s.initialArea.minY - frame.minY) / frame.height))
    }

    private func control(_ args: DesktopFields, _ t: DesktopTarget) throws -> AXUIElement {
        guard let field = t.controls[try args.string("control")], t.owns(field),
              AX.value(field, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole,
              AX.value(field, kAXEnabledAttribute, as: Bool.self) != false else { throw DesktopError("STALE_CONTROL") }
        // The menu of a closed menu bar item has no place on screen.
        if AX.role(field) == kAXMenuItemRole { return field }
        guard let frame = AX.frame(field), t.covers(frame), !frame.isEmpty else { throw DesktopError("STALE_CONTROL") }
        return field
    }

    /// The app must not reach the user's front or keyboard once it believes it is active.
    func canActivate(_ s: DesktopSession) -> Bool { (s.owned || s.scopePID.map { held[$0] != nil } == true) && focus.state == "active" }
    /// An app in the background takes the first click only to activate itself, has no key window and leaves
    /// menu shortcuts alone. Tell it that this window is active. The user keeps the front.
    func activate(_ s: DesktopSession, _ t: DesktopTarget) async throws {
        guard canActivate(s), FrontProcess.tell(t.pid, active: true, window: t.number) else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
        s.activatedWindow = t.number
        for step in 0..<20 {
            try await Task.sleep(for: .milliseconds(15))
            if (try? t.checkKeyFocus()) != nil {
                // An open panel names its field at once, but it loses keys for another 0.3 s.
                if PanelService.keyboard(of: t.pid) != nil { try await Task.sleep(for: .milliseconds(500)) }
                return
            }
            // The app was active already, with another window as key.
            if step == 5 { AX.set(t.element, kAXMainAttribute, kCFBooleanTrue) }
        }
    }

    func verify(_ cmd: DesktopRequest, _ s: DesktopSession) throws -> DesktopFields {
        let args = cmd.args, id = try args.string("id")
        let t = try s.target(args.string("target"))
        try validate(cmd, s, t, layout: s.gate.layout)
        guard let old = s.gate.receipt(id), old["target"]?.text == t.ref, old["generation"]?.integer == s.gate.generation
        else { throw DesktopError("UNKNOWN_ACTION") }
        let field = try control(args, t)
        let ok: Bool
        if let expected = args["expected"]?.text {
            guard let value = AX.value(field, kAXValueAttribute, as: String.self) else { throw DesktopError("UNOBSERVABLE") }
            ok = value == expected
        } else {
            guard try args.flag("focused"), let focus = AX.value(field, kAXFocusedAttribute, as: Bool.self) else { throw DesktopError("UNOBSERVABLE") }
            ok = focus
        }
        try s.gate.verify(id, effect: ok ? "verified" : "mismatch")
        return ["receipt":.object(s.gate.receipt(id)!)]
    }

    func perform(_ event: VirtualInput.Action, device d: VirtualInput, lease: UUID, session s: DesktopSession,
                 manner: VirtualInput.Manner = .init()) throws {
        // Write ahead before the first held edge. No key code or text is
        // persisted, even if the app crashes mid-gesture.
        let startsHold: Bool
        switch event { case .down, .keyDown: startsHold = true; default: startsHold = false }
        if startsHold && !s.journal.pendingRelease {
            var entry = s.journal
            entry.pendingRelease = true
            do { try store.save(entry) } catch { throw DesktopError("RECOVERY_WRITE_FAILED") }
            s.journal = entry
        }
        do { try d.perform(event, lease: lease, manner: manner) }
        catch {
            if !d.pressed && d.keysHeld == 0 && d.lease != nil && s.journal.pendingRelease {
                s.journal.pendingRelease = false
                do { try store.save(s.journal) } catch { throw DesktopError("RECOVERY_WRITE_FAILED") }
            }
            throw error
        }
        if !d.pressed && d.keysHeld == 0 && s.journal.pendingRelease {
            s.journal.pendingRelease = false
            do { try store.save(s.journal) } catch { throw DesktopError("RECOVERY_WRITE_FAILED") }
        }
    }

    /// A click where the agent saw a menu would reach what is under it once the menu has closed.
    private func checkMenus(_ s: DesktopSession, _ t: DesktopTarget, at point: CGPoint) throws {
        let p = CGPoint(x: point.x + s.initialArea.minX, y: point.y + s.initialArea.minY)
        guard s.menus.contains(where: { $0.contains(p) }),
              !Windows.popups(above: t, bound: Set(s.targets.keys)).values.contains(where: { Windows.isMenu($0) && $0.frame.contains(p) }) else { return }
        // It knows now. Another click there is meant for what is there.
        s.menus = []
        throw DesktopError("MENU_CLOSED")
    }

    func input(_ cmd: DesktopRequest, _ s: DesktopSession, sent: inout Bool) async throws {
        let args = cmd.args
        let t = try s.target(args.string("target"))
        let layout = s.gate.layout
        var screenCheck = InputScreenCheck(now: now)
        try validate(cmd, s, t, layout: layout)
        if !s.owned, cmd.op != "deactivate" {
            if !holds(t.pid, window: t.number) { await hold(t.pid, window: t.number, for: s.id) }
            try validate(cmd, s, t, layout: layout)
        }
        let earlier = s.lastInput
        s.lastInput = now
        // Without an event, what the app opens is not the agent's doing.
        defer { s.lastInput = sent || cmd.op == "activate" ? now : earlier }
        defer { if sent, !["move", "relative"].contains(cmd.op) { s.menus = [] } }
        if cmd.op == "activate" { return try await activate(s, t) }
        if cmd.op == "deactivate" {
            guard canActivate(s), FrontProcess.tell(t.pid, active: false, window: t.number) else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            s.activatedWindow = nil
            return
        }
        if ["press", "set-value"].contains(cmd.op) {
            let field = try control(args, t)
            if cmd.op == "press" {
                // A menu command acts on the app's key window.
                if AX.role(field) == kAXMenuItemRole, s.activatedWindow != t.number, canActivate(s) { try await activate(s, t) }
                sent = true
                guard AX.press(field) else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            } else {
                let value = try args.string("text", limit: 4096)
                guard [kAXTextFieldRole,kAXTextAreaRole].contains(AX.role(field)), AX.settable(field, kAXValueAttribute)
                else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
                sent = true
                guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success
                else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            }
            s.gate.ticket = nil
            return
        }
        // It calculated with the old place and would hit something else. The reply has the new one, so this happens once.
        if args["x"] != nil, args["capture"] == nil, cmd.op != "relative", !s.drags(t), t.told != s.place(t) { throw DesktopError("WINDOW_MOVED") }
        if ["click", "down", "drag"].contains(cmd.op), !s.menus.isEmpty,
           let point = args["x"] == nil ? s.pointerTarget == t.ref ? s.device?.position : nil : try coordinate(args) { try checkMenus(s, t, at: point) }
        if s.pointerTarget != t.ref {
            guard s.device?.pressed != true, (s.device?.keysHeld ?? 0) == 0 else { throw DesktopError("INVALID_SEQUENCE") }
            s.releaseInput()
            s.device = try VirtualInput(recorder: recorder, screen: s.screen, pid: t.pid, window: t.number, element: t.element, surface: t.surface,
                                        tasks: { [weak s] in Set(s?.targets.values.map { $0.surface ?? $0.number } ?? []) })
            s.pointerTarget = t.ref
            updateCursor(s, t)
        }
        guard let d = s.device, let lease = d.lease else { throw DesktopError("CONTROL_REVOKED") }
        let manner = try VirtualInput.Manner(args)
        func deliver(_ event: VirtualInput.Action, keyboard: Bool = false, click: Int? = nil) throws {
            try validate(cmd, s, t, layout: layout, checkScreenAccess: screenCheck.due(at: now), held: d.pressed)
            if keyboard { try t.checkKeyFocus() }
            var manner = manner
            if let click { manner.count = click }
            try perform(event, device:d, lease:lease, session:s, manner: manner)
            sent = true
            updateCursor(s, t)
        }
        var limit: TimeInterval?
        /// A screenshot tool covers every display for a moment. This event was not sent, so wait until the tool is gone. What the agent
        /// saw has to hold until then: the windows of the app are where they were, like the menu to click in, and the capture is valid.
        func uncovered(_ event: VirtualInput.Action, click: Int? = nil) async throws {
            let owners = Set(PanelService.processes + [t.pid])
            func own() -> [Int: CGRect]? { Windows.visibleWindowSnapshot(includingPanels: true)?.filter { owners.contains($0.value.pid) }.mapValues(\.frame) }
            var seen: [Int: CGRect]?
            while true {
                let holds = seen == nil || own() == seen && (args["capture"] == nil || (try? coordinate(args)) != nil)
                do {
                    guard holds else { throw VirtualInput.Refusal.occluded }
                    if case .down = event, let p = d.position { try checkMenus(s, t, at: p) }
                    try deliver(event, click: click)
                    s.lastInput = now
                    return
                } catch VirtualInput.Refusal.occluded {
                    s.lastInput = earlier
                    if seen == nil { seen = own() }
                    if limit == nil { limit = now + 3 }
                    guard holds, seen != nil, now < limit! else {
                        var place = d.position
                        if case .move(let p) = event { place = p }
                        let cover = place.flatMap { Windows.at(CGPoint(x: $0.x + s.initialArea.minX, y: $0.y + s.initialArea.minY)) }
                        guard let name = cover.flatMap({ mac.app($0.pid)?.localizedName }) else { throw DesktopError("OCCLUDED") }
                        throw DesktopError("OCCLUDED", L("「\(name)」的窗口盖住了这里，这一步没有做。任务没有停，稍后再试。",
                                                         "A window of \(name) covers this place, so nothing was sent. The task keeps running. Try again in a moment."))
                    }
                    try await Task.sleep(for: .milliseconds(100))
                    try s.gate.check(cmd.generation)
                }
            }
        }
        /// A press can close its own window. The input is then complete, and there is nothing left to let go of.
        func lift() throws -> Bool {
            do { try deliver(.up); return true }
            catch {
                guard d.gone else { throw error }
                s.releaseInput()
                try store.save(s.journal)
                return false
            }
        }
        /// After a drag, wait until the app reports the size that is on screen. Then forget what was measured before.
        func settle() async throws {
            let until = now + 1
            var last: CGRect?
            while now < until {
                try await Task.sleep(for: .milliseconds(30))
                guard let row = Windows.shown(t.number, as: t.surface, in: Windows.visibleWindows(dialogs: t.dialog)), AX.frame(t.element) == row.frame else { continue }
                if row.frame == last { break }
                last = row.frame
            }
            try s.check(t, held: true)
            d.settle()
            if t.frame != d.grabbed { s.gate.invalidateLayout() }
        }
        /// Before the first key. Typing needs a key window. An app in the background may have none, or another one.
        func focus() async throws {
            // An app in the background still reports the sheet or dialog that would have the keyboard.
            guard s.activatedWindow != t.number || (try? t.checkKeyFocus()) == nil, canActivate(s) else { return }
            try await activate(s, t)
        }
        /// The first click only wakes an app in the background, so wake it before. An open menu would close.
        func wake() async throws {
            guard s.activatedWindow != t.number, canActivate(s),
                  Windows.popups(above: t, bound: Set(s.targets.keys)).isEmpty || !t.sheets.isEmpty else { return }
            try await activate(s, t)
        }
        func place() async throws {
            if args["x"] != nil || args["y"] != nil { try await uncovered(.move(coordinate(args))) }
            else if args["capture"] != nil { throw DesktopError("INVALID_POINT") }
        }
        func coordinate(_ input: DesktopFields) throws -> CGPoint {
            let p = try input.point()
            if let capture = args["capture"] {
                guard let ticket = s.gate.ticket, ticket.id == capture.text else { throw DesktopError("STALE_CAPTURE") }
                return try ticket.project(p, target: t.ref, layout: layout, generation: s.gate.generation, now: now)
            }
            return p
        }
        defer { if sent { s.gate.ticket = nil } }
        switch cmd.op {
        case "move": try await uncovered(.move(coordinate(args)))
        case "relative":
            guard let p = d.position else { throw DesktopError("NOT_POSITIONED") }
            let delta = try args.point()
            try await uncovered(.move(CGPoint(x:p.x + delta.x, y:p.y + delta.y)))
        case "down":
            try await wake()
            try await place()
            try await uncovered(.down)
        case "up":
            try await place()
            if try lift() { try await settle() }
        case "click", "drag":
            guard !d.pressed else { throw DesktopError("INVALID_SEQUENCE") }
            let steps = args["steps"] == nil ? 12 : try args.int("steps", 1...120)
            try await wake()
            var end: CGPoint?
            if cmd.op == "drag" {
                end = try coordinate(["x":args["toX"] ?? .null, "y":args["toY"] ?? .null])
                // A drag may leave its window, like dragging a corner outward to enlarge it.
                guard s.reach.contains(CGPoint(x: end!.x + s.initialArea.minX, y: end!.y + s.initialArea.minY))
                else { throw DesktopError("OUTSIDE_WINDOW") }
            }
            try await place()
            guard let start = d.position else { throw DesktopError("NOT_POSITIONED") }
            if let end {
                try await uncovered(.down)
                do {
                    // A real drag begins with a small step, and AppKit measures a resize from there.
                    let far = max(abs(end.x - start.x), abs(end.y - start.y), 1)
                    try deliver(.move(CGPoint(x: start.x + (end.x - start.x) / far, y: start.y + (end.y - start.y) / far)))
                    for i in 1...steps {
                        try await Task.sleep(for: .milliseconds(12))
                        let fraction = CGFloat(i) / CGFloat(steps)
                        try deliver(.move(CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)))
                    }
                } catch VirtualInput.Refusal.systemDrag {
                    // It ends where it began, because macOS follows the real pointer. Let go and say so.
                    try deliver(.up)
                    throw DesktopError("SYSTEM_DRAG")
                }
                if try lift() { try await settle() }
            } else {
                for click in 1...manner.count {
                    if click == 1 { try await uncovered(.down, click: click) }
                    else {
                        do { try deliver(.down, click: click) }
                        catch VirtualInput.Refusal.occluded { throw DesktopError("OCCLUDED_MIDWAY") }
                    }
                    guard try lift() else { break }
                }
            }
        case "scroll":
            try await place()
            try await uncovered(.scroll(Int32(try args.int("dx", -4096...4096)), Int32(try args.int("dy", -4096...4096))))
        case "key", "key-down", "key-up":
            let code = CGKeyCode(try args.int("code", 0...126))
            if cmd.op != "key-up" { try await focus() }
            if cmd.op != "key-up" { try deliver(.keyDown(code), keyboard: true) }
            if cmd.op != "key-down" {
                try s.gate.check(cmd.generation)
                try perform(.keyUp(code), device: d, lease: lease, session: s, manner: manner)
                sent = true
            }
        case "text":
            let value = try args.string("text", limit: 4096)
            guard value.allSatisfy({ $0.utf16.count <= 20 }) else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            try await focus()
            for character in value {
                try deliver(.text(String(character)), keyboard: true)
                await Task.yield()
            }
        default: throw DesktopError("INVALID_OPERATION")
        }
    }
}

extension VirtualInput.Manner {
    init(_ args: DesktopFields) throws {
        self.init()
        func pick<T>(_ key: String, _ values: [String: T]) throws -> T? {
            guard args[key] != nil else { return nil }
            guard let value = values[try args.string(key).lowercased()] else { throw DesktopError("INVALID_ARGUMENT") }
            return value
        }
        button = try pick("button", ["left": .left, "right": .right, "middle": .middle]) ?? .left
        if args["count"] != nil { count = try args.int("count", 1...3) }
        phase = try pick("phase", ["began": 1, "changed": 2, "ended": 4, "cancelled": 8, "maybegin": 128]) ?? 0
        momentum = try pick("momentum", ["began": 1, "changed": 2, "ended": 3]) ?? 0
        guard args["modifiers"] != nil else { return }
        let names: [String: CGEventFlags] = ["cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate,
            "option": .maskAlternate, "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn]
        for name in try args.string("modifiers").lowercased().split(whereSeparator: { ",+".contains($0) }) {
            guard let flag = names[String(name)] else { throw DesktopError("INVALID_ARGUMENT") }
            modifiers.formUnion(flag)
        }
    }
}

/// Local to a single input command. Screen Recording preflight makes a
/// synchronous round trip to tccd. Recheck it during long gestures without
/// doing that round trip per character. Never share this across commands
/// or captures. VirtualInput still checks PostEvent for every delivery.
struct InputScreenCheck {
    private var checked: TimeInterval
    init(now: TimeInterval) { checked = now }

    mutating func due(at now: TimeInterval) -> Bool {
        guard now >= checked + 0.05 else { return false }
        checked = now
        return true
    }
}
