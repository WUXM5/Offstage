import AppKit
import ApplicationServices
import CryptoKit

struct ReturnPoint: Codable {
    let pid: pid_t
    let birth: ProcessBirth
    let window: Int
    let original: CGRect
    let minimized: Bool
    let display: UInt32?
    let assigned: CGRect
}

struct DesktopJournal: Codable {
    let session: UUID
    var windows: [ReturnPoint] = []
    var launched: pid_t?
    var birth: ProcessBirth?
    var reason: String?
    var pendingRelease = false
    var recording: String?
    var browserProfile: Bool?
    var hasWork: Bool { !windows.isEmpty || launched != nil || pendingRelease || recording != nil || browserProfile == true }
}

struct DesktopStore {
    let folder: URL
    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Offstage/Desktops", isDirectory: true)
    }
    static func prepare(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { throw DesktopError("PRIVATE_DIRECTORY_REQUIRED") }
    }

    func journal(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
    func save(_ entry: DesktopJournal) throws {
        try Self.prepare(folder)
        let url = journal(entry.session)
        if entry.hasWork {
            try JSONEncoder().encode(entry).write(to: url, options: .atomic)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
    func load() throws -> [DesktopJournal] {
        try Self.prepare(folder)
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .map { url in
                let entry = try JSONDecoder().decode(DesktopJournal.self, from: Data(contentsOf: url))
                guard entry.session.uuidString == url.deletingPathExtension().lastPathComponent else { throw DesktopError("RECOVERY_INVALID") }
                return entry
            }
    }
}

@MainActor
final class WindowWatch {
    private var observer: AXObserver?
    /// The window, when the notice is about a new one.
    private let changed: (AXUIElement?) -> Void
    private(set) var listening = false
    init(pid: pid_t, changed: @escaping (AXUIElement?) -> Void) {
        self.changed = changed
        var result: AXObserver?
        guard AXObserverCreate(pid, { _, element, name, data in
            guard let data else { return }
            let watch = Unmanaged<WindowWatch>.fromOpaque(data).takeUnretainedValue()
            let created = name as String == kAXWindowCreatedNotification ? element : nil
            nonisolated(unsafe) let window = created
            MainActor.assumeIsolated { watch.changed(window) }
        }, &result) == .success, let o = result else { return }
        observer = o
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXWindowDeminiaturizedNotification,
                     kAXApplicationHiddenNotification, kAXApplicationShownNotification, kAXWindowMiniaturizedNotification,
                     kAXUIElementDestroyedNotification, kAXMovedNotification, kAXResizedNotification] {
            let status = AXObserverAddNotification(o, app, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            if name == kAXWindowCreatedNotification { listening = status == .success }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
    }
    deinit {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
    }
}

@MainActor
final class DesktopTarget {
    let ref = UUID().uuidString
    let element: AXUIElement
    let number: Int
    let pid: pid_t
    let birth: ProcessBirth
    let placement: String
    let title: String
    var frame: CGRect
    var controls: [String: AXUIElement] = [:]

    init(element: AXUIElement, number: Int, pid: pid_t, birth: ProcessBirth, placement: String, frame: CGRect) {
        self.element = element
        self.number = number
        self.pid = pid
        self.birth = birth
        self.placement = placement
        self.title = AX.title(element)
        self.frame = frame
    }

    func check(_ area: CGRect, background: Bool = true) throws {
        guard ProcessBirth(pid) == birth, Windows.id(of: element) == number, Windows.pid(of: element) == pid,
              AX.frame(element) == frame, area.contains(frame), !AX.isMinimized(element),
              let row = Windows.visibleWindows()[number], row.pid == pid, row.frame == frame else {
            throw DesktopError("STALE_TARGET")
        }
        if background && NSRunningApplication(processIdentifier: pid)?.isActive != false { throw DesktopError("ISOLATION_BREACH") }
    }

    func describe(in area: CGRect) -> DesktopValue {
        let relative = frame.offsetBy(dx: -area.minX, dy: -area.minY)
        return .object(["target": .string(ref), "window": .int(number), "pid": .int(pid),
                        "placement": .string(placement), "frame": relative.desktopValue])
    }

    func checkKeyFocus() throws {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self),
              Windows.id(of: window) == number,
              let field = AX.value(app, kAXFocusedUIElementAttribute, as: AXUIElement.self),
              let parent = AX.value(field, kAXWindowAttribute, as: AXUIElement.self),
              Windows.id(of: parent) == number, AX.role(field) != kAXSecureTextFieldSubrole,
              AX.value(field, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole
        else { throw DesktopError("FOCUS_MISMATCH") }
    }

    func enumerate(in area: CGRect) -> DesktopValue {
        controls.removeAll()
        var list: [DesktopValue] = []
        var visited = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard depth < 12, visited < 256 else { return }
            visited += 1
            let role = AX.role(el)
            guard role != "AXWebArea", AX.value(el, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole else { return }
            if let rect = AX.frame(el), frame.contains(rect), !rect.isEmpty, owns(el) {
                var names: CFArray?
                AXUIElementCopyActionNames(el, &names)
                var actions: [DesktopValue] = []
                if (names as? [String])?.contains(kAXPressAction) == true { actions.append("press") }
                if [kAXTextFieldRole, kAXTextAreaRole].contains(role), AX.settable(el, kAXValueAttribute) {
                    actions.append("set-value")
                }
                if !actions.isEmpty {
                    let id = UUID().uuidString
                    controls[id] = el
                    list.append(.object(["control": .string(id), "role": .string(role), "actions": .array(actions),
                        "frame": rect.offsetBy(dx: -area.minX, dy: -area.minY).desktopValue]))
                }
            }
            for child in AX.children(el) where visited < 256 { walk(child, depth: depth + 1) }
        }
        walk(element, depth: 0)
        return .array(list)
    }

    func owns(_ field: AXUIElement) -> Bool {
        guard Windows.pid(of: field) == pid,
              let window = AX.value(field, kAXWindowAttribute, as: AXUIElement.self) else { return false }
        return Windows.id(of: window) == number
    }
}

extension AX {
    static func isMinimized(_ window: AXUIElement) -> Bool {
        value(window, kAXMinimizedAttribute, as: Bool.self) == true
    }
}

@MainActor
final class DesktopSession {
    let id: UUID
    let owner = UUID().uuidString + UUID().uuidString
    let task: String
    let screen: String
    let display: UInt32
    let borrowed: Bool
    let reservation: UUID?
    private(set) var initialArea: CGRect
    let scope: Scope
    let follow: Bool
    let titleFilter: String?
    let existing: Set<pid_t>
    let ttl: TimeInterval
    let opened: Date
    private(set) var topology: [UInt32: CGRect]
    var deadline: TimeInterval
    var gate = DesktopGate()
    var journal: DesktopJournal
    var app: NSRunningApplication?
    var adapter: DesktopAdapter = .ordinary
    var executable: DesktopPeerIdentity?
    var browser: ChromeSession?
    var transition: DesktopValue?
    var attachment: DesktopFields?
    var incident: DesktopFields?
    var activated = Set<ProcessBirth>()
    var children: [pid_t: ProcessBirth] = [:]
    var strays = StrayWindows()
    /// When each process of the task was first told to open windows here.
    var confined: [pid_t: TimeInterval] = [:]
    /// Its display is gone or unusable.
    var lost = false
    /// An app that adapts to a display change does not answer for a moment, or
    /// reports a window where WindowServer does not have it yet.
    var unsettled: TimeInterval?
    static let settling: TimeInterval = 3
    func stillSettling() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let since = unsettled ?? now
        unsettled = since
        dirty = true
        return now - since < Self.settling
    }
    /// How long the app still waits for an agent that went quiet.
    var minutesLeft: Int?
    /// Windows that were on the user's screen before Offstage moved them here.
    var returned: [DesktopValue] = []
    var pendingPID: pid_t?
    var suspended: [Int: DesktopTarget] = [:]
    var explicitRebind = Set<Int>()
    var retiredRefs = Set<String>()
    var process: ProcessBirth?
    var targets: [Int: DesktopTarget] = [:]
    var watch: WindowWatch?
    var dirty = false
    var scanning = false
    /// From just before the app starts until its process is known.
    var launching = false
    /// Its app has quit and its windows are back. Only the display is left.
    var vacated = false
    var device: VirtualInput?
    var pointerTarget: String?
    var stream: DesktopFeed?
    var streamTarget: String?
    var streamLastRead: TimeInterval = 0
    var finishingFeed: Task<Bool, Never>?
    var movieFile: URL?
    var progress: TaskProgress?
    var lastAction = ""
    var manualWindow: Int?
    /// Generation of a controller-initiated handoff, cleared on local interaction.
    var controllerHandoff: Int?
    var lastScan: TimeInterval = 0
    var interruptions = 0
    var endedAt: TimeInterval?
    var scopePID: pid_t? { app?.processIdentifier }

    enum Scope {
        case borrow(Int, pid_t, ProcessBirth)
        case launch(URL)
        case peer(URL)
    }
    init(id: UUID, name: String, screen: String, display: UInt32, area: CGRect, borrowed: Bool, scope: Scope,
         follow: Bool, title: String?, existing: Set<pid_t>, ttl: Double, opened: Date, now: Double, reservation: UUID? = nil) {
        self.id = id
        task = name
        self.screen = screen
        self.display = display
        initialArea = area
        self.borrowed = borrowed
        self.reservation = reservation
        self.scope = scope
        self.follow = follow
        self.titleFilter = title
        self.existing = existing
        self.ttl = ttl
        self.opened = opened
        topology = Self.physical()
        deadline = now + ttl
        journal = DesktopJournal(session: id)
    }
    static func physical() -> [UInt32: CGRect] {
        Dictionary(uniqueKeysWithValues: VirtualScreen.origins().keys.filter { CGDisplayVendorNumber($0) != 0x7664 }
            .map { ($0, CGDisplayBounds($0)) })
    }
    func displayCheck(_ recorder: Recorder) throws {
        guard let d = try? recorder.managedDisplay(screen), d.id == display, d.area == initialArea,
              CGDisplayIsActive(display) != 0, CGDisplayIsMain(display) == 0,
              CGDisplayIsInMirrorSet(display) == 0, CGDisplayBounds(display).contains(initialArea),
              topology == Self.physical() else { throw DesktopError("DISPLAY_CHANGED") }
        guard PointerFence.protects(display) else { throw DesktopError("POINTER_GUARD_UNAVAILABLE") }
    }
    /// The arrangement changed around the session. Follow the display to where
    /// it is now. Frames and captures from before are stale.
    func anchor(_ area: CGRect) {
        topology = Self.physical()
        guard area != initialArea else { return }
        let dx = area.minX - initialArea.minX, dy = area.minY - initialArea.minY
        initialArea = area
        for target in Array(targets.values) + Array(suspended.values) { target.frame = target.frame.offsetBy(dx: dx, dy: dy) }
        changeLayout(keepingMovie: true)
    }
    func releaseInput() {
        if let d = device { journal.pendingRelease = !d.revoke() }
        device = nil
        pointerTarget = nil
        manualWindow = nil
    }
    func changeLayout(keepingMovie: Bool = false) {
        releaseInput()
        gate.invalidateLayout()
        for t in targets.values { t.controls.removeAll() }
        if keepingMovie && stream?.movie != nil { stream?.position(nil); return }
        if let stream { finishingFeed = stream.stop() }
        stream = nil
        streamTarget = nil
    }
    func target(_ ref: String) throws -> DesktopTarget {
        guard !retiredRefs.contains(ref) else { throw DesktopError("WINDOW_UNAVAILABLE") }
        guard let t = targets.values.first(where: { $0.ref == ref }) else { throw DesktopError("STALE_TARGET") }
        return t
    }
    func pause(_ reason: String, human: Bool = false, manual: Bool = false) {
        guard gate.phase != .closing && gate.phase != .closed && gate.phase != .attention else { return }
        gate.interrupt(manual ? .manual : .paused, reason: reason, byHuman: human)
        changeLayout(keepingMovie: reason == "PAUSED" || reason == "MANUAL")
        if journal.pendingRelease { gate.interrupt(.attention, reason: "RELEASE_UNKNOWN") }
        interruptions += 1
    }
    func summary(privateDetails: Bool) -> DesktopFields {
        var out: DesktopFields = ["session": .string(id.uuidString), "task": .string(task),
            "state": .string(gate.phase.rawValue), "generation": .int(gate.generation), "layout": .int(gate.layout),
            "screen": .string(screen), "borrowed": .bool(borrowed), "actions": .int(gate.count),
            "controller": .string(gate.phase == .running ? "agent" : gate.phase == .manual ? "human" : "none"),
            "interruptions": .int(interruptions), "inFlight": .bool(gate.pending != nil || gate.external != nil)]
        if let progress { out["progress"] = .object(["completed":.int(progress.completed), "total":.int(progress.total)]) }
        if let reason = gate.reason { out["reason"] = .string(reason) }
        if privateDetails {
            if let reservation { out["reservation"] = .string(reservation.uuidString) }
            out["display"] = .int(display)
            out["area"] = initialArea.desktopValue
            out["workspace"] = workspace?.desktopValue ?? .null
            out["transition"] = transition
            out["adapter"] = .string(adapter.rawValue)
            out["follow"] = .bool(follow)
            out["attachment"] = attachment.map(DesktopValue.object)
            if let pendingPID { out["pendingPID"] = .int(pendingPID) }
            out["incident"] = incident.map(DesktopValue.object)
            if !returned.isEmpty { out["returnedWindows"] = .array(returned) }
            out["windowState"] = .string(!targets.isEmpty ? "ready" : suspended.isEmpty ? "unbound" : "waitingForWindow")
            out["waitingWindows"] = .array(suspended.keys.sorted().map {
                .object(["window": .int($0), "requiresRebind": .bool(explicitRebind.contains($0))])
            })
            out["ttl"] = .number(ttl)
            out["position"] = gate.phase != .running ? .null : device?.position.map { .object(["x": .number($0.x), "y": .number($0.y)]) } ?? .null
            out["pressed"] = .bool(gate.phase == .running && device?.pressed == true)
            out["keysHeld"] = .int(gate.phase == .running ? device?.keysHeld ?? 0 : 0)
            out["lastAction"] = .string(lastAction)
            out["pendingRelease"] = .bool(journal.pendingRelease && device == nil)
            out["watching"] = .bool(watch?.listening == true)
            out["windows"] = .array(targets.values.sorted { $0.number < $1.number }.map { $0.describe(in: initialArea) })
        }
        return out
    }
}
