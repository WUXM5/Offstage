import AppKit
import ApplicationServices
import OffstagePlacement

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
    func number(of window: AXUIElement) -> Int
    func owner(of element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError
    func copy(_ attribute: CFString, of element: AXUIElement, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError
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
    func isMain(_ display: CGDirectDisplayID) -> boolean_t
    func isMirrored(_ display: CGDirectDisplayID) -> boolean_t
    func isBuiltin(_ display: CGDirectDisplayID) -> boolean_t
    @MainActor func workspace(_ display: CGDirectDisplayID, area: CGRect) -> OffstageWorkspace?
    func displayLoad() async -> DisplayLoad.Reading
    @MainActor func connect(width: Int, height: Int, isolatedTrial: Bool, agent: Bool) async throws -> any ConnectedDisplay
    /// The pointer cannot enter these displays.
    @MainActor func startFence(required: Bool) throws
    @MainActor func fences(_ display: CGDirectDisplayID) -> Bool
}

/// A virtual display that is connected now.
@MainActor protocol ConnectedDisplay: AnyObject {
    nonisolated var displayID: CGDirectDisplayID { get }
    var isolatedTrial: Bool { get }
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
    mac.copy(attribute, of: element, value)
}
@discardableResult
func AXUIElementSetAttributeValue(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
    mac.set(attribute, of: element, value)
}
@discardableResult
func AXUIElementIsAttributeSettable(_ element: AXUIElement, _ attribute: CFString, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
    mac.settable(attribute, of: element, answer)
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
func CGDisplayIsActive(_ display: CGDirectDisplayID) -> boolean_t { mac.isActive(display) }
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

    func windows(_ option: CGWindowListOption, _ relative: CGWindowID) -> CFArray? { CoreGraphics.CGWindowListCopyWindowInfo(option, relative) }
    func descriptions(_ windows: CFArray?) -> CFArray? { CoreGraphics.CGWindowListCreateDescriptionFromArray(windows) }
    func spaces(_ mask: Int32, of window: Int) -> [Int]? { Windows.spaces(mask, of: window) }
    func assign(_ pid: pid_t, to display: CGDirectDisplayID?) { Windows.assignSpace(pid, of: display) }
    func number(of window: AXUIElement) -> Int { Windows.number(of: window) }
    func owner(of element: AXUIElement, _ pid: UnsafeMutablePointer<pid_t>) -> AXError { ApplicationServices.AXUIElementGetPid(element, pid) }
    func copy(_ attribute: CFString, of element: AXUIElement, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
        ApplicationServices.AXUIElementCopyAttributeValue(element, attribute, value)
    }
    func set(_ attribute: CFString, of element: AXUIElement, _ value: CFTypeRef) -> AXError {
        ApplicationServices.AXUIElementSetAttributeValue(element, attribute, value)
    }
    func settable(_ attribute: CFString, of element: AXUIElement, _ answer: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        ApplicationServices.AXUIElementIsAttributeSettable(element, attribute, answer)
    }
    func perform(_ action: CFString, on element: AXUIElement) -> AXError { ApplicationServices.AXUIElementPerformAction(element, action) }

    func displays(_ limit: UInt32, _ ids: UnsafeMutablePointer<CGDirectDisplayID>?, _ count: UnsafeMutablePointer<UInt32>?) -> CGError {
        CoreGraphics.CGGetOnlineDisplayList(limit, ids, count)
    }
    var mainDisplay: CGDirectDisplayID { CoreGraphics.CGMainDisplayID() }
    func bounds(_ display: CGDirectDisplayID) -> CGRect { CoreGraphics.CGDisplayBounds(display) }
    func vendor(_ display: CGDirectDisplayID) -> UInt32 { CoreGraphics.CGDisplayVendorNumber(display) }
    func serial(_ display: CGDirectDisplayID) -> UInt32 { CoreGraphics.CGDisplaySerialNumber(display) }
    func isActive(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsActive(display) }
    func isMain(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsMain(display) }
    func isMirrored(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsInMirrorSet(display) }
    func isBuiltin(_ display: CGDirectDisplayID) -> boolean_t { CoreGraphics.CGDisplayIsBuiltin(display) }
    @MainActor func workspace(_ display: CGDirectDisplayID, area: CGRect) -> OffstageWorkspace? { .current(display: display, area: area) }
    func displayLoad() async -> DisplayLoad.Reading { await DisplayLoad.read() }
    @MainActor func connect(width: Int, height: Int, isolatedTrial: Bool, agent: Bool) async throws -> any ConnectedDisplay {
        try await VirtualScreen(width: width, height: height, isolatedTrial: isolatedTrial, agent: agent)
    }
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
