import AppKit
import ApplicationServices
import OffstagePlacement
import os
import Testing
@testable import OffstageKit

/// A Mac in memory: displays, apps and windows, and a clock that jumps to whatever happens next.
/// It is worth as much as its likeness to macOS. Add a behavior after it was seen on a real one, and say where it
/// differs. Pixels, real input and what WindowServer does under load stay in Tests/Regression.
final class FakeMac: Mac, @unchecked Sendable {
    final class Window {
        let number: Int, app: App, layer: Int, title: String
        /// Where its app has it, and where WindowServer shows it a moment later.
        var frame: CGRect, drawn: CGRect
        var minimized = false
        var dialog = false
        var identifier: String?
        /// Its app decides the size.
        var fixed = false
        /// Its app took it off the screen. WindowServer still shows it until the closing animation ends.
        fileprivate(set) var hidden = false, shown = true
        /// Accessibility does not list menus and similar windows.
        var listed: Bool { layer == 0 && !hidden }
        var element: AXUIElement { AXUIElementCreateApplication(reference) }
        fileprivate var reference: pid_t { 1_000_000 * pid_t(1 + elements) + pid_t(number) }
        fileprivate var elements = 0

        init(_ number: Int, _ app: App, _ frame: CGRect, layer: Int, title: String) {
            (self.number, self.app, self.frame, self.drawn, self.layer, self.title) = (number, app, frame, frame, layer, title)
        }
    }

    final class App: NSRunningApplication, @unchecked Sendable {
        let pid: pid_t, parent: pid_t, file: URL, born: Date
        unowned let mac: FakeMac
        /// Its main thread is busy: Accessibility gets no answer, and WindowServer still shows its windows.
        var hangs = false
        /// The window that has the keyboard, for tests that type.
        weak var key: Window?
        /// It hangs after so many more answers.
        var patience: Int?
        var ended = false
        /// It has no main loop, so Accessibility says at once that it cannot reach it.
        var mute = false
        fileprivate(set) var questions = 0
        fileprivate var bundle: String?
        /// When it registered as an app. A process has its number before that.
        fileprivate(set) var registered: TimeInterval?
        /// How long it takes from there through `NSApplication.init`. Nil without AppKit.
        fileprivate(set) var initializes: TimeInterval?

        init(_ pid: pid_t, _ file: URL, _ mac: FakeMac, parent: pid_t) {
            // The kernel counts in microseconds. Never round to a time before the task was opened.
            (self.pid, self.file, self.mac, self.parent, born) = (pid, file, mac, parent, Date().addingTimeInterval(0.001))
            super.init()
        }
        override var processIdentifier: pid_t { pid }
        override var isTerminated: Bool { ended }
        override var isFinishedLaunching: Bool { true }
        override var isActive: Bool { mac.front == pid }
        override var executableURL: URL? { file }
        override var bundleIdentifier: String? { bundle }
        override var localizedName: String? { file.lastPathComponent }
        override var activationPolicy: NSApplication.ActivationPolicy { .regular }
        override func terminate() -> Bool {
            MainActor.assumeIsolated { mac.quit(self) }
            return true
        }
    }

    @MainActor final class Display: ConnectedDisplay {
        nonisolated let displayID: CGDirectDisplayID
        nonisolated var bounds: CGRect { mac.screens[displayID] ?? .zero }
        let isolatedTrial: Bool
        var scale: Double { 2 }
        private(set) var backdrop: Backdrop?
        var backdropWindow: Int? { nil }
        var held: HeldScreen { HeldScreen(display: displayID, number: 1, agent: false, isolatedTrial: isolatedTrial, backdrop: backdrop?.text) }
        var lost: Bool { mac.screens[displayID] == nil }
        private nonisolated let mac: FakeMac

        init(_ id: CGDirectDisplayID, _ mac: FakeMac, isolatedTrial: Bool) {
            (displayID, self.mac, self.isolatedTrial) = (id, mac, isolatedTrial)
        }
        func setBackdrop(_ backdrop: Backdrop?) async throws { self.backdrop = backdrop }
        func menuBarHeight() async -> CGFloat { mac.menuBar }
        func remove() { mac.disconnect(displayID) }
    }

    private final class Watch {
        let activated: @MainActor (pid_t) -> Void, changed: @MainActor () -> Void
        init(_ activated: @escaping @MainActor (pid_t) -> Void, _ changed: @escaping @MainActor () -> Void) {
            (self.activated, self.changed) = (activated, changed)
        }
    }

    static let main: CGDirectDisplayID = 501
    var menuBar: CGFloat = 30
    // Code under test remembers windows and processes by number, so no two tests share one.
    private nonisolated(unsafe) static var lastPID: pid_t = 900_000
    private nonisolated(unsafe) static var lastWindow = 0

    private(set) var screens: [CGDirectDisplayID: CGRect] = [FakeMac.main: CGRect(x: 0, y: 0, width: 1512, height: 982)]
    /// Front to back.
    private(set) var stack: [Window] = []
    private var running: [App] = []
    private weak var watch: Watch?
    private var fenced = false
    private(set) var connections = 0
    /// The user's screens are asleep. macOS then calls every display inactive, and keeps those that are removed until they wake (26.6.2).
    var asleep = false { didSet { if !asleep { for id in removed { disconnect(id) }; removed = [] } } }
    private var removed = Set<CGDirectDisplayID>()
    /// Accessibility then shows one window for each app, without a number and in the role of an app. Its real ones are invalid (26.6.2).
    var locked: Bool {
        get { windowsGone && (DispatchTime.now() >= flagged || uptime >= noticed) }
        set { (windowsGone, flagged, noticed) = (newValue, .now(), uptime) }
    }
    /// The windows go first. macOS says why some milliseconds later (27.2). One wait for it is in real time, the other in this one.
    private var windowsGone = false, flagged = DispatchTime.now(), noticed: TimeInterval = 0
    /// The user locks the screen when an app has been asked this often about its windows.
    var locksAfter: Int?
    /// Windows of apps that had one on the next display before. macOS takes them there when it connects.
    var remembered: [Window] = []
    /// Displays that show the same as another one.
    var mirrored = Set<CGDirectDisplayID>()
    /// How long the main thread stood still because it waited for an app.
    private(set) var stalled: TimeInterval = 0
    var pointer: CGPoint? = CGPoint(x: 700, y: 400)
    var front: pid_t?
    var keyboard: pid_t? { front }

    init() { _ = FakeMac.oneThread }

    // MARK: Time

    private(set) var uptime: TimeInterval = 10_000
    private let started = ContinuousClock.Instant.now
    var instant: ContinuousClock.Instant { started + .seconds(uptime - 10_000) }
    private var alarms: [Int: (at: TimeInterval, ring: (Bool) -> Void)] = [:]
    private var lastAlarm = 0

    private func alarm(in seconds: TimeInterval, _ ring: @escaping (Bool) -> Void) -> Int {
        lastAlarm += 1
        alarms[lastAlarm] = (uptime + seconds, ring)
        return lastAlarm
    }

    func sleep(_ duration: Duration) async throws {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let id = OSAllocatedUnfairLock<Int?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (sleeper: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { return sleeper.resume(throwing: CancellationError()) }
                let number = alarm(in: seconds) { $0 ? sleeper.resume() : sleeper.resume(throwing: CancellationError()) }
                id.withLock { $0 = number }
            }
        } onCancel: {
            guard let number = id.withLock({ $0 }) else { return }
            self.alarms.removeValue(forKey: number)?.ring(false)
        }
    }

    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) { _ = alarm(in: seconds) { _ in work() } }

    /// Something an app does by itself, over and over.
    func every(_ seconds: TimeInterval, while going: @escaping () -> Bool, _ work: @escaping () -> Void) {
        guard going() else { return }
        work()
        after(seconds) { [weak self] in self?.every(seconds, while: going, work) }
    }

    /// Until everything that can run without the clock has run.
    @MainActor private func settle() async {
        var quiet = 0, seen = lastAlarm
        while quiet < 30 {
            await Task.yield()
            if seen == lastAlarm { quiet += 1 } else { (seen, quiet) = (lastAlarm, 0) }
        }
    }

    @MainActor private func step(until limit: TimeInterval = .infinity) -> Bool {
        guard let next = alarms.min(by: { ($0.value.at, $0.key) < ($1.value.at, $1.key) }), next.value.at <= limit else { return false }
        alarms[next.key] = nil
        uptime = max(uptime, next.value.at)
        next.value.ring(true)
        return true
    }

    @MainActor func pass(_ seconds: TimeInterval) async {
        let end = uptime + seconds
        await settle()
        while step(until: end) { await settle() }
        uptime = max(uptime, end)
    }

    /// Runs the clock for as long as the work takes.
    @MainActor func finish<T>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        var result: Result<T, Error>?
        Task { @MainActor in
            do { result = .success(try await work()) } catch { result = .failure(error) }
        }
        while true {
            await settle()
            if let result { return try result.get() }
            guard step() else { throw OffstageError("Nothing is left that could finish this") }
        }
    }

    /// Everything runs on the main thread in the order it was started. Otherwise `settle` could not know that a task on
    /// another thread is still under way, and results would depend on the load of the machine.
    private static let oneThread: Void = {
        typealias Original = @convention(thin) (UnownedJob) -> Void
        typealias Hook = @convention(thin) (UnownedJob, Original) -> Void
        let hook = dlsym(dlopen(nil, 0), "swift_task_enqueueGlobal_hook")!.assumingMemoryBound(to: Hook?.self)
        hook.pointee = { job, _ in MainActor.shared.enqueue(job) }
    }()

    // MARK: The user

    /// Typing keeps the user active for as long as it goes on, and for three seconds after.
    var typing = false { didSet { if oldValue { lastInput = uptime } } }
    private var lastInput = -TimeInterval.infinity
    var recentInput: Bool { typing || uptime - lastInput < 3 }
    var leftButtonDown: Bool { false }
    func secondsSince(_ input: CGEventType) -> TimeInterval { uptime }
    var accessibilityAllowed: Bool { true }
    var screenCaptureAllowed: Bool { true }

    // MARK: Apps

    var apps: [NSRunningApplication] { running.filter { $0.registered != nil } }
    func app(_ pid: pid_t) -> NSRunningApplication? { running.first { $0.pid == pid && $0.registered != nil } }
    /// Called when Offstage is about to start the guard.
    @MainActor var guardStarts: (() -> Void)?
    @MainActor var focusTool: URL? { guardStarts?(); return nil }

    @MainActor func launch(_ file: String, by parent: App? = nil, pid: pid_t? = nil, registersAfter delay: TimeInterval = 0, initializes: TimeInterval? = 0.012) -> App {
        if pid == nil { Self.lastPID += 1 }
        let app = App(pid ?? Self.lastPID, URL(fileURLWithPath: file), self, parent: parent?.pid ?? 1)
        app.initializes = initializes
        running.append(app)
        func register() {
            app.registered = uptime
            watch?.changed()
        }
        if delay == 0 { register() } else { after(delay) { MainActor.assumeIsolated { register() } } }
        return app
    }
    /// It takes the front, as if nothing held it back.
    @MainActor func activate(_ app: App) {
        front = app.pid
        watch?.activated(app.pid)
    }
    @MainActor func quit(_ app: App) {
        app.ended = true
        running.removeAll { $0 === app }
        stack.removeAll { $0.app === app }
        if front == app.pid { front = nil }
        watch?.changed()
    }
    @MainActor func watchApps(activated: @escaping @MainActor (pid_t) -> Void, changed: @escaping @MainActor () -> Void) -> AnyObject {
        let watch = Watch(activated, changed)
        self.watch = watch
        return watch
    }
    func processInfo(_ pid: pid_t, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
        guard flavor == PROC_PIDTBSDINFO, let app = running.first(where: { $0.pid == pid }) else { return 0 }
        var info = proc_bsdinfo()
        info.pbi_pid = UInt32(pid)
        info.pbi_ppid = UInt32(app.parent)
        info.pbi_uid = getuid()
        let born = app.born.timeIntervalSince1970
        info.pbi_start_tvsec = UInt64(born)
        info.pbi_start_tvusec = UInt64((born - floor(born)) * 1_000_000)
        buffer?.assumingMemoryBound(to: proc_bsdinfo.self).pointee = info
        return size
    }
    func processPath(_ pid: pid_t, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32 {
        guard let app = running.first(where: { $0.pid == pid }), let buffer else { return 0 }
        return Int32(strlcpy(buffer.assumingMemoryBound(to: CChar.self), app.file.path, Int(size)))
    }
    func kill(_ pid: pid_t, _ signal: Int32) -> Int32 {
        guard let app = running.first(where: { $0.pid == pid }) else { return -1 }
        MainActor.assumeIsolated { quit(app) }
        return 0
    }

    // MARK: Windows

    /// Opens in front of all others.
    @discardableResult
    func open(_ app: App, _ frame: CGRect, layer: Int = 0) -> Window {
        Self.lastWindow += 1
        let window = Window(Self.lastWindow, app, frame, layer: layer, title: "Window \(Self.lastWindow)")
        stack.insert(window, at: 0)
        return window
    }
    /// WindowServer put it on another display and did not tell the app. Windows without a title bar only (26.6.2, 27.2).
    @discardableResult
    func open(_ app: App, _ frame: CGRect, shownAt place: CGPoint) -> Window {
        let window = open(app, frame)
        window.drawn.origin = place
        return window
    }
    func close(_ window: Window) { stack.removeAll { $0 === window } }
    func hide(_ window: Window) {
        window.hidden = true
        after(0.12) { if window.hidden { window.shown = false } }
    }
    /// The window that comes back can be a new element for Accessibility. The VM showed both.
    func show(_ window: Window, newElement: Bool = false) {
        (window.hidden, window.shown) = (false, true)
        if newElement { window.elements += 1 }
    }

    private var curtain: App?
    /// The user opens Mission Control or looks at the desktop. WindowServer shows every window elsewhere or not at all, and its app does not know.
    @MainActor func spread(by bundle: String, layer: Int, to place: (CGRect) -> CGRect?, label: CGRect? = nil) {
        for window in stack { if let frame = place(window.frame) { window.drawn = frame } else { window.shown = false } }
        let system = launch("/bin/sh")
        system.bundle = bundle
        for bounds in screens.values { open(system, bounds, layer: layer) }
        if let label { open(system, label) }
        curtain = system
    }
    /// The windows take a moment to get back.
    @MainActor func gather() {
        curtain.map(quit)
        curtain = nil
        after(0.7) { [self] in for window in stack { (window.drawn, window.shown) = (window.frame, !window.hidden) } }
    }

    /// The user plugs in a monitor, and macOS moves the virtual displays with their windows.
    func plugIn(_ monitor: CGRect, moving distance: CGFloat) {
        for (id, bounds) in screens where id != Self.main {
            for window in stack where bounds.contains(window.frame) { place(window, window.frame.offsetBy(dx: distance, dy: 0)) }
            screens[id] = bounds.offsetBy(dx: distance, dy: 0)
        }
        screens[77] = monitor
    }
    /// The app reports the new frame at once, WindowServer a moment later.
    func place(_ window: Window, _ frame: CGRect) {
        guard window.frame != frame else { return }
        window.frame = frame
        after(0.015) { window.drawn = window.frame }
    }

    private func describe(_ windows: [Window]) -> CFArray {
        windows.map { w -> [String: Any] in
            [kCGWindowNumber as String: w.number, kCGWindowOwnerPID as String: w.app.pid, kCGWindowLayer as String: w.layer,
             kCGWindowAlpha as String: 1.0, kCGWindowIsOnscreen as String: w.shown && !w.minimized, kCGWindowBounds as String: w.drawn.dictionaryRepresentation]
        } as CFArray
    }
    func windows(_ option: CGWindowListOption, _ relative: CGWindowID) -> CFArray? {
        if option.contains(.optionIncludingWindow) { return describe(stack.filter { $0.number == Int(relative) }) }
        return describe(option.contains(.optionOnScreenOnly) ? stack.filter { $0.shown && !$0.minimized } : stack)
    }
    func descriptions(_ windows: CFArray?) -> CFArray? {
        guard let windows else { return nil }
        let numbers = (0..<CFArrayGetCount(windows)).map { Int(bitPattern: CFArrayGetValueAtIndex(windows, $0)) }
        return describe(stack.filter { numbers.contains($0.number) })
    }
    func spaces(_ mask: Int32, of window: Int) -> [Int]? { stack.contains { $0.number == window } ? [1] : [] }
    /// Ports that WindowServer keeps although the process quits: one for each that is assigned before it is through with
    /// `NSApplication.init` (26.6.2). Where its windows open is not modeled, that is up to the test.
    private(set) var keptPorts = Set<pid_t>()
    /// When each process was first assigned to a display, counted from its launch.
    private(set) var assigned: [pid_t: TimeInterval] = [:]
    func assign(_ pid: pid_t, to display: CGDirectDisplayID?) { if display != nil { assign(pid, at: uptime) } }
    private func assign(_ pid: pid_t, at time: TimeInterval) {
        guard let app = running.first(where: { $0.pid == pid }), let registered = app.registered else { return }
        let age = time - registered
        if let needs = app.initializes, time < registered + needs { keptPorts.insert(pid) }
        if assigned[pid] == nil { assigned[pid] = age }
    }
    /// Those on another thread. They go on while the main thread waits for an app.
    private var assignments: [(pid: pid_t, at: TimeInterval)] = []
    func assignable(_ pid: pid_t) -> Bool {
        guard let app = running.first(where: { $0.pid == pid }), let registered = app.registered, let needs = app.initializes else { return false }
        return uptime >= registered + needs
    }
    func assignSoon(_ pid: pid_t, to display: CGDirectDisplayID) {
        guard let app = running.first(where: { $0.pid == pid }) else { return }
        let end = uptime + 1, ready = app.registered.flatMap { registered in app.initializes.map { registered + $0 } } ?? end
        assignments.append((pid, min(end, max(uptime, ready))))
        after(assignments.last!.at - uptime) { self.assign(until: self.uptime) }
    }
    private func assign(until time: TimeInterval) {
        for item in assignments where item.at <= time { assign(item.pid, at: item.at) }
        assignments.removeAll { $0.at <= time }
    }

    private enum Found { case app(App), window(Window), nothing, busy }
    private func find(_ element: AXUIElement) -> Found {
        var pid: pid_t = 0
        ApplicationServices.AXUIElementGetPid(element, &pid)
        let window = stack.first { $0.reference == pid }
        if window != nil, let left = locksAfter {
            locksAfter = left > 0 ? left - 1 : nil
            if left == 0 { (windowsGone, flagged, noticed) = (true, .now() + .milliseconds(5), uptime + 0.005) }
        }
        guard let app = window?.app ?? running.first(where: { $0.pid == pid }) else { return .nothing }
        if let left = app.patience {
            app.patience = left > 0 ? left - 1 : nil
            app.hangs = left == 0
        }
        if app.hangs {
            // The caller waits for its timeout, and nothing else on its thread runs.
            assign(until: uptime + 0.25)
            uptime += 0.25
            stalled += 0.25
            return .busy
        }
        if windowsGone, window != nil { return .nothing }
        return window.map(Found.window) ?? .app(app)
    }
    func number(of window: AXUIElement) -> Int {
        if case .window(let w) = find(window) { return w.number }
        return 0
    }
    func answers(_ pid: pid_t) async -> Bool {
        while let app = running.first(where: { $0.pid == pid }), app.hangs {
            guard (try? await sleep(.milliseconds(50))) != nil else { return true }
        }
        return true
    }
    func isReady(_ pid: pid_t) async -> Bool {
        guard let app = running.first(where: { $0.pid == pid }) else { return false }
        app.questions += 1
        let end = uptime + 1
        while app.hangs, uptime < end { try? await sleep(.milliseconds(50)) }
        return !app.mute && !app.hangs && !app.ended
    }
    /// The element itself knows this. It works while the app hangs.
    func owner(of element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError {
        let status = ApplicationServices.AXUIElementGetPid(element, pid)
        if let window = stack.first(where: { $0.reference == pid.pointee }) { pid.pointee = window.app.pid }
        return status
    }
    func copy(_ attribute: CFString, of element: AXUIElement, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
        let found = find(element)
        if case .app(let app) = found { app.questions += 1; if app.mute { return .cannotComplete } }
        return answer(attribute, found, value)
    }
    private func answer(_ attribute: CFString, _ found: Found, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
        switch found {
        case .nothing: return .invalidUIElement
        case .busy: return .cannotComplete
        case .app(let app):
            switch attribute as String {
            case kAXRoleAttribute: value.pointee = kAXApplicationRole as CFString
            case kAXFocusedWindowAttribute where app.key != nil: value.pointee = app.key?.element
            case kAXWindowsAttribute: value.pointee = (windowsGone ? [AXUIElementCreateApplication(app.pid)] : stack.filter { $0.app === app && $0.listed }.map(\.element)) as CFArray
            default: return .attributeUnsupported
            }
        case .window(let w):
            var origin = w.frame.origin, size = w.frame.size
            switch attribute as String {
            case kAXRoleAttribute: value.pointee = kAXWindowRole as CFString
            case kAXSubroleAttribute: value.pointee = (w.dialog ? kAXDialogSubrole : kAXStandardWindowSubrole) as CFString
            case kAXTitleAttribute: value.pointee = w.title as CFString
            case kAXPositionAttribute: value.pointee = AXValueCreate(.cgPoint, &origin)
            case kAXSizeAttribute: value.pointee = AXValueCreate(.cgSize, &size)
            case kAXMinimizedAttribute: value.pointee = w.minimized as CFBoolean
            case kAXModalAttribute: value.pointee = w.dialog as CFBoolean
            case kAXIdentifierAttribute:
                guard let identifier = w.identifier else { return .noValue }
                value.pointee = identifier as CFString
            case kAXChildrenAttribute: value.pointee = [] as CFArray
            default: return .attributeUnsupported
            }
        }
        return .success
    }
    /// The app answers all of them at once.
    func copy(_ attributes: CFArray, of element: AXUIElement, _ values: UnsafeMutablePointer<CFArray?>) -> AXError {
        let found = find(element)
        switch found {
        case .nothing: return .invalidUIElement
        case .busy: return .cannotComplete
        case .app(let app): app.questions += 1; if app.mute { return .cannotComplete }
        case .window: break
        }
        values.pointee = (attributes as! [CFString]).map { attribute -> CFTypeRef in
            var value: CFTypeRef?, missing = AXError.attributeUnsupported
            return answer(attribute, found, &value) == .success ? value! : AXValueCreate(.axError, &missing)!
        } as CFArray
        return .success
    }
    func set(_ attribute: CFString, of element: AXUIElement, _ value: CFTypeRef) -> AXError {
        switch find(element) {
        case .nothing: return .invalidUIElement
        case .busy: return .cannotComplete
        case .app: return .attributeUnsupported
        case .window(let w):
            var frame = w.frame
            switch attribute as String {
            case kAXPositionAttribute: AXValueGetValue(value as! AXValue, .cgPoint, &frame.origin)
            case kAXSizeAttribute:
                guard !w.fixed else { return .failure }
                AXValueGetValue(value as! AXValue, .cgSize, &frame.size)
            case kAXMinimizedAttribute: w.minimized = value as! Bool
            default: return .attributeUnsupported
            }
            place(w, frame)
            return .success
        }
    }
    func settable(_ attribute: CFString, of element: AXUIElement, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        guard case .window(let w) = find(element) else { return .cannotComplete }
        answer.pointee = DarwinBoolean([kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute].contains(attribute as String) &&
                                       !(w.fixed && attribute as String == kAXSizeAttribute))
        return .success
    }
    func perform(_ action: CFString, on element: AXUIElement) -> AXError { .actionUnsupported }

    // MARK: Displays

    func displays(_ limit: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
        let all = screens.keys.sorted()
        if let ids { for (i, id) in all.prefix(Int(limit)).enumerated() { ids[i] = id } }
        count?.pointee = UInt32(ids == nil ? all.count : min(all.count, Int(limit)))
        return .success
    }
    var mainDisplay: CGDirectDisplayID { Self.main }
    func bounds(_ display: CGDirectDisplayID) -> CGRect { screens[display] ?? .zero }
    func vendor(_ display: CGDirectDisplayID) -> UInt32 { display == Self.main ? 0x610 : 0x7664 }
    func serial(_ display: CGDirectDisplayID) -> UInt32 { display }
    func isActive(_ display: CGDirectDisplayID) -> boolean_t { screens[display] == nil ? ~0 : asleep ? 0 : 1 }
    func isAsleep(_ display: CGDirectDisplayID) -> boolean_t { screens[display] == nil ? ~0 : asleep ? 1 : 0 }
    func isMain(_ display: CGDirectDisplayID) -> boolean_t { display == Self.main ? 1 : 0 }
    func isMirrored(_ display: CGDirectDisplayID) -> boolean_t { mirrored.contains(display) ? 1 : 0 }
    func isBuiltin(_ display: CGDirectDisplayID) -> boolean_t { display == Self.main ? 1 : 0 }
    @MainActor func workspace(_ display: CGDirectDisplayID, area: CGRect) -> OffstageWorkspace? {
        guard let bounds = screens[display], display != Self.main, bounds.contains(area) else { return nil }
        // AppKit counts from the bottom.
        let screen = CGRect(origin: .zero, size: bounds.size)
        return OffstageWorkspace(display: display, bounds: bounds, screen: screen,
                                 visible: CGRect(x: 0, y: 0, width: screen.width, height: screen.height - menuBar),
                                 area: area, scale: 2, pixels: CGSize(width: bounds.width * 2, height: bounds.height * 2))
    }
    /// How busy ColorSync is, as a share of one core.
    var colorShare = 0.0 { willSet { (colorUsed, colorSince) = (displayLoadNow.used, uptime) } }
    private var colorUsed = 0.0, colorSince = 10_000.0
    var threads = 32
    private var displayLoadNow: DisplayLoad.Reading {
        .init(color: colorShare * 100, used: colorUsed + colorShare * (uptime - colorSince), threads: threads)
    }
    func displayLoad() async -> DisplayLoad.Reading { displayLoadNow }
    /// Seconds ColorSync takes for each display, and more for each one on record.
    var colorTime = 0.001
    var old = 0, mayClear = false
    func displayRound() async -> DisplayLoad.Round { .init(displays: screens.count, seconds: Double(screens.count) * colorTime * (1 + 0.2 * Double(old))) }
    var ports: Int? = 1_000
    func serverPorts() async -> Int? { ports }
    func oldDisplays() async -> Int? { mayClear ? old : nil }
    func clearOldDisplays() async -> Bool { old = 0; return true }
    /// Each display touches the one before it at a corner, as `DisplayLayout` places them.
    @MainActor func connect(width: Int, height: Int, isolatedTrial: Bool, agent: Bool) async throws -> any ConnectedDisplay {
        try await sleep(.milliseconds(900))
        connections += 1
        if agent { fenced = true }
        let id = Self.main + CGDirectDisplayID(connections), all = screens.values
        screens[id] = CGRect(x: all.map(\.maxX).max()!, y: all.map(\.maxY).max()!, width: CGFloat(width), height: CGFloat(height))
        for window in remembered { place(window, CGRect(origin: CGPoint(x: screens[id]!.minX + 120, y: screens[id]!.minY + 90), size: window.frame.size)) }
        remembered = []
        return Display(id, self, isolatedTrial: isolatedTrial)
    }
    /// macOS moves the windows of a lost display to the main one.
    fileprivate func disconnect(_ id: CGDirectDisplayID) {
        guard !asleep else { removed.insert(id); return }
        guard let lost = screens.removeValue(forKey: id) else { return }
        for window in stack where lost.intersects(window.frame) {
            place(window, window.frame.offsetBy(dx: -lost.minX, dy: -lost.minY))
        }
    }
    /// The process that has them ended.
    func loseDisplays() { for id in screens.keys where id != Self.main { disconnect(id) } }
    @MainActor func reconnect(_ held: HeldScreen) -> (any ConnectedDisplay)? {
        screens[held.display].map { _ in Display(held.display, self, isolatedTrial: held.isolatedTrial) }
    }
    @MainActor func startFence(required: Bool) throws { fenced = true }
    @MainActor func fences(_ display: CGDirectDisplayID) -> Bool { fenced && PointerLayout.now(owned: Set(screens.keys).subtracting([Self.main])).hides(display) }
}
