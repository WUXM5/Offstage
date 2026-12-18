import AppKit
import OffstageKit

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
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var inputKeys = 0, releasedKeys = 0, modifiedKeys = 0, startDown = 0, startUp = 0
    private var keysAt: [Int64] = []
    private var firstFrame: CGRect?
    private var testScreen: CGRect?
    private var dialog: NSPanel?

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
            documents[0].window.orderFrontRegardless()
            documents[0].window.makeKey()
        }
        if seat {
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.displayChanges += 1 }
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
        case "firstDocument":
            guard !seat, documents.count == 1 else { throw OffstageError("Expected one document") }
            return ["a": documents[0].summary(), "active": NSApp.isActive, "keysAt": keysAt, "keys": inputKeys,
                    "unchanged": firstFrame == documents[0].window.frame,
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
            keysAt = []
            d.pad.dragsAt = []
            startDown = d.pad.downs; startUp = d.pad.ups
            let user = Human(window: d.window, editor: d.editor, pad: d.pad, pulse: d.pulse)
            try await user.start(moving: c.moving == true)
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
        if let dialog {
            dialog.sheetParent?.endSheet(dialog)
            dialog.close()
        }
        human?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}
