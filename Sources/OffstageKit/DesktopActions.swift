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
                          layout: Int, checkScreenAccess: Bool = true) throws {
        try cmd.validate(now: Date().timeIntervalSince1970)
        try s.gate.check(cmd.generation)
        guard s.gate.layout == layout, s.targets[target.number] === target, now < s.deadline,
              AXIsProcessTrusted(), !checkScreenAccess || CGPreflightScreenCaptureAccess() else { throw DesktopError("STALE_TARGET") }
        try s.displayCheck(recorder)
        try s.checkBoundary()
        try target.check(s.initialArea)
    }

    func observe(_ cmd: DesktopRequest, _ s: DesktopSession) async throws -> DesktopFields {
        let target = try s.target(cmd.args.string("target"))
        let layout = s.gate.layout
        try validate(cmd, s, target, layout: layout)
        switch cmd.op {
        case "controls":
            let items = target.enumerate(in: s.initialArea)
            try validate(cmd, s, target, layout: layout)
            return ["controls": items]
        case "capabilities":
            let native = WindowEvent.supportsLocalPoint && CGPreflightPostEventAccess()
            let key = native && (try? target.checkKeyFocus()) != nil
            var actions: [DesktopValue] = ["capture","controls","subscribe","record"]
            if native { actions += ["move","relative","down","up","click","drag","scroll"] }
            if key { actions += ["key","key-down","key-up","text"] }
            return ["actionsAvailable": .array(actions), "firstFrame":"unknown", "clipboard":false, "globalInput":false,
                    "newWindow": .bool(s.adapter == .chrome && s.follow), "suspendWindow": .bool(s.dedicated)]
        case "frame":
            guard let stream = s.stream, s.streamTarget == target.ref else { throw DesktopError("NO_STREAM") }
            s.streamLastRead = now
            var result: DesktopFields = ["stream":.string(stream.id)]
            if let last = try stream.latest(), last.index > (cmd.args["after"]?.integer ?? 0) {
                result["index"] = .int(last.index)
                result["ageMs"] = .int(Int((now - last.created) * 1000))
                result["image"] = .string(last.jpeg.base64EncodedString())
                result["mimeType"] = "image/jpeg"
            }
            return result
        default:
            let source = try await WindowCapture.source(pid: target.pid, number: target.number, frame: target.frame)
            try validate(cmd, s, target, layout: layout)
            let size = CGSize(width: target.frame.width * CGFloat(source.pointPixelScale),
                              height: target.frame.height * CGFloat(source.pointPixelScale))
            let image = try await SCScreenshotManager.captureImage(contentFilter: source, configuration: WindowCapture.config(size))
            let data = try await Task.detached { try WindowCapture.encode(image, jpeg: false) }.value
            try validate(cmd, s, target, layout: layout)
            guard image.width == Int(size.width), image.height == Int(size.height) else { throw DesktopError("CAPTURE_FAILED") }
            let ticket = ImageTicket(target: target.ref, layout: layout, generation: s.gate.generation,
                rect: target.frame.offsetBy(dx: -s.initialArea.minX, dy: -s.initialArea.minY), size: size, expires: now + 10)
            var out: DesktopFields = ["capture":.string(ticket.id), "pixelWidth":.int(image.width), "pixelHeight":.int(image.height),
                "mimeType":"image/png","cursor":false, "sha256": .string(SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined())]
            if try cmd.args.flag("save") {
                let url = try path(s, "png")
                try data.write(to: url, options: .atomic)
                out["path"] = .string(url.path)
            } else { out["image"] = .string(data.base64EncodedString()) }
            s.gate.ticket = ticket
            return out
        }
    }

    func finishFeed(_ s: DesktopSession) async throws -> DesktopFields {
        guard let pending = s.finishingFeed else { return [:] }
        let ok = await pending.value
        s.finishingFeed = nil
        guard let file = s.movieFile else { return [:] }
        s.movieFile = nil
        guard ok else { throw DesktopError("RECORDING_FAILED") }
        s.journal.recording = nil
        try store.save(s.journal)
        return ["movie": .string(file.path)]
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
        let fps = cmd.args["fps"] == nil ? 15 : try cmd.args.int("fps", 1...30)
        let source = try await WindowCapture.source(pid: t.pid, number: t.number, frame: t.frame)
        try validate(cmd, s, t, layout: layout)
        let file = try cmd.op == "record" ? path(s, "mp4") : nil
        let show = try cmd.args.flag("cursor")
        let feed = DesktopFeed(pointer: show, movie: file)
        if let file {
            s.journal.recording = file.path
            try store.save(s.journal)
        }
        do {
            try await feed.start(source: source, size: t.frame.size, fps: fps)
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
        stream.position(CGPoint(x: (p.x + s.initialArea.minX - t.frame.minX) / t.frame.width,
                                y: (p.y + s.initialArea.minY - t.frame.minY) / t.frame.height))
    }

    private func control(_ args: DesktopFields, _ t: DesktopTarget) throws -> AXUIElement {
        guard let field = t.controls[try args.string("control")], t.owns(field),
              AX.value(field, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole,
              let frame = AX.frame(field), t.frame.contains(frame), !frame.isEmpty,
              AX.value(field, kAXEnabledAttribute, as: Bool.self) != false else { throw DesktopError("STALE_CONTROL") }
        return field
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

    func perform(_ event: VirtualInput.Action, device d: VirtualInput, lease: UUID, session s: DesktopSession) throws {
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
        do { try d.perform(event, lease: lease) }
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

    func input(_ cmd: DesktopRequest, _ s: DesktopSession, sent: inout Bool) async throws {
        let args = cmd.args
        let t = try s.target(args.string("target"))
        let layout = s.gate.layout
        var screenCheck = InputScreenCheck(now: now)
        try validate(cmd, s, t, layout: layout)
        if ["press", "set-value"].contains(cmd.op) {
            let field = try control(args, t)
            if cmd.op == "press" {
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
        if s.pointerTarget != t.ref {
            guard s.device?.pressed != true, (s.device?.keysHeld ?? 0) == 0 else { throw DesktopError("INVALID_SEQUENCE") }
            s.releaseInput()
            s.device = try VirtualInput(recorder: recorder, screen: s.screen, pid: t.pid, window: t.number)
            s.pointerTarget = t.ref
            updateCursor(s, t)
        }
        guard let d = s.device, let lease = d.lease else { throw DesktopError("CONTROL_REVOKED") }
        func deliver(_ event: VirtualInput.Action, keyboard: Bool = false) throws {
            try validate(cmd, s, t, layout: layout, checkScreenAccess: screenCheck.due(at: now))
            if keyboard { try t.checkKeyFocus() }
            try perform(event, device:d, lease:lease, session:s)
            sent = true
            updateCursor(s, t)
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
        case "move": try deliver(.move(coordinate(args)))
        case "relative":
            guard let p = d.position else { throw DesktopError("NOT_POSITIONED") }
            let delta = try args.point()
            try deliver(.move(CGPoint(x:p.x + delta.x, y:p.y + delta.y)))
        case "down": try deliver(.down)
        case "up": try deliver(.up)
        case "click", "drag":
            guard !d.pressed else { throw DesktopError("INVALID_SEQUENCE") }
            let steps = args["steps"] == nil ? 12 : try args.int("steps", 1...120)
            var end: CGPoint?
            if cmd.op == "drag" {
                end = try coordinate(["x":args["toX"] ?? .null, "y":args["toY"] ?? .null])
                guard t.frame.contains(CGPoint(x: end!.x + s.initialArea.minX, y: end!.y + s.initialArea.minY))
                else { throw DesktopError("OUTSIDE_WINDOW") }
            }
            if args["x"] != nil || args["y"] != nil { try deliver(.move(coordinate(args))) }
            else if args["capture"] != nil { throw DesktopError("INVALID_POINT") }
            guard let start = d.position else { throw DesktopError("NOT_POSITIONED") }
            try deliver(.down)
            if let end {
                for i in 1...steps {
                    try await Task.sleep(for: .milliseconds(12))
                    let fraction = CGFloat(i) / CGFloat(steps)
                    try deliver(.move(CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)))
                }
            }
            try deliver(.up)
        case "scroll":
            try deliver(.scroll(Int32(try args.int("dx", -4096...4096)), Int32(try args.int("dy", -4096...4096))))
        case "key", "key-down", "key-up":
            let code = CGKeyCode(try args.int("code", 0...126))
            if cmd.op != "key-up" { try deliver(.keyDown(code), keyboard: true) }
            if cmd.op != "key-down" { try deliver(.keyUp(code), keyboard: true) }
        case "text":
            let value = try args.string("text", limit: 4096)
            guard value.allSatisfy({ $0.utf16.count <= 20 }) else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
            for character in value {
                try deliver(.text(String(character)), keyboard: true)
                await Task.yield()
            }
        default: throw DesktopError("INVALID_OPERATION")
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
