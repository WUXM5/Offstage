import AppKit
import ApplicationServices
import OffstagePlacement
import os

/// What tasks and displays ask of macOS. The app runs on `RealMac`. A test runs the same code on a desktop in memory,
/// where ten minutes pass at once and an app can misbehave on request.
protocol Mac: Sendable {
    // Time
    var uptime: TimeInterval { get }
    var instant: ContinuousClock.Instant { get }
    func sleep(_ duration: Duration) async throws

    // The user
    var accessibilityAllowed: Bool { get }
    var screenCaptureAllowed: Bool { get }
    var pointer: CGPoint? { get }
    /// Input within the last three seconds, or a mouse button that is down.
    var recentInput: Bool { get }
    var leftButtonDown: Bool { get }
    /// macOS hides all windows from Accessibility then. Each app has a single one without a number, in the role of an app, and those
    /// known from before are invalid until it is unlocked (26.6.2).
    /// It takes 0.1 ms to ask.
    var locked: Bool { get }
    func secondsSince(_ input: CGEventType) -> TimeInterval

    // Apps and processes
    var apps: [NSRunningApplication] { get }
    func app(_ pid: pid_t) -> NSRunningApplication?
    /// Until the result is released. `changed` is called when an app starts or quits.
    @MainActor func watchApps(activated: @escaping @MainActor (pid_t) -> Void, changed: @escaping @MainActor () -> Void) -> AnyObject
    func processInfo(_ pid: pid_t, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
    func processPath(_ pid: pid_t, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32
    func kill(_ pid: pid_t, _ signal: Int32) -> Int32
    var front: pid_t? { get }
    var keyboard: pid_t? { get }
    /// The program that keeps the task's apps from the front.
    @MainActor var focusTool: URL? { get }

    // Windows, as WindowServer and as their app describe them
    func windows(_ option: CGWindowListOption, _ relative: CGWindowID) -> CFArray?
    func descriptions(_ windows: CFArray?) -> CFArray?
    func spaces(_ mask: Int32, of window: Int) -> [Int]?
    func assign(_ pid: pid_t, to display: CGDirectDisplayID?)
    /// Whether the program is past the part of its start in which an assignment costs WindowServer a port. See DesktopSession.confine.
    func assignable(_ pid: pid_t) -> Bool
    /// As soon as it is. Does not need the main thread, which can be waiting for a busy app.
    func assignSoon(_ pid: pid_t, to display: CGDirectDisplayID)
    func number(of window: AXUIElement) -> Int
    /// Asks from a thread of its own, and waits for as long as the app takes.
    func answers(_ pid: pid_t) async -> Bool
    /// Whether it answers within a second. Asks from a thread of its own as well.
    func isReady(_ pid: pid_t) async -> Bool
    func owner(of element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError
    func copy(_ attribute: CFString, of element: AXUIElement, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError
    /// Several at once. The answer has an `AXValue` with the error for each one that the element does not have.
    func copy(_ attributes: CFArray, of element: AXUIElement, _ values: UnsafeMutablePointer<CFArray?>) -> AXError
    func set(_ attribute: CFString, of element: AXUIElement, _ value: CFTypeRef) -> AXError
    func settable(_ attribute: CFString, of element: AXUIElement, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError
    func perform(_ action: CFString, on element: AXUIElement) -> AXError

    // Displays
    func displays(_ limit: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError
    var mainDisplay: CGDirectDisplayID { get }
    func bounds(_ display: CGDirectDisplayID) -> CGRect
    func vendor(_ display: CGDirectDisplayID) -> UInt32
    func serial(_ display: CGDirectDisplayID) -> UInt32
    func isActive(_ display: CGDirectDisplayID) -> boolean_t
    func isAsleep(_ display: CGDirectDisplayID) -> boolean_t
    func isMain(_ display: CGDirectDisplayID) -> boolean_t
    func isMirrored(_ display: CGDirectDisplayID) -> boolean_t
    func isBuiltin(_ display: CGDirectDisplayID) -> boolean_t
    @MainActor func workspace(_ display: CGDirectDisplayID, area: CGRect) -> OffstageWorkspace?
    func displayLoad() async -> DisplayLoad.Reading
    func displayRound() async -> DisplayLoad.Round
    /// How many ports WindowServer has. See ServerPorts.
    func serverPorts() async -> Int?
    /// Offstage's displays that macOS remembers although they are gone. nil while Offstage may not clear them by itself.
    func oldDisplays() async -> Int?
    func clearOldDisplays() async -> Bool
    @MainActor func connect(width: Int, height: Int, isolatedTrial: Bool, agent: Bool) async throws -> any ConnectedDisplay
    /// A display that the last run of Offstage connected, and that is still there.
    @MainActor func reconnect(_ held: HeldScreen) -> (any ConnectedDisplay)?
    /// The pointer cannot enter these displays.
    @MainActor func startFence(required: Bool) throws
    @MainActor func fences(_ display: CGDirectDisplayID) -> Bool
}

/// A virtual display that is connected now.
@MainActor protocol ConnectedDisplay: AnyObject {
    nonisolated var displayID: CGDirectDisplayID { get }
    var isolatedTrial: Bool { get }
    var held: HeldScreen { get }
    /// The process that had it ended, and the display with it.
    var lost: Bool { get }
    nonisolated var bounds: CGRect { get }
    var scale: Double { get }
    var backdrop: Backdrop? { get }
    var backdropWindow: Int? { get }
    func setBackdrop(_ backdrop: Backdrop?) async throws
    func menuBarHeight() async -> CGFloat
    func remove()
}
extension VirtualScreen: ConnectedDisplay {}

enum MacContext { @TaskLocal static var current: any Mac = RealMac() }
var mac: any Mac { MacContext.current }

// MARK: Same names as the system's
//
// Inside this module these names mean the functions below, and not the ones of the SDK. Callers read as usual, and
// none can reach macOS past `mac` by accident. A new system call that tasks depend on belongs here as well.

func AXIsProcessTrusted() -> Bool { mac.accessibilityAllowed }
func CGPreflightScreenCaptureAccess() -> Bool { mac.screenCaptureAllowed }

@discardableResult
func AXUIElementCopyAttributeValue(_ element: AXUIElement, _ attribute: CFString, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    StuckApps.ask(element) { mac.copy(attribute, of: element, value) }
}
@discardableResult
func AXUIElementCopyMultipleAttributeValues(_ element: AXUIElement, _ attributes: CFArray, _ values: UnsafeMutablePointer<CFArray?>) -> AXError {
    StuckApps.ask(element) { mac.copy(attributes, of: element, values) }
}
@discardableResult
func AXUIElementSetAttributeValue(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
    // An app that is stuck still does this later, so send it anyway.
    StuckApps.ask(element, always: true) { mac.set(attribute, of: element, value) }
}
@discardableResult
func AXUIElementIsAttributeSettable(_ element: AXUIElement, _ attribute: CFString, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
    StuckApps.ask(element) { mac.settable(attribute, of: element, answer) }
}
@discardableResult
func AXUIElementPerformAction(_ element: AXUIElement, _ action: CFString) -> AXError { mac.perform(action, on: element) }
@discardableResult
func AXUIElementGetPid(_ element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError { mac.owner(of: element, pid) }

func CGWindowListCopyWindowInfo(_ option: CGWindowListOption, _ relative: CGWindowID) -> CFArray? { mac.windows(option, relative) }
func CGWindowListCreateDescriptionFromArray(_ windows: CFArray?) -> CFArray? { mac.descriptions(windows) }

@discardableResult
func CGGetOnlineDisplayList(_ limit: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
    mac.displays(limit, ids, count)
}
func CGMainDisplayID() -> CGDirectDisplayID { mac.mainDisplay }
func CGDisplayBounds(_ display: CGDirectDisplayID) -> CGRect { mac.bounds(display) }
func CGDisplayVendorNumber(_ display: CGDirectDisplayID) -> UInt32 { mac.vendor(display) }
func CGDisplaySerialNumber(_ display: CGDirectDisplayID) -> UInt32 { mac.serial(display) }
/// While the user's screens sleep, macOS calls every display inactive, virtual ones as well. It answers -1 for one that is gone (26.6.2), and boolean_t has no sign on Intel.
func isConnected(_ display: CGDirectDisplayID) -> Bool { mac.isActive(display) == 1 || mac.isAsleep(display) == 1 }
/// Apps go on and open windows. There are no pictures, and no display disconnects until they are awake.
var displaysAsleep: Bool { mac.isAsleep(CGMainDisplayID()) == 1 }
/// After something failed. The windows are gone a few milliseconds before macOS says that the screen is locked, up to 4 in 10 tries (27.2).
func screenJustLocked() -> Bool {
    for _ in 0..<50 {
        if mac.locked { return true }
        usleep(1_000)
    }
    return mac.locked
}
/// The same without holding up the main thread.
func screenJustLocked() async -> Bool { await waitUntil(0.05) { mac.locked } }
/// Windows cannot be moved, or displays disconnected. That waits until the user is back.
var userAway: Bool { displaysAsleep || mac.locked }
func CGDisplayIsMain(_ display: CGDirectDisplayID) -> boolean_t { mac.isMain(display) }
func CGDisplayIsInMirrorSet(_ display: CGDirectDisplayID) -> boolean_t { mac.isMirrored(display) }
func CGDisplayIsBuiltin(_ display: CGDirectDisplayID) -> boolean_t { mac.isBuiltin(display) }

@discardableResult
func proc_pidinfo(_ pid: Int32, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
    mac.processInfo(pid, flavor, argument, buffer, size)
}
@discardableResult
func proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32 { mac.processPath(pid, buffer, size) }
@discardableResult
func kill(_ pid: pid_t, _ signal: Int32) -> Int32 { mac.kill(pid, signal) }

extension Task where Success == Never, Failure == Never {
    static func sleep(for duration: Duration) async throws { try await mac.sleep(duration) }
    static func sleep(nanoseconds: UInt64) async throws { try await mac.sleep(.nanoseconds(Int64(nanoseconds))) }
}
extension ContinuousClock { static var now: Instant { mac.instant } }
extension ContinuousClock.Instant { static var now: Self { mac.instant } }

/// A question to an app whose main thread is stuck waits for its timeout. The questions come from Offstage's own main thread,
/// so one such app held up the commands of every task (3.3 s for one click, 2026-12-26). After the first timeout nobody asks it
/// again until it has answered on another thread.
enum StuckApps {
    private static let pids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    static func contains(_ pid: pid_t) -> Bool { pids.withLock { $0.contains(pid) } }
    static func contains(_ element: AXUIElement) -> Bool { contains(Windows.pid(of: element)) }

    static func ask(_ element: AXUIElement, always: Bool = false, _ question: () -> AXError) -> AXError {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = pid
        guard app > 0 else { return question() }
        guard always || !contains(app) else { return .cannotComplete }
        let start = mac.uptime, answer = question()
        // An app that quit or is still starting says so at once.
        guard answer == .cannotComplete, mac.uptime - start > 0.08, pids.withLock({ $0.insert(app).inserted }) else { return answer }
        Task {
            while !(await mac.answers(app)) { try? await Task.sleep(for: .milliseconds(200)) }
            pids.withLock { _ = $0.remove(app) }
        }
        return answer
    }
}

/// WindowServer takes a few milliseconds to list all windows (4.7 on a MacBook with 24 of them), and a single command looks a dozen
/// times. A list from the last 15 ms still holds, unless Offstage moved, pressed or sent something since.
struct RecentList<List> {
    static var lifetime: TimeInterval { 0.015 }
    private var last: (list: List, asked: TimeInterval)?
    private var dropped = -TimeInterval.infinity

    func list(at now: TimeInterval) -> List? { last.flatMap { now - $0.asked < Self.lifetime ? $0.list : nil } }
    /// Another thread can have asked before the change and get its answer after it.
    mutating func keep(_ list: List?, asked: TimeInterval) { if asked > max(dropped, last?.asked ?? dropped) { last = list.map { ($0, asked) } } }
    mutating func drop(at now: TimeInterval) { (last, dropped) = (nil, now) }
}

// MARK: The real one

struct RealMac: Mac {
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var instant: ContinuousClock.Instant {
        // `ContinuousClock.now` is the one above.
        func now<C: Clock>(_ clock: C) -> C.Instant { clock.now }
        return now(ContinuousClock())
    }
    func sleep(_ duration: Duration) async throws { try await ContinuousClock().sleep(for: duration) }

    var accessibilityAllowed: Bool { ApplicationServices.AXIsProcessTrusted() }
    var screenCaptureAllowed: Bool { CoreGraphics.CGPreflightScreenCaptureAccess() }
    var pointer: CGPoint? { CGEvent(source: nil)?.location }
    // Idle checks only use elapsed times and button state. They do not
    // observe events, read keys or require an input monitor.
    var recentInput: Bool {
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        return events.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < 3 } ||
            [.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    }
    var leftButtonDown: Bool { CGEventSource.buttonState(.combinedSessionState, button: .left) }
    var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true }
    func secondsSince(_ input: CGEventType) -> TimeInterval { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: input) }

    var apps: [NSRunningApplication] { NSWorkspace.shared.runningApplications }
    func app(_ pid: pid_t) -> NSRunningApplication? { NSRunningApplication(processIdentifier: pid) }
    @MainActor func watchApps(activated: @escaping @MainActor (pid_t) -> Void, changed: @escaping @MainActor () -> Void) -> AnyObject {
        AppWatch(activated: activated, changed: changed)
    }
    func processInfo(_ pid: pid_t, _ flavor: Int32, _ argument: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
        Darwin.proc_pidinfo(pid, flavor, argument, buffer, size)
    }
    func processPath(_ pid: pid_t, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32 { Darwin.proc_pidpath(pid, buffer, size) }
    func kill(_ pid: pid_t, _ signal: Int32) -> Int32 { Darwin.kill(pid, signal) }
    var front: pid_t? { FrontProcess.reported }
    var keyboard: pid_t? { FrontProcess.reportedKeyboard }
    @MainActor var focusTool: URL? { FocusGuard.tool }

    private static let visible = OSAllocatedUnfairLock(uncheckedState: RecentList<CFArray>())
    /// Something is about to change on screen.
    static func forgetWindows() { visible.withLockUnchecked { $0.drop(at: ProcessInfo.processInfo.systemUptime) } }

    func windows(_ option: CGWindowListOption, _ relative: CGWindowID) -> CFArray? {
        guard option == [.optionOnScreenOnly, .excludeDesktopElements], relative == 0 else { return CoreGraphics.CGWindowListCopyWindowInfo(option, relative) }
        let asked = uptime
        if let list = Self.visible.withLockUnchecked({ $0.list(at: asked) }) { return list }
        let list = CoreGraphics.CGWindowListCopyWindowInfo(option, relative)
        Self.visible.withLockUnchecked { $0.keep(list, asked: asked) }
        return list
    }
    func descriptions(_ windows: CFArray?) -> CFArray? { CoreGraphics.CGWindowListCreateDescriptionFromArray(windows) }
    func spaces(_ mask: Int32, of window: Int) -> [Int]? { Windows.spaces(mask, of: window) }
    func assign(_ pid: pid_t, to display: CGDirectDisplayID?) { Windows.assignSpace(pid, of: display) }
    func assignable(_ pid: pid_t) -> Bool {
        var threads = [UInt64](repeating: 0, count: 512)
        let size = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &threads, Int32(threads.count * MemoryLayout<UInt64>.stride))
        return threads.prefix(max(0, Int(size)) / MemoryLayout<UInt64>.stride).contains { thread in
            var info = proc_threadinfo()
            let size = Int32(MemoryLayout<proc_threadinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTHREADINFO, thread, &info, size) == size else { return false }
            return withUnsafeBytes(of: &info.pth_name) { $0.starts(with: Array("com.apple.NSEventThread".utf8)) }
        }
    }
    private static let assignments = DispatchQueue(label: "Offstage assignments", qos: .userInitiated)
    func assignSoon(_ pid: pid_t, to display: CGDirectDisplayID) {
        let end = uptime + DesktopSession.assignableWithin, birth = ProcessBirth(pid)
        @Sendable func look() {
            guard let birth, ProcessBirth(pid) == birth else { return }
            if assignable(pid) || uptime >= end { return Windows.assignSpace(pid, of: display) }
            Self.assignments.asyncAfter(deadline: .now() + 0.002, execute: look)
        }
        Self.assignments.async(execute: look)
    }
    func number(of window: AXUIElement) -> Int { Windows.number(of: window) }
    func answers(_ pid: pid_t) async -> Bool {
        await withCheckedContinuation { reply in
            DispatchQueue.global(qos: .userInitiated).async {
                let app = AXUIElementCreateApplication(pid), start = uptime
                AXUIElementSetMessagingTimeout(app, 5)
                var role: CFTypeRef?
                let answer = ApplicationServices.AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
                reply.resume(returning: answer != .cannotComplete || uptime - start < 1)
            }
        }
    }
    /// Many programs of a test run can start at once. Those that hang must not take every thread.
    private static let questions: OperationQueue = {
        let queue = OperationQueue()
        (queue.maxConcurrentOperationCount, queue.qualityOfService) = (16, .userInitiated)
        return queue
    }()
    func isReady(_ pid: pid_t) async -> Bool {
        await withCheckedContinuation { reply in
            Self.questions.addOperation {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 1)
                var role: CFTypeRef?
                reply.resume(returning: ApplicationServices.AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role) == .success)
            }
        }
    }
    func owner(of element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError { ApplicationServices.AXUIElementGetPid(element, pid) }
    func copy(_ attribute: CFString, of element: AXUIElement, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
        ApplicationServices.AXUIElementCopyAttributeValue(element, attribute, value)
    }
    func copy(_ attributes: CFArray, of element: AXUIElement, _ values: UnsafeMutablePointer<CFArray?>) -> AXError {
        ApplicationServices.AXUIElementCopyMultipleAttributeValues(element, attributes, [], values)
    }
    func set(_ attribute: CFString, of element: AXUIElement, _ value: CFTypeRef) -> AXError {
        defer { Self.forgetWindows() }
        return ApplicationServices.AXUIElementSetAttributeValue(element, attribute, value)
    }
    func settable(_ attribute: CFString, of element: AXUIElement, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        ApplicationServices.AXUIElementIsAttributeSettable(element, attribute, answer)
    }
    func perform(_ action: CFString, on element: AXUIElement) -> AXError {
        defer { Self.forgetWindows() }
        return ApplicationServices.AXUIElementPerformAction(element, action)
    }

    func displays(_ limit: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
        CoreGraphics.CGGetOnlineDisplayList(limit, ids, count)
    }
    var mainDisplay: CGDirectDisplayID { CoreGraphics.CGMainDisplayID() }
    func bounds(_ display: CGDirectDisplayID) -> CGRect { CoreGraphics.CGDisplayBounds(display) }
    func vendor(_ display: CGDirectDisplayID) -> UInt32 { CoreGraphics.CGDisplayVendorNumber(display) }
    func serial(_ display: CGDirectDisplayID) -> UInt32 { CoreGraphics.CGDisplaySerialNumber(display) }
    func isActive(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsActive(display) }
    func isAsleep(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsAsleep(display) }
    func isMain(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsMain(display) }
    func isMirrored(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsInMirrorSet(display) }
    func isBuiltin(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsBuiltin(display) }
    @MainActor func workspace(_ display: CGDirectDisplayID, area: CGRect) -> OffstageWorkspace? { .current(display: display, area: area) }
    func displayLoad() async -> DisplayLoad.Reading { await DisplayLoad.read() }
    func displayRound() async -> DisplayLoad.Round { await DisplayLoad.round() }
    func serverPorts() async -> Int? { await ServerPorts.read() }
    func oldDisplays() async -> Int? {
        guard CleanPermission.granted else { return nil }
        return await Task.detached { try? DisplayRegistry.gone().displays.count }.value
    }
    func clearOldDisplays() async -> Bool { await CleanPermission.clean() }
    @MainActor func connect(width: Int, height: Int, isolatedTrial: Bool, agent: Bool) async throws -> any ConnectedDisplay {
        try await VirtualScreen(width: width, height: height, isolatedTrial: isolatedTrial, agent: agent)
    }
    @MainActor func reconnect(_ held: HeldScreen) -> (any ConnectedDisplay)? { DisplayLink.current.map { VirtualScreen(held, link: $0) } }
    @MainActor func startFence(required: Bool) throws { try PointerFence.start(required: required) }
    @MainActor func fences(_ display: CGDirectDisplayID) -> Bool { PointerFence.protects(display) }
}

@MainActor
private final class AppWatch {
    private nonisolated(unsafe) let observer: NSObjectProtocol
    private let arrivals: NSKeyValueObservation

    init(activated: @escaping @MainActor (pid_t) -> Void, changed: @escaping @MainActor () -> Void) {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { notification in
            guard let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated { activated(pid) }
        }
        // An app registers before it draws its first window.
        arrivals = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            MainActor.assumeIsolated { changed() }
        }
    }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
}
