import AppKit
import OffstageKit
import OffstagePlacement

/// Separate processes for the foreground user and for the two native documents.
/// The editor is an ordinary NSTextView. Only the drag pad counts its own events.
private final class Pad: NSView {
    var downs = 0, drags = 0, ups = 0, modified = 0
    var dragsAt: [Int64] = []
    var scrolls = 0
    override func scrollWheel(with event: NSEvent) { scrolls += 1 }
    var last = NSPoint.zero
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        downs += 1
        if !event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty { modified += 1 }
    }
    override func mouseDragged(with event: NSEvent) {
        drags += 1
        dragsAt.append(Int64(Date().timeIntervalSince1970 * 1000))
    }
    override func mouseUp(with event: NSEvent) { ups += 1; last = event.locationInWindow }
    override func draw(_ dirtyRect: NSRect) { NSColor.systemTeal.setFill(); bounds.fill() }
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class Document {
    let window: NSWindow
    let editor: NSTextView
    let pad: Pad
    let pulse: NSView
    init(_ title: String, frame: CGRect) {
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        let bounds = window.contentView!.bounds
        editor = NSTextView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: 84))
        editor.isRichText = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isVerticallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = CGSize(width: bounds.width, height: .greatestFiniteMagnitude)
        pad = Pad(frame: NSRect(x: 0, y: 84, width: bounds.width, height: bounds.height - 84))
        pad.autoresizingMask = [.width, .height]
        pulse = NSView(frame: NSRect(x: 0, y: 0, width: 12, height: 12))
        pulse.wantsLayer = true
        window.contentView!.addSubview(pad)
        window.contentView!.addSubview(editor)
        pad.addSubview(pulse)
        window.makeFirstResponder(editor)
    }
    func summary() -> Report {
        ["id": window.windowNumber, "key": window.isKeyWindow, "first": window.firstResponder === editor,
         "text": editor.string, "downs": pad.downs, "drags": pad.drags, "dragsAt": pad.dragsAt, "ups": pad.ups, "scrolls": pad.scrolls,
         "modified": pad.modified, "lastX": pad.last.x, "lastY": window.frame.height - pad.last.y,
         "x": window.frame.minX, "y": NSScreen.screens[0].frame.maxY - window.frame.maxY,
         "width": window.frame.width, "height": window.frame.height]
    }
}

@MainActor
final class Fixture {
    private let seat: Bool
    private var documents: [Document] = []
    private var human: Human?
    private var losses = 0, activated = 0
    private var displayChanges = 0, foregroundGeometryChanges = 0
    private var displaySamples: [Report] = []

    private func displaySample() -> Report {
        let screens: [Report] = NSScreen.screens.map { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0
            return ["id": id, "frame": NSStringFromRect(CGDisplayBounds(id)), "visible": NSStringFromRect(screen.visibleFrame),
                    "scale": screen.backingScaleFactor, "main": CGDisplayIsMain(id) != 0]
        }
        return ["ms": Int(Date().timeIntervalSince1970 * 1000), "screens": screens]
    }
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var inputKeys = 0, releasedKeys = 0, modifiedKeys = 0, startDown = 0, startUp = 0
    private var keysAt: [Int64] = []
    private var firstFrame: CGRect?
    private var testScreen: CGRect?
    private var dialog: NSPanel?
    private var workspace: OffstageWorkspace?
    private var helper: Process?
    private var helperInput: Pipe?

    init(seat: Bool) { self.seat = seat }

    func show(background: Bool) throws {
        let visible = NSScreen.screens[0].visibleFrame
        if background {
            guard let number = ProcessInfo.processInfo.environment["TEST_DISPLAY"].flatMap(UInt32.init),
                  CGDisplayIsActive(number) != 0, CGDisplayIsMain(number) == 0,
                  CGDisplayVendorNumber(number) == 0x7664, CGDisplayModelNumber(number) == 0x7265,
                  let screen = NSScreen.screens.first(where: {
                      $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 == number
                  }) else { throw OffstageError("Expected the reserved test display") }
            testScreen = screen.frame
            if let json = ProcessInfo.processInfo.environment["TEST_WORKSPACE"] {
                let decoded = try JSONDecoder().decode(OffstageWorkspace.self, from: Data(json.utf8))
                guard decoded.display == number else { throw OffstageError("Wrong workspace") }
                workspace = decoded
            }
            let rect = CGRect(x: screen.frame.midX - 350, y: screen.frame.midY - 204, width: 700, height: 408)
            let doc = Document("Background workspace", frame: rect)
            // NSWindow can constrain the initializer's content rect to the
            // main screen. Set the outer frame while it is still invisible.
            doc.window.setFrame(doc.window.frameRect(forContentRect: rect), display: false)
            guard screen.frame.contains(doc.window.frame) else { throw OffstageError("Invalid initial window placement") }
            firstFrame = doc.window.frame
            documents = [doc]
        } else if seat {
            documents = [Document("Foreground editor", frame: visible.insetBy(dx: 20, dy: 40))]
        } else {
            documents = [Document("A", frame: CGRect(x: 40, y: 120, width: 490, height: 330))]
        }
        if !background {
            documents[0].window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            if e.type == .keyUp { self?.releasedKeys += 1; return e }
            self?.inputKeys += 1
            self?.keysAt.append(Int64(Date().timeIntervalSince1970 * 1000))
            if !e.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty { self?.modifiedKeys += 1 }
            return e
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
            object: documents[0].window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.losses += 1 }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activated += 1 }
        })
        if background {
            if let workspace {
                let w = documents[0].window
                try workspace.showInactive(w, at: CGRect(origin: CGPoint(x: 48, y: 60), size: w.frame.size))
                firstFrame = w.frame
            } else {
                documents[0].window.orderFrontRegardless()
            }
            documents[0].window.makeKey()
        }
        if seat {
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.displayChanges += 1
                    if self.displaySamples.count < 16 { self.displaySamples.append(self.displaySample()) }
                }
            })
            for note in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: note,
                    object: documents[0].window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.foregroundGeometryChanges += 1 }
                })
            }
        }
    }

    func run(_ c: Command) async throws -> Report {
        switch c.op {
        case "hideApp", "showApp":
            guard testScreen != nil, inGuest() else { throw OffstageError("Expected a guest peer") }
            if c.op == "hideApp" { NSApp.hide(nil) }
            else { NSApp.unhideWithoutActivation() }
            return ["hidden": NSApp.isHidden]
        case "hide", "delayed":
            guard testScreen != nil, let original = documents.first else { throw OffstageError("Expected a peer") }
            original.window.orderOut(nil)
            if c.op == "delayed" {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(800))
                    original.window.orderFrontRegardless()
                    original.window.makeKey()
                }
            }
            return ["window": original.window.windowNumber]
        case "show", "replace":
            guard testScreen != nil, let original = documents.first, !original.window.isVisible else { throw OffstageError("Hide the peer first") }
            if c.op == "replace" {
                let next = Document("Replacement", frame: original.window.frame)
                next.window.setFrame(original.window.frame, display: false)
                original.window.close()
                documents[0] = next
            }
            documents[0].window.orderFrontRegardless()
            documents[0].window.makeKey()
            return documents[0].summary()
        case "sibling", "outside", "outsideStubborn", "outsidePanel":
            guard inGuest(), testScreen != nil, documents.count == 1 else { throw OffstageError("Expected a guest peer") }
            let frame = CGRect(x: 80, y: 120, width: 490, height: 320)
            if c.op == "outsidePanel" {
                let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.level = .floating
                panel.setFrame(frame, display: false)
                panel.orderFrontRegardless()
                dialog = panel
                return ["id": panel.windowNumber]
            }
            let second = Document("Second peer document", frame: frame)
            if c.op == "sibling" {
                guard let workspace else { throw OffstageError("Missing workspace") }
                try workspace.showInactive(second.window, at: CGRect(x: 980, y: 160, width: 640, height: 420))
            } else {
                second.window.setFrame(frame, display: false)
                second.window.orderFrontRegardless()
            }
            if c.op == "outsideStubborn" {
                // An app that insists on its own position.
                Task { @MainActor [weak window = second.window] in
                    while let window {
                        window.setFrame(frame, display: true)
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
            documents.append(second)
            return second.summary()
        case "stealActivation", "stealPanel", "stealMenu":
            // Misbehave the way real applications do. None of these may
            // reach the foreground editor while a task is protected.
            guard inGuest(), let testScreen else { throw OffstageError("Expected a guest peer") }
            switch c.op {
            case "stealActivation":
                NSApp.activate(ignoringOtherApps: true)
                documents[0].window.makeKeyAndOrderFront(nil)
            case "stealPanel":
                let panel = KeyPanel(contentRect: CGRect(x: testScreen.minX + 60, y: testScreen.minY + 60, width: 260, height: 140),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.makeKeyAndOrderFront(nil)
                try await Task.sleep(for: .milliseconds(700))
                panel.close()
            default:
                // Open it from the run loop, like a click would. A menu tracked
                // inside a main queue job blocks accessibility requests too.
                RunLoop.main.perform { MainActor.assumeIsolated {
                    let menu = NSMenu()
                    menu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
                    menu.perform(#selector(NSMenu.cancelTracking), with: nil, afterDelay: 0.7, inModes: [.common])
                    menu.popUp(positioning: nil, at: NSPoint(x: 80, y: 80), in: self.documents[0].pad)
                } }
                try await Task.sleep(for: .milliseconds(900))
            }
            return ["active": NSApp.isActive]
        case "outsideHelper":
            guard inGuest(), testScreen != nil, helper == nil else { throw OffstageError("Expected an isolated peer") }
            let app = Process(), input = Pipe()
            app.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            app.arguments = ["peer"]
            app.standardInput = input
            app.standardOutput = FileHandle.nullDevice
            try app.run()
            helper = app
            helperInput = input
            try input.fileHandleForWriting.write(contentsOf: Data("{\"op\":\"outside\"}\n".utf8))
            return ["pid": app.processIdentifier]
        case "dialog", "emptyDialog", "sheet":
            guard testScreen != nil, dialog == nil else { throw OffstageError("Expected a fresh background fixture") }
            let parent = documents[0].window
            // Same geometry as the AppKit sharing badge, but an ordinary dialog.
            let frame = CGRect(x: parent.frame.minX + 12, y: parent.frame.maxY - 33, width: 66, height: 20)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.setFrame(frame, display: false)
            if c.op != "emptyDialog" {
                let button = NSButton(title: "OK", target: nil, action: nil)
                button.frame = CGRect(origin: .zero, size: frame.size)
                panel.contentView?.addSubview(button)
            }
            dialog = panel
            if c.op == "sheet" { parent.beginSheet(panel, completionHandler: nil) }
            else {
                panel.setAccessibilitySubrole(.dialog)
                panel.orderFrontRegardless()
            }
            return ["window": panel.windowNumber]
        case "fillDialog":
            guard let dialog else { throw OffstageError("Expected a dialog") }
            let button = NSButton(title: "OK", target: nil, action: nil)
            button.frame = CGRect(origin: .zero, size: dialog.frame.size)
            dialog.contentView?.addSubview(button)
            return [:]
        case "slowDisplays":
            // Like an app that lays out its windows again before it answers.
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { _ in Thread.sleep(forTimeInterval: 1.2) })
            return [:]
        case "firstDocument":
            guard !seat, documents.count == 1 else { throw OffstageError("Expected one document") }
            return ["a": documents[0].summary(), "active": NSApp.isActive, "keysAt": keysAt, "keys": inputKeys,
                    "unchanged": firstFrame == documents[0].window.frame,
                    "displays": NSScreen.screens.count,
                    "keyUps": releasedKeys, "modifiedKeys": modifiedKeys, "activations": activated]
        case "narrow", "restoreWidth":
            guard let testScreen, var rect = firstFrame else { throw OffstageError("Expected the background fixture") }
            if c.op == "narrow" { rect.size.width = 440 }
            guard testScreen.contains(rect) else { throw OffstageError("Resize outside the display") }
            documents[0].window.setFrame(rect, display: true, animate: false)
            return documents[0].summary()
        case "openSecond":
            guard !seat, documents.count == 1, NSApp.isActive, documents[0].window.isKeyWindow else {
                throw OffstageError("First document does not own focus")
            }
            let second = Document("B", frame: CGRect(x: 120, y: 120, width: 490, height: 330))
            documents.append(second)
            second.window.orderFront(nil)
            return second.summary()
        case "documents":
            guard !seat, documents.count == 2 else { throw OffstageError("Expected two documents") }
            return ["a": documents[0].summary(), "b": documents[1].summary(), "activations": activated,
                    "modifiedKeys": modifiedKeys, "keys": inputKeys, "keyUps": releasedKeys,
                    "keysAt": keysAt, "active": NSApp.isActive]
        case "begin":
            guard seat, human == nil else { throw OffstageError("Not idle") }
            let d = documents[0]
            guard NSApp.isActive, d.window.isKeyWindow, d.window.firstResponder === d.editor else {
                throw OffstageError("Foreground fixture does not own the keyboard")
            }
            d.editor.string = ""
            losses = 0; inputKeys = 0; releasedKeys = 0; modifiedKeys = 0
            displayChanges = 0; foregroundGeometryChanges = 0
            displaySamples = [displaySample()]
            keysAt = []
            d.pad.dragsAt = []
            startDown = d.pad.downs; startUp = d.pad.ups
            let user = Human(window: d.window, editor: d.editor, pad: d.pad, pulse: d.pulse)
            try await user.start(moving: c.moving == true,banners:c.banners == true)
            human = user
            return ["started": true]
        case "hold", "release":
            guard let human else { throw OffstageError("No foreground sequence") }
            try human.drag(c.op == "hold")
            return ["ok": true]
        case "finish":
            guard let human else { throw OffstageError("Not running") }
            var result = await human.finish()
            result["keyLosses"] = losses
            result["displayChanges"] = displayChanges
            if displayChanges > 0 { result["displaySamples"] = displaySamples + [displaySample()] }
            result["foregroundGeometryChanges"] = foregroundGeometryChanges
            result["keyDowns"] = inputKeys
            result["keyUps"] = releasedKeys
            result["keysAt"] = keysAt
            result["modifiedKeys"] = modifiedKeys
            result["downs"] = documents[0].pad.downs - startDown
            result["ups"] = documents[0].pad.ups - startUp
            result["dragsAt"] = documents[0].pad.dragsAt
            self.human = nil
            return result
        case "state":
            return ["active": NSApp.isActive, "key": documents[0].window.isKeyWindow,
                    "first": documents[0].window.firstResponder === documents[0].editor, "lost": losses]
        case "focusSecond":
            guard !seat, documents.count == 2, NSApp.isActive else { throw OffstageError("Focus setup requires the fixture in front") }
            documents[1].window.makeKeyAndOrderFront(nil)
            return ["key": documents[1].window.isKeyWindow]
        default: throw OffstageError("Unknown fixture command")
        }
    }

    func stop() {
        try? helperInput?.fileHandleForWriting.close()
        if let helper, helper.isRunning { helper.terminate() }
        if let dialog {
            dialog.sheetParent?.endSheet(dialog)
            dialog.close()
        }
        human?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
