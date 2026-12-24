import AppKit
import Security

/// Background launch is an explicit, versioned capability. Never retry a
/// failed launch with the visible-then-move path.
enum DesktopAdapter: String {
    case ordinary, hidden, chrome

    static func appURL(_ args: DesktopFields) throws -> URL {
        let path = try args.string("app", limit: 4096)
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard path.hasPrefix("/"), url.pathExtension == "app", Bundle(url: url)?.executableURL != nil
        else { throw DesktopError("INVALID_SCOPE") }
        return url
    }

    static func supported(_ url: URL) -> Self? {
        switch url.path {
        case "/System/Applications/TextEdit.app", "/System/Applications/Calculator.app": return .hidden
        default: break
        }
        guard let app = Bundle(url: url), app.bundleIdentifier == "com.google.Chrome",
              let version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let major = version.split(separator: ".").first.flatMap({ Int($0) }), major >= 159,
              app.executableURL?.lastPathComponent == "Google Chrome" else { return nil }
        // A matching Info.plist alone does not identify an application.
        var code: SecStaticCode?, requirement: SecRequirement?
        let rule = #"anchor apple generic and identifier "com.google.Chrome" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement) == errSecSuccess
        else { return nil }
        return .chrome
    }

    static func select(_ url: URL, args: DesktopFields) throws -> Self {
        guard let match = supported(url), args["adapter"] == nil || args["adapter"]?.text == match.rawValue
        else { throw DesktopError("UNSUPPORTED_BACKGROUND") }
        return match
    }

    @MainActor
    func available(_ url: URL) -> Bool {
        self != .hidden || !NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.resolvingSymlinksInPath().path == url.path && !$0.isTerminated
        }
    }

    @MainActor
    static func preflight(_ args: DesktopFields) throws -> DesktopFields {
        let url = try appURL(args)
        let match = try? select(url, args: args)
        return ["supported": .bool(match != nil), "available": .bool(match?.available(url) == true),
                "adapter": match.map { .string($0.rawValue) } ?? .null,
                "newWindow": .bool(match == .chrome), "firstFrame": "unknown",
                "appPopupsIsolated": false, "systemUIIsolated": false,
                "fallback": false]
    }
}

extension DesktopService {
    /// The process must still be hidden when AX exposes every window.
    /// Check every rectangle before allowing the app to unhide.
    func revealHidden(_ cmd: DesktopRequest, _ s: DesktopSession) async throws {
        guard let app = s.app, let birth = s.process, let area = s.workspace?.usable else {
            throw DesktopError("BACKGROUND_LAUNCH_FAILED")
        }
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        let until = now + 4
        var placed: [Int: CGRect] = [:]
        var stable: TimeInterval?
        repeat {
            try validateConnection(cmd, s)
            guard ProcessBirth(pid) == birth, !app.isTerminated, !FrontProcess.holdsFront(pid) else { throw DesktopError("ISOLATION_BREACH") }
            guard let rows = Windows.visibleWindowSnapshot(includingPanels: true) else { throw DesktopError("WINDOW_CENSUS_FAILED") }
            guard !rows.values.contains(where: { $0.pid == pid }) else { throw DesktopError("BACKGROUND_LAUNCH_FAILED") }
            if app.isHidden, let windows = AX.value(root, kAXWindowsAttribute, as: [AXUIElement].self), !windows.isEmpty {
                guard s.follow || windows.count == 1 else { throw DesktopError("TARGET_AMBIGUOUS") }
                var frames = [Int: CGRect]()
                for window in windows {
                    let id = Windows.id(of: window)
                    // macOS 27 reports the hidden main document of TextEdit
                    // and Calculator as AXDialog until unhide. This exception
                    // permits hidden placement only, never capture or input.
                    let hiddenMain = windows.count == 1 && AX.role(window) == kAXWindowRole &&
                        AX.value(window, kAXSubroleAttribute, as: String.self) == kAXDialogSubrole &&
                        AX.value(window, kAXMainAttribute, as: Bool.self) == true &&
                        AX.value(window, kAXFocusedAttribute, as: Bool.self) == false
                    guard id > 0, Windows.pid(of: window) == pid, Windows.isNormal(window) || hiddenMain, !AX.isMinimized(window),
                          AX.value(window, kAXModalAttribute, as: Bool.self) == false,
                          AX.value(window, "AXFullScreen", as: Bool.self) != true,
                          !AX.children(window).contains(where: { AX.role($0) == kAXSheetRole }),
                          let original = AX.frame(window), !original.isEmpty,
                          original.width <= area.width, original.height <= area.height else { throw DesktopError("UNSAFE_DIALOG") }
                    var frame = original
                    if let prior = placed[id] { frame = prior }
                    else {
                        let step = CGFloat(frames.count % 5 * 24)
                        frame.origin = CGPoint(x: s.initialArea.minX + floor(min(area.maxX - frame.width, area.midX - frame.width/2 + step)),
                                               y: s.initialArea.minY + floor(min(area.maxY - frame.height, area.midY - frame.height/2 + step)))
                        AX.arrange(window, from: original, to: frame, resizable: false)
                    }
                    frames[id] = frame
                }
                if frames == placed, frames.count == windows.count,
                   windows.allSatisfy({ AX.frame($0) == placed[Windows.id(of: $0)] }) {
                    if let since = stable, now - since >= 0.18 {
                        try validateConnection(cmd, s)
                        guard app.isHidden, !FrontProcess.holdsFront(pid), ProcessBirth(pid) == birth else { throw DesktopError("BACKGROUND_LAUNCH_FAILED") }
                        _ = app.unhide()
                        let revealDeadline = now + 1.5
                        repeat {
                            try validateConnection(cmd, s)
                            guard !FrontProcess.holdsFront(pid), ProcessBirth(pid) == birth else { throw DesktopError("ISOLATION_BREACH") }
                            if !app.isHidden, let shown = AX.value(root, kAXWindowsAttribute, as: [AXUIElement].self),
                               shown.count == placed.count, shown.allSatisfy({ window in
                                   Windows.pid(of: window) == pid && Windows.isNormal(window) && !AX.isMinimized(window) &&
                                   placed[Windows.id(of: window)].map { frame in frame == AX.frame(window) } == true
                               }) { return }
                            try await Task.sleep(for: .milliseconds(40))
                        } while now < revealDeadline
                        throw DesktopError("UNSAFE_DIALOG")
                    }
                    if stable == nil { stable = now }
                } else { stable = nil }
                placed = frames
            } else { stable = nil }
            try await Task.sleep(for: .milliseconds(40))
        } while now < until
        throw DesktopError("BACKGROUND_LAUNCH_FAILED")
    }
}
