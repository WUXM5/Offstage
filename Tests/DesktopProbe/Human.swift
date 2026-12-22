import AppKit
import ScreenCaptureKit
import OffstageKit

/// Only the foreground fixture is allowed to exercise the guest's real input route.
/// Record counts, never keys from another process or pixels from another desktop.
@MainActor
final class Human {
    private let window: NSWindow
    private let editor: NSTextView
    private let pad: NSView
    private let pulse: NSView
    private let tag: Int64 = 0x564453454154
    private var tap: CFMachPort?
    private var timer: Timer?
    private var expectedText = ""
    private var cursor = CGPoint.zero, previous = CGPoint.zero
    private var ticks = 0, moved = 0, clicks = 0, receivedMoves = 0, foreignEvents = 0, cursorJumps = 0
    private var movesAt: [Int64] = [], clicksAt: [Int64] = [], shiftAt: [Int64] = []
    private var errors = 0, tapsDisabled = 0, switches = 0, leaked = 0, held = false, holds = 0
    private var expectedClipboard = 0
    private var lastTick: TimeInterval = 0, maxGap: TimeInterval = 0
    private var listener: NSObjectProtocol?
    private let frames = FrameAudit()
    private var stream: SCStream?
    private var source: CGEventSource?
    private var allowed = false
    private var moving = false
    private var bannerTimes: [Int64] = []
    private var bannerVisible = false
    private var dragging = false, dragSteps = 0
    private var untagged: [String: Int] = [:]

    init(window: NSWindow, editor: NSTextView, pad: NSView, pulse: NSView) {
        self.window = window
        self.editor = editor
        self.pad = pad
        self.pulse = pulse
    }

    private var hasFocus: Bool {
        NSApp.isActive && window.isKeyWindow && window.firstResponder === editor &&
        NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
    }

    private func installTap() throws {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, context in
                let owner = Unmanaged<Human>.fromOpaque(context!).takeUnretainedValue()
                MainActor.assumeIsolated { owner.note(type, event) }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { throw OffstageError("Guest cannot audit keyboard and mouse events") }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func note(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { tapsDisabled += 1; return }
        guard event.getIntegerValueField(.eventSourceUserData) == tag else {
            foreignEvents += 1
            // Classify unsolicited input by event type and origin, never by key or text.
            let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
            let state = event.getIntegerValueField(.eventSourceStateID)
            untagged["type=\(type.rawValue) pid=\(pid) state=\(state)", default: 0] += 1
            return
        }
        let t = Int64(Date().timeIntervalSince1970 * 1000)
        if type == .mouseMoved || type == .leftMouseDragged { receivedMoves += 1; movesAt.append(t) }
        if type == .leftMouseDown { clicksAt.append(t) }
        if type == .flagsChanged && event.getIntegerValueField(.keyboardEventKeycode) == 56 {
            if event.flags.contains(.maskShift) == shiftAt.count.isMultiple(of: 2) { shiftAt.append(t) }
        }
    }

    func start(moving: Bool, banners: Bool) async throws {
        guard inGuest(), hasFocus, CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess(),
              let event = CGEvent(source: nil), let source = CGEventSource(stateID: .hidSystemState)
        else { throw OffstageError("Foreground or guest permissions missing") }
        self.source = source
        self.moving = moving
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
        else { throw OffstageError("Guest display missing") }
        let f = window.convertToScreen(pad.convert(pad.bounds, to: nil))
        let rect = CGRect(x: f.minX, y: NSScreen.screens[0].frame.maxY - f.maxY, width: f.width, height: f.height)
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        if banners {
            // The right-hand banner is intentionally visible. Count all changed
            // frames, and separately test for changes outside the banner + shadow.
            let display = CGDisplayBounds(CGMainDisplayID())
            let band = CGRect(x:display.maxX - 459, y:display.minY, width:459,height:162)
            frames.observeBanner(band, within:rect)
        }
        // Fill the audit buffer with the fixed document area. Aspect-fit
        // introduces letterbox boundaries that fluctuate at the first grid row.
        config.preservesAspectRatio = false
        config.width = 320; config.height = 180
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = false
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                              configuration: config, delegate: frames)
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
        try await stream.startCapture()
        self.stream = stream
        guard await waitUntil(3, { self.frames.ready }) else {
            try? await stream.stopCapture()
            throw OffstageError("No baseline frames")
        }
        try installTap()
        listener = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let owner = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if owner?.processIdentifier != getpid() { MainActor.assumeIsolated { self?.switches += 1 } }
        }
        cursor = event.location
        previous = cursor
        expectedClipboard = NSPasteboard.general.changeCount
        allowed = true
        lastTick = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval: 1.0 / 100, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample(rect) }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    private func emit(_ e: CGEvent?, flags: CGEventFlags = []) {
        guard allowed, hasFocus, let e else { errors += 1; return }
        e.flags = flags
        e.setIntegerValueField(.eventSourceUserData, value: tag)
        e.post(tap: .cghidEventTap)
    }

    private func shift(_ down: Bool) {
        guard let key = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: down) else {
            errors += 1
            return
        }
        if down {
            guard allowed && hasFocus else { errors += 1; return }
            emit(key, flags: .maskShift)
        } else if held {
            // Balance only the fixture's synthetic Shift, including on loss of focus.
            key.flags = []
            key.setIntegerValueField(.eventSourceUserData, value: tag)
            key.post(tap: .cghidEventTap)
        }
        held = down
        if down { holds += 1 }
    }

    /// Hold the guest's primary button while the other process drags on
    /// a different display. Never emit a down without a verified hit.
    func drag(_ down: Bool) throws {
        let point = NSPoint(x: cursor.x, y: NSScreen.screens[0].frame.maxY - cursor.y)
        guard moving, allowed, hasFocus, down != dragging, moved > 0,
              pad.bounds.contains(pad.convert(window.convertPoint(fromScreen: point), from: nil)),
              NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber,
              let e = CGEvent(mouseEventSource: source, mouseType: down ? .leftMouseDown : .leftMouseUp,
                              mouseCursorPosition: cursor, mouseButton: .left)
        else { throw OffstageError("Invalid foreground drag") }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        emit(e, flags: held ? .maskShift : [])
        dragging = down
        if down { clicks += 1 }
    }

    private func sample(_ rect: CGRect) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastTick > 0 { maxGap = max(maxGap, now - lastTick) }
        lastTick = now
        ticks += 1
        if let p = CGEvent(source: nil)?.location {
            if hypot(p.x - cursor.x, p.y - cursor.y) > 1.5 && hypot(p.x - previous.x, p.y - previous.y) > 1.5 {
                cursorJumps += 1
            }
        } else { errors += 1 }
        if ticks % 2 == 0 {
            // Animate only the corner of the sampled rectangle. This also distinguishes
            // a static clean frame from a dead stream. No screenshots leave the guest.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pulse.layer?.backgroundColor = (ticks % 4 == 0 ? NSColor.yellow : NSColor.purple).cgColor
            CATransaction.commit()
            if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] {
                let notice = list.contains { row in
                    guard row[kCGWindowOwnerName as String] as? String == "Offstage",
                          row[kCGWindowName as String] as? String == "Offstage · Agent",
                          let raw = row[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation:raw),
                          (row[kCGWindowAlpha as String] as? Double ?? 0) > 0.7 else { return false }
                    return CGDisplayBounds(CGMainDisplayID()).contains(b)
                }
                if bannerVisible != notice {
                    bannerVisible = notice
                    bannerTimes.append(Int64(Date().timeIntervalSince1970 * 1000))
                }
                for row in list {
                    guard let owner = row[kCGWindowOwnerName as String] as? String,
                          owner == "DesktopProbe" && row[kCGWindowOwnerPID as String] as? pid_t != getpid(),
                          let raw = row[kCGWindowBounds as String] as? NSDictionary,
                          let b = CGRect(dictionaryRepresentation: raw), b.width > 10, b.height > 10,
                          b.intersects(CGDisplayBounds(CGMainDisplayID())) else { continue }
                    leaked += 1
                }
            } else { errors += 1 }
        }
        // Continue measuring the primary display even when delivery is suspended.
        guard hasFocus else {
            if held { shift(false) }
            errors += 1
            return
        }
        guard moving else { return }
        if ticks % 100 == 20 { shift(true) }
        if ticks % 100 == 50 { shift(false) }
        if ticks % 3 == 0 {
            previous = cursor
            cursor = CGPoint(x: rect.midX + Double((ticks * 5) % 300 - 150),
                             y: rect.midY + Double((ticks * 7) % 100 - 50))
            emit(CGEvent(mouseEventSource: source, mouseType: dragging ? .leftMouseDragged : .mouseMoved, mouseCursorPosition: cursor,
                         mouseButton: .left), flags: held ? .maskShift : [])
            if dragging { dragSteps += 1 }
            moved += 1
        }
        if ticks % 50 == 12 && !held && !dragging {
            let at = NSPoint(x: cursor.x, y: NSScreen.screens[0].frame.maxY - cursor.y)
            guard NSWindow.windowNumber(at: at, belowWindowWithWindowNumber: 0) == window.windowNumber,
                  rect.contains(cursor) else { errors += 1; return }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                emit(e)
            }
            clicks += 1
        }
        if ticks % 10 == 5 && !held {
            let codes: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
            let digit = expectedText.count % 10
            expectedText.append(String((digit + 1) % 10))
            for down in [true, false] { emit(CGEvent(keyboardEventSource: source, virtualKey: codes[digit], keyDown: down)) }
        }
    }

    func finish() async -> Report {
        timer?.invalidate()
        if dragging { errors += 1; try? drag(false) }
        maxGap = max(maxGap, ProcessInfo.processInfo.systemUptime - lastTick)
        frames.finish()
        if held { shift(false) }
        try? await Task.sleep(for: .milliseconds(150))
        do { try await stream?.stopCapture() } catch { errors += 1 }
        let finalCursor = CGEvent(source: nil)?.location
        if finalCursor.map({ hypot($0.x - cursor.x, $0.y - cursor.y) > 1.5 }) != false { cursorJumps += 1 }
        stop()
        var r = frames.summary
        r["samples"] = ticks
        r["maxGapMs"] = Int(maxGap * 1000)
        r["bannerTimes"] = bannerTimes
        r["frontChanges"] = switches
        r["probeErrors"] = errors
        r["tapDrops"] = tapsDisabled
        r["cursorJumps"] = cursorJumps
        r["foreignEvents"] = foreignEvents
        r["untagged"] = untagged
        r["sentMoves"] = moved
        r["sentDragSteps"] = dragSteps
        r["observedMoves"] = receivedMoves
        r["movesAt"] = movesAt
        r["clicksAt"] = clicksAt
        r["shiftAt"] = shiftAt
        r["sentClicks"] = clicks
        r["shiftHolds"] = holds
        r["sentChars"] = expectedText.count
        r["actualChars"] = editor.string.count
        r["exactText"] = editor.string == expectedText
        r["clipboardDelta"] = NSPasteboard.general.changeCount - expectedClipboard
        r["onMain"] = leaked
        r["front"] = hasFocus
        return r
    }

    func stop() {
        timer?.invalidate()
        if dragging { try? drag(false) }
        if held { shift(false) }
        allowed = false
        if let tap { CFMachPortInvalidate(tap); self.tap = nil }
        if let listener { NSWorkspace.shared.notificationCenter.removeObserver(listener); self.listener = nil }
    }
}

/// Watch a static grid on the real guest display, outside the editor and the pulse.
private final class FrameAudit: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "probe.frames")
    private var reference: [UInt32] = []
    private var count = 0, changed = 0, errors = 0
    private var failures: [String: Int] = [:]

    private func failed(_ cause: String) {
        errors += 1
        failures[cause, default: 0] += 1
    }
    private var firstChanged: [Int] = []
    private var insideBanner = Set<Int>()
    private var bannerChanges = 0

    func observeBanner(_ region: CGRect, within source: CGRect) {
        queue.sync {
            var n = 0
            for y in stride(from:12,to:180-12,by:6) {
                for x in stride(from:12,to:320-12,by:6) {
                    let p = CGPoint(x:source.minX + CGFloat(x)*source.width/320,
                                    y:source.minY + CGFloat(y)*source.height/180)
                    if region.contains(p) { insideBanner.insert(n) }
                    n += 1
                }
            }
        }
    }
    private var last = ProcessInfo.processInfo.systemUptime, gap = 0.0
    func finish() {
        queue.sync { gap = max(gap, ProcessInfo.processInfo.systemUptime - last) }
    }
    var ready: Bool { queue.sync { count > 0 } }
    var summary: Report { queue.sync {
        ["frames": count, "changedFrames": changed, "bannerChangedFrames":bannerChanges, "bannerGridPoints":insideBanner.count, "frameErrors": errors, "maxFrameGapMs": Int(gap * 1000),
         "firstChangedGrid": firstChanged, "frameFailures": failures]
    } }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let code = (error as NSError).code
        queue.async { self.failed("stream:\(code)") }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }
        let locked = CVPixelBufferLockBaseAddress(image, .readOnly)
        guard locked == kCVReturnSuccess else { failed("lock:\(locked)"); return }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { failed("baseAddress"); return }
        let pitch = CVPixelBufferGetBytesPerRow(image)
        var pixels = [UInt32]()
        for y in stride(from: 12, to: CVPixelBufferGetHeight(image) - 12, by: 6) {
            for x in stride(from: 12, to: CVPixelBufferGetWidth(image) - 12, by: 6) {
                pixels.append(base.load(fromByteOffset: y * pitch + x * 4, as: UInt32.self))
            }
        }
        guard !pixels.isEmpty else { failed("emptyGrid"); return }
        if reference.isEmpty { reference = pixels }
        if reference != pixels {
            guard reference.count == pixels.count else { failed("gridSize"); return }
            let different = pixels.indices.filter { pixels[$0] != reference[$0] }
            let diff = different.filter { !insideBanner.contains($0) }
            if different.count != diff.count { bannerChanges += 1 }
            if !diff.isEmpty { changed += 1 }
            if firstChanged.isEmpty && !diff.isEmpty {
                let width = (CVPixelBufferGetWidth(image) - 24 + 5) / 6
                let cols = diff.map { $0 % width }, rows = diff.map { $0 / width }
                firstChanged = [count, diff.count, cols.min()!, rows.min()!, cols.max()!, rows.max()!]
            }
        }
        let t = ProcessInfo.processInfo.systemUptime
        gap = max(gap, t - last)
        last = t; count += 1
    }
}
