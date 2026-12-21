// Compile with swiftc -parse-as-library. Only run in a disposable, logged-in
// Apple VM. Standalone mode requires a stopped install. The preview mode
// runs inside the installed-app suite with a known foreground test editor.
import AppKit
import ApplicationServices

@main
struct MenuVisibility {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static let appURL = URL(fileURLWithPath: "/Applications/Offstage.app")
    static let bundleID = "io.github.wuxm5.vdrec"

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func icon(_ pid: pid_t) -> CGPoint? {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = attribute(app, "AXExtrasMenuBar"),
              let items = attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
              items.count == 1 else { return nil }
        return center(items[0])
    }

    static func center(_ element: AXUIElement) -> CGPoint? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let xy = attribute(element, kAXPositionAttribute),
              let wh = attribute(element, kAXSizeAttribute),
              AXValueGetValue(xy as! AXValue, .cgPoint, &origin),
              AXValueGetValue(wh as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
        else { return nil }
        let point = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        return CGDisplayBounds(CGMainDisplayID()).contains(point) ? point : nil
    }

    // AX can report a key window even when WindowServer has never displayed it.
    static func visible(_ pid: pid_t) throws -> Bool {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] else { throw Failure("Missing window census") }
        return rows.contains { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  let alpha = row[kCGWindowAlpha as String] as? Double else { return false }
            return abs(rect.width - 344) < 12 && rect.height > 80 && alpha > 0.8 &&
                CGDisplayBounds(CGMainDisplayID()).contains(CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    @MainActor static func click(_ point: CGPoint, hold: Int = 80) async throws {
        for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point,
                                      mouseButton: .left) else { throw Failure("Cannot generate click") }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
            if kind == .mouseMoved { try await Task.sleep(for: .milliseconds(50)) }
            if kind == .leftMouseDown { try await Task.sleep(for: .milliseconds(hold)) }
        }
    }

    @MainActor static func typeKey(_ code: CGKeyCode, in seat: NSRunningApplication) async throws {
        for down in [true, false] {
            guard seat.isActive, let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            else { throw Failure("Lost the foreground fixture") }
            e.flags = []
            e.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @MainActor static func drag(_ start: CGPoint, by delta: CGVector, seat: NSRunningApplication) async throws {
        func post(_ kind: CGEventType, _ t: CGFloat) throws {
            let point = CGPoint(x: start.x + t * delta.dx, y: start.y + t * delta.dy)
            guard CGDisplayBounds(CGMainDisplayID()).contains(point),
                  let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point,
                                      mouseButton: .left) else { throw Failure("Invalid preview drag") }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        try post(.mouseMoved, 0)
        try await Task.sleep(for: .milliseconds(70))
        try post(.leftMouseDown, 0)
        do {
            for step in 1...12 {
                try await Task.sleep(for: .milliseconds(22))
                try post(.leftMouseDragged, CGFloat(step) / 12)
                // The system drag loop can drop keys even while the editor remains active.
                if step.isMultiple(of: 3), step < 12 {
                    try await typeKey(CGKeyCode(step / 3 - 1), in: seat) // a, s, d
                }
            }
            try post(.leftMouseUp, 1)
        } catch {
            try? post(.leftMouseUp, 0)
            throw error
        }
        try await Task.sleep(for: .milliseconds(280))
    }

    static func find(_ node: AXUIElement, _ key: String, _ value: String, depth: Int = 0) -> AXUIElement? {
        guard depth < 16 else { return nil }
        if attribute(node, key) as? String == value { return node }
        for child in attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let match = find(child, key, value, depth: depth + 1) { return match }
        }
        return nil
    }

    /// An invisible menu can keep receiving typing even if the foreground
    /// process never changed. Verify the characters in the exact fixture.
    @MainActor static func preview(_ pid: pid_t) async throws {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard apps.count == 1, let app = apps.first, app.bundleURL?.path == appURL.path,
              let seat = NSWorkspace.shared.frontmostApplication, seat.processIdentifier == pid,
              seat.executableURL?.lastPathComponent == "DesktopProbe",
              let editor = find(AXUIElementCreateApplication(pid), kAXRoleAttribute, kAXTextAreaRole),
              let before = attribute(editor, kAXValueAttribute) as? String,
              let point = icon(app.processIdentifier), try !visible(app.processIdentifier)
        else { throw Failure("Expected the foreground fixture and one idle menu") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        func button(_ identifier: String) async throws -> CGPoint {
            for _ in 0..<30 {
                for window in attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                    if let item = find(window, kAXIdentifierAttribute, identifier), let p = center(item) { return p }
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            throw Failure("Missing button " + identifier)
        }
        try await click(point)
        try await Task.sleep(for: .milliseconds(450))
        guard try visible(app.processIdentifier), seat.isActive else { throw Failure("Menu did not open") }
        try await click(button("agent.preview"))
        try await Task.sleep(for: .milliseconds(600))
        var close = try await button("notice.monitor.close")
        guard try !visible(app.processIdentifier), seat.isActive else { throw Failure("Menu did not dismiss") }
        // Use the close button as a stable landmark. Exercise both the title
        // and the read-only surface, and verify that the window actually moves.
        var expected = before
        let clipboard = NSPasteboard.general.changeCount
        for offset: CGFloat in [0, 90] {
            let start = CGPoint(x: close.x + 95, y: close.y + offset)
            let delta = CGVector(dx: -72, dy: 24)
            try await drag(start, by: delta, seat: seat)
            expected += "asd"
            let moved = try await button("notice.monitor.close")
            guard seat.isActive, abs(moved.x - close.x - delta.dx) < 5, abs(moved.y - close.y - delta.dy) < 5,
                  let pointer = CGEvent(source: nil)?.location,
                  abs(pointer.x - start.x - delta.dx) < 2, abs(pointer.y - start.y - delta.dy) < 2
            else { throw Failure("Preview drag changed the pointer path, missed its destination or stole focus") }
            guard attribute(editor, kAXValueAttribute) as? String == expected
            else { throw Failure("Foreground typing lost during a preview drag") }
            close = moved
        }
        for code: CGKeyCode in [0, 1, 2] { try await typeKey(code, in: seat) }
        try await Task.sleep(for: .milliseconds(180))
        guard attribute(editor, kAXValueAttribute) as? String == expected + "asd",
              clipboard == NSPasteboard.general.changeCount
        else { throw Failure("Typing or clipboard changed after the preview drag") }
        try await click(close)
        print("Passed menu preview, dragging and foreground typing")
    }

    @MainActor static func check(hidden: Bool) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = hidden
        config.addsToRecentItems = false
        config.allowsRunningApplicationSubstitution = false
        let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        guard app.bundleURL?.path == appURL.path, app.bundleIdentifier == bundleID else {
            throw Failure("Unexpected application")
        }
        let pid = app.processIdentifier
        defer { if !app.isTerminated { app.terminate() } }
        for _ in 0..<60 {
            if icon(pid) != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(500))
        guard !app.isActive, try !visible(pid) else { throw Failure("Panel appeared at launch") }
        for (index, hold) in [80, 80, 150, 90, 350, 100].enumerated() {
            guard !app.isTerminated, let point = icon(pid) else { throw Failure("Missing status item") }
            try await click(point, hold: hold)
            let expected = index.isMultiple(of: 2)
            for _ in 0..<40 {
                if try visible(pid) == expected { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(500))
            guard !app.isTerminated, !app.isActive, try visible(pid) == expected else {
                throw Failure("hidden=\(hidden) click=\(index+1) expected visible=\(expected) without activation")
            }
        }
        guard app.terminate() else { throw Failure("Could not quit test instance") }
        for _ in 0..<50 {
            if app.isTerminated { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard app.isTerminated else { throw Failure("Test instance still running") }
        print("Passed hidden=\(hidden) opens=3 closes=3")
    }

    @MainActor static func main() async {
        do {
            var model = [CChar](repeating: 0, count: 128)
            var length = model.count
            guard sysctlbyname("hw.model", &model, &length, nil, 0) == 0,
                  String(cString: model).hasPrefix("VirtualMac"),
                  AXIsProcessTrusted(), CGPreflightPostEventAccess(),
                  Bundle(url: appURL)?.bundleIdentifier == bundleID
            else { throw Failure("Requires a disposable VM with Offstage and input access") }
            if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--preview",
               let pid = pid_t(CommandLine.arguments[2]) {
                try await preview(pid)
                return
            }
            guard CommandLine.arguments.count == 1,
                  NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
            else { throw Failure("Requires a disposable Mac VM, a stopped installation and input access") }
            try await check(hidden: false)
            try await check(hidden: true)
        } catch {
            print("Failed \(error)")
            exit(1)
        }
    }
}
