import AppKit
import ApplicationServices
import CryptoKit

struct ReturnPoint: Codable, Equatable {
    let pid: pid_t
    let birth: ProcessBirth
    let window: Int
    let original: CGRect
    let minimized: Bool
    let display: UInt32?
    var assigned: CGRect
    /// Opened during the task. It may have changed its size or closed since.
    var adopted: Bool?
}

struct DesktopJournal: Codable, Equatable {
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
    enum Notice { case opened(AXUIElement), moved(AXUIElement), other }
    private let changed: (Notice) -> Void
    private(set) var listening = false
    init(pid: pid_t, changed: @escaping (Notice) -> Void) {
        self.changed = changed
        var result: AXObserver?
        guard AXObserverCreate(pid, { _, element, name, data in
            guard let data else { return }
            let watch = Unmanaged<WindowWatch>.fromOpaque(data).takeUnretainedValue()
            nonisolated(unsafe) let window = element
            let name = name as String
            MainActor.assumeIsolated {
                watch.changed(name == kAXWindowCreatedNotification ? .opened(window) : name == kAXMovedNotification ? .moved(window) : .other)
            }
        }, &result) == .success, let o = result else { return }
        observer = o
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXWindowDeminiaturizedNotification,
                     kAXApplicationHiddenNotification, kAXApplicationShownNotification, kAXWindowMiniaturizedNotification,
                     kAXUIElementDestroyedNotification, kAXMovedNotification, kAXResizedNotification] {
            let status = AXObserverAddNotification(o, app, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            if name == kAXWindowCreatedNotification { listening = status == .success }
            // Each of them would wait for an app that is busy again.
            guard listening else { return }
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
    /// It goes away once answered, and does not count as the window of the task.
    let dialog: Bool
    /// The window that shows it on screen, if that is another one. See Windows.content.
    let surface: Int?
    var frame: CGRect
    var controls: [String: AXUIElement] = [:]
    /// Where the last reply to the agent said it is, from the corner of the task's area.
    var told: CGPoint?
    /// The user took this borrowed window back while the task was paused.
    var taken = false

    init(element: AXUIElement, number: Int, pid: pid_t, birth: ProcessBirth, placement: String, frame: CGRect, dialog: Bool = false, surface: Int? = nil) {
        self.element = element
        self.dialog = dialog
        self.surface = surface
        self.number = number
        self.pid = pid
        self.birth = birth
        self.placement = placement
        AXUIElementSetMessagingTimeout(element, 0.5) // The checks run on the main thread.
        self.title = AX.title(element)
        self.frame = frame
    }

    /// What is on screen, for a picture of it.
    var picture: (number: Int, frame: CGRect) {
        guard let surface, let row = Windows.visibleWindows(dialogs: true)[surface] else { return (number, frame) }
        return (surface, row.frame)
    }

    /// While a button is held, the window can follow the pointer, and the app reports its new size late.
    func check(_ area: CGRect, background: Bool = true, held: Bool = false) throws {
        guard ProcessBirth(pid) == birth, let row = Windows.shown(number, as: surface, in: Windows.visibleWindows(dialogs: dialog)), row.pid == pid
        else { throw DesktopError("STALE_TARGET") }
        if held { frame = row.frame }
        guard row.frame == frame, area.contains(frame) else { throw DesktopError("STALE_TARGET") }
        guard held || Windows.id(of: element) == number && Windows.pid(of: element) == pid && AX.frame(element) == frame && !AX.isMinimized(element)
        else { throw DesktopError(AX.isBusy(element) ? "APP_BUSY" : "STALE_TARGET") }
        if background && FrontProcess.holdsFront(pid) { throw DesktopError("ISOLATION_BREACH") }
    }

    func describe(in area: CGRect) -> DesktopValue {
        let relative = frame.offsetBy(dx: -area.minX, dy: -area.minY)
        return .object(["target": .string(ref), "window": .int(number), "pid": .int(pid),
                        "placement": .string(placement), "dialog": .bool(dialog), "frame": relative.desktopValue])
    }

    func checkKeyFocus() throws {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = AX.value(app, kAXFocusedWindowAttribute, as: AXUIElement.self),
              Windows.belongs(window, to: number) else { throw DesktopError("FOCUS_MISMATCH") }
        // A view that draws itself has no accessibility element. The focus is then the window, or nothing.
        guard let field = AX.value(app, kAXFocusedUIElementAttribute, as: AXUIElement.self) else { return }
        guard Windows.belongs(field, to: number), AX.role(field) != kAXSecureTextFieldSubrole,
              AX.value(field, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole
        else { throw DesktopError("FOCUS_MISMATCH") }
    }

    /// Menu commands that reach beyond the task's app: the Apple menu, and hiding the user's other apps.
    private static let foreign: Set<String> = ["hideOtherApplications:", "unhideAllApplications:"]

    /// A sheet can be wider than its window.
    var sheets: [AXUIElement] { AX.children(element).filter { AX.role($0) == kAXSheetRole } }
    func covers(_ rect: CGRect) -> Bool { frame.contains(rect) || sheets.contains { AX.frame($0)?.contains(rect) == true } }

    func enumerate(in area: CGRect, menuBar: Bool = false) async -> (list: DesktopValue, controls: [String: AXUIElement]) {
        var found: [String: AXUIElement] = [:]
        var list: [DesktopValue] = []
        var visited = 0
        // All of it takes 0.1 s and more. A window of another task that turns up on the user's screen cannot wait that long.
        var since = mac.uptime
        func breathe() async {
            guard mac.uptime - since > 0.008 else { return }
            try? await Task.sleep(for: .milliseconds(1))
            since = mac.uptime
        }
        func menu(_ el: AXUIElement, path: String) async {
            for item in AX.children(el) where list.count < 400 {
                await breathe()
                let title = AX.title(item)
                guard !title.isEmpty, !Self.foreign.contains(AX.value(item, "AXIdentifier", as: String.self) ?? "") else { continue }
                let name = path + title, submenu = AX.children(item).first
                if let submenu { await menu(submenu, path: name + " > ") }
                else if AX.value(item, kAXEnabledAttribute, as: Bool.self) != false {
                    let id = UUID().uuidString
                    found[id] = item
                    list.append(.object(["control": .string(id), "role": .string(AX.role(item)), "title": .string(name), "actions": .array(["press"])]))
                }
            }
        }
        if menuBar {
            // The first menu is the Apple menu. It can shut down the user's Mac.
            guard let bar = AX.value(AXUIElementCreateApplication(pid), kAXMenuBarAttribute, as: AXUIElement.self) else { return (.array([]), [:]) }
            for top in AX.children(bar).dropFirst() where AX.title(top) != "Apple" { if let submenu = AX.children(top).first { await menu(submenu, path: AX.title(top) + " > ") } }
            return (.array(list), found)
        }
        // Ask what is at the open menu. In a large window the search below ends before it gets there.
        var menus: [AXUIElement] = []
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        for popup in Windows.popups(above: self, bound: []).values where Windows.isMenu(popup) {
            var next: AXUIElement?, top: AXUIElement?
            AXUIElementCopyElementAtPosition(app, Float(popup.frame.midX), Float(popup.frame.midY), &next)
            while let el = next {
                let role = AX.role(el)
                if role == kAXMenuRole { top = el } else if top != nil, role != kAXMenuItemRole { break }
                next = AX.value(el, kAXParentAttribute)
            }
            if let top, Windows.pid(of: top) == pid, !menus.contains(where: { CFEqual($0, top) }) { menus.append(top) }
        }
        for el in menus { await menu(el, path: "") }
        func walk(_ el: AXUIElement, depth: Int, within frame: CGRect) async {
            guard depth < 12, visited < 256 else { return }
            await breathe()
            visited += 1
            let role = AX.role(el)
            guard role != "AXWebArea", AX.value(el, kAXSubroleAttribute, as: String.self) != kAXSecureTextFieldSubrole else { return }
            // An open pop-up or context menu. It has its own window, which can extend past this one.
            if role == kAXMenuRole {
                if !menus.contains(where: { CFEqual($0, el) }) { await menu(el, path: "") }
                return
            }
            let frame = role == kAXSheetRole ? AX.frame(el) ?? frame : frame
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
                    found[id] = el
                    var item: DesktopFields = ["control": .string(id), "role": .string(role), "actions": .array(actions),
                        "frame": rect.offsetBy(dx: -area.minX, dy: -area.minY).desktopValue]
                    let title = AX.title(el)
                    if !title.isEmpty { item["title"] = .string(title) }
                    list.append(.object(item))
                }
            }
            for child in AX.children(el) where visited < 256 { await walk(child, depth: depth + 1, within: frame) }
        }
        // A sheet asks for an answer first.
        for sheet in sheets { await walk(sheet, depth: 1, within: frame) }
        for child in AX.children(element) where AX.role(child) != kAXSheetRole { await walk(child, depth: 1, within: frame) }
        return (.array(list), found)
    }

    func owns(_ field: AXUIElement) -> Bool {
        // Menus belong to the app, not to a window.
        AX.role(field) == kAXMenuItemRole ? Windows.pid(of: field) == pid : Windows.belongs(field, to: number)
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
    let owner: String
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
    /// The window that its app was told is active.
    var activatedWindow: Int?
    var activatedPID: pid_t?
    /// The run that this task was opened in. It has the display, and it cleans up at the end.
    var host: UUID?
    /// The window of the run that this task was opened for.
    var chosen: Chosen?
    struct Chosen: Codable, Equatable { let number: Int, pid: pid_t, birth: ProcessBirth }
    /// The apps of this run are told that they are active. See activateFront.
    var active = false
    /// The user locked the screen while the task was taking over its app. The same command goes on with it.
    var halfway: Halfway?
    struct Halfway { let operation: String, args: DesktopFields, selected: Int?, owned: Bool }
    /// Windows a borrowed app had, or opened for the user. Those it opened for the agent belong to the task.
    var known: Set<Int>?
    var adopted = Set<Int>()
    /// Its windows in the last run of Offstage. See Handover.
    var kept = Set<Int>()
    var lastInput = -TimeInterval.infinity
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
    /// The apps of a run, which tell when a window opens or moves.
    var watches: [pid_t: WindowWatch] = [:]
    /// When the others were last asked whether they can.
    var asked: [pid_t: TimeInterval] = [:]
    var asking = Set<pid_t>()
    /// When a window was last brought back on such a notice.
    var recalled: [Int: TimeInterval] = [:]
    /// Windows whose app knows where they are, and where the others were at the last look. See inform.
    var informed = Set<Int>()
    var unchecked: [Int: (frame: CGRect, looks: Int, silent: Int)] = [:]
    /// When each process of the task was first told to open windows here.
    var confined: [pid_t: TimeInterval] = [:]
    /// Its display is gone or unusable.
    var lost = false
    /// An app that adapts to a display change does not answer for a moment, or
    /// reports a window where WindowServer does not have it yet.
    var unsettled: TimeInterval?
    static let settling: TimeInterval = 3
    func stillSettling() -> Bool {
        let now = mac.uptime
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
    /// The user started it, so it is theirs.
    var keepsMovie = false
    var progress: TaskProgress?
    private var lastSpread = -TimeInterval.infinity
    /// The user opened Mission Control or looks at the desktop. WindowServer shows the windows elsewhere, and their apps know nothing of it.
    /// Afterwards they need up to 0.7 s to get back (26.6.2).
    func spread(_ rows: [Int: Windows.VisibleWindow]) -> Bool {
        if Windows.areSpread(on: display, rows) { lastSpread = mac.uptime }
        return mac.uptime - lastSpread < 2
    }
    /// A window that opened in the meantime is in its place.
    func displaced(_ rows: [Int: Windows.VisibleWindow]? = nil) -> Bool {
        guard let rows = rows ?? Windows.visibleWindowSnapshot(includingPanels: true), spread(rows) else { return false }
        return targets.values.contains { Windows.shown($0.number, as: $0.surface, in: rows)?.frame != $0.frame }
    }
    /// The button went down in this window and is still down.
    func drags(_ target: DesktopTarget) -> Bool { device?.pressed == true && pointerTarget == target.ref }
    /// Where the agent takes this window to be. The display itself can move without a difference to it.
    func place(_ target: DesktopTarget) -> CGPoint { CGPoint(x: target.frame.minX - initialArea.minX, y: target.frame.minY - initialArea.minY) }
    func toldPlaces() { for target in targets.values { target.told = place(target) } }
    /// Nobody took it away, even if a part of it is past the edge.
    func mostlyHere(_ target: DesktopTarget, _ rows: [Int: Windows.VisibleWindow]?) -> Bool {
        guard let frame = rows.flatMap({ Windows.shown(target.number, as: target.surface, in: $0)?.frame }) else { return false }
        return reach.contains(CGPoint(x: frame.midX, y: frame.midY))
    }
    /// False for the moment in which its app and WindowServer report different places.
    func agrees(_ target: DesktopTarget) throws -> Bool {
        let held = drags(target)
        do { try check(target, held: held) }
        catch let error as DesktopError where error.code == "STALE_TARGET" && !held && stillSettling() { return false }
        unsettled = nil
        return true
    }
    /// A drag keeps the place that WindowServer shows. During Mission Control that is not where the window is.
    func check(_ target: DesktopTarget, held: Bool) throws {
        if held, let rows = Windows.visibleWindowSnapshot(includingPanels: true), spread(rows),
           Windows.shown(target.number, as: target.surface, in: rows)?.frame != AX.frame(target.element) { throw DesktopError("STALE_TARGET") }
        try target.check(reach, held: held)
    }
    /// Where the agent saw open menus at its last look. A click of the user closes them.
    var menus: [CGRect] = []
    var lastAction = ""
    var manualWindow: Int?
    /// Generation of a controller-initiated handoff, cleared on local interaction.
    var controllerHandoff: Int?
    var lastScan: TimeInterval = 0
    var interruptions = 0
    var endedAt: TimeInterval?
    var scopePID: pid_t? { app?.processIdentifier }

    enum Scope: Codable, Equatable {
        case borrow(Int, pid_t, ProcessBirth)
        case launch(URL)
        case peer(URL)
        /// A command and everything it starts, however many processes. See RunMark.
        case run
    }
    /// How to recognize the processes of a run, and those found so far. A process stays in the run after its parent quit.
    var rules = FocusRules()
    private var strangers = Set<ProcessBirth>()
    func runs(_ pid: pid_t) -> Bool {
        guard case .run = scope, let birth = ProcessBirth(pid) else { return false }
        if rules.processes[pid] == birth { return true }
        if strangers.contains(birth) { return false }
        if rules.holds(pid, alone: true) { rules.processes[pid] = birth; return true }
        // A launch goes through other programs first.
        if Date().timeIntervalSince1970 - birth.started > 5 { strangers.insert(birth) }
        return false
    }
    init(id: UUID, name: String, screen: String, display: UInt32, area: CGRect, borrowed: Bool, scope: Scope,
         follow: Bool, title: String?, existing: Set<pid_t>, ttl: Double, opened: Date, now: Double, reservation: UUID? = nil,
         owner: String = UUID().uuidString + UUID().uuidString) {
        self.id = id
        self.owner = owner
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
              isConnected(display), CGDisplayIsMain(display) == 0,
              CGDisplayIsInMirrorSet(display) == 0, CGDisplayBounds(display).contains(initialArea),
              topology == Self.physical() else { throw DesktopError("DISPLAY_CHANGED") }
        guard mac.fences(display) else { throw DesktopError("POINTER_GUARD_UNAVAILABLE") }
    }
    /// Where a window of the task may be. A display is a little larger than its area, so a window
    /// slightly taller than the size asked for is still fully on it.
    static func reach(_ area: CGRect, on display: UInt32) -> CGRect {
        let full = CGDisplayBounds(display)
        return CGRect(x: area.minX, y: area.minY, width: max(area.width, full.maxX - area.minX), height: max(area.height, full.maxY - area.minY))
    }
    var reach: CGRect { Self.reach(initialArea, on: display) }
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
    /// A window changed its place by itself. Keys may be down, another window may be dragged, and a movie goes on.
    func follow(_ target: DesktopTarget, to frame: CGRect) {
        target.frame = frame
        if pointerTarget == target.ref { device?.follow(frame) }
        changeLayout(keepingMovie: true, keepingInput: true)
    }
    func changeLayout(keepingMovie: Bool = false, keepingInput: Bool = false) {
        if !keepingInput { releaseInput() }
        gate.invalidateLayout()
        menus.removeAll()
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
            if let host { out["run"] = .string(host.uuidString) }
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
