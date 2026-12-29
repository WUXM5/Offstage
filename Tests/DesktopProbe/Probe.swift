import AppKit
import OffstageKit

typealias Report = [String: Any]

struct Command: Decodable {
    let op: String
    var pid: Int32?
    var launcher: Int32?
    var window: Int?
    var lease: UUID?
    var x: Double?
    var y: Double?
    var key: UInt16?
    var moving: Bool?
    var banners: Bool?
    var seconds: Double?
}

func report(_ data: Report) {
    var bytes = try! JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
    bytes.append(10)
    FileHandle.standardOutput.write(bytes)
}

// Input generation and window placement are confined to a disposable guest.
func inGuest() -> Bool {
    var bytes = [CChar](repeating: 0, count: 256)
    var size = bytes.count
    return sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 && String(cString: bytes).hasPrefix("VirtualMac")
}

@MainActor
final class DisplayTrial {
    let recorder = Recorder()
    var screen: String?
    var input: VirtualInput?
    private var releasesOK = true
    private var physical: [UInt32: CGRect] = [:]

    // The optional second fixture must be an accessory process started by
    // this test supervisor's child. It can never be moved or chosen by name.
    private func isGuestFixture(_ app: NSRunningApplication, launcher: pid_t?) -> Bool {
        guard inGuest(), app.activationPolicy == .accessory, let launcher, launcher > 0,
              let fixture = ProcessInfo.processInfo.environment["OFFSTAGE_TEST_EXECUTABLE"],
              app.executableURL?.resolvingSymlinksInPath() == URL(fileURLWithPath: fixture).resolvingSymlinksInPath()
        else { return false }
        func parent(_ pid: pid_t) -> pid_t? {
            var stats = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &stats, size) == size else { return nil }
            return pid_t(exactly: stats.pbi_ppid)
        }
        return parent(launcher) == getppid() && parent(app.processIdentifier) == launcher
    }

    private func topology() throws -> [UInt32: CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success, count > 0, count < 32
        else { throw OffstageError("Cannot observe displays") }
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
    }

    func run(_ c: Command) async throws -> Report {
        if c.op == "create", screen == nil {
            physical = try topology()
            let info = try await recorder.createTrialScreen()
            screen = info.id
        }
        guard let screen else { throw OffstageError("No screen") }
        let display = try recorder.managedDisplay(screen)
        let area = display.area
        if c.op == "remove" {
            let clean = (input?.revoke() ?? true) && releasesOK
            input = nil
            try await recorder.removeScreen(screen)
            self.screen = nil
            let current = try topology()
            return ["released": clean, "restored": current == physical, "removed": current[display.id] == nil]
        }
        guard try topology().filter({ $0.key != display.id }) == physical,
              CGDisplayIsActive(display.id) != 0, CGDisplayBounds(display.id).contains(area)
        else { throw OffstageError("Display changed") }
        switch c.op {
        case "create", "status":
            return ["display": display.id, "x": Int(area.minX), "y": Int(area.minY),
                    "w": Int(area.width), "h": Int(area.height), "main": CGMainDisplayID(),
                    "scale": Double(CGDisplayCopyDisplayMode(display.id)?.pixelWidth ?? 0) / area.width,
                    "ax": AXIsProcessTrusted(), "recording": CGPreflightScreenCaptureAccess()]
        case "place", "bind":
            guard let pid = c.pid, let id = c.window, id > 0, UInt32(exactly: id) != nil,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.executableURL?.resolvingSymlinksInPath() == URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath() ||
                    (c.op == "bind" && isGuestFixture(app, launcher: c.launcher))
            else { throw OffstageError("Expected the exact test fixture process") }
            if c.op == "place" {
                // orderFront returns before a newly opened document is visible
                // to AX. Only observe while waiting, never retry a placement.
                var target: AXUIElement?
                guard await waitUntil(2, {
                    guard !app.isTerminated, let w = try? Windows.find(WindowQuery(id: id)),
                          Windows.pid(of: w) == pid else { return false }
                    target = w
                    return true
                }), let w = target else { throw OffstageError("Expected the exact new document window") }
                guard input?.lease == nil, let x = c.x, let y = c.y, let frame = AX.frame(w)
                else { throw OffstageError("Cannot place") }
                let cell = CGRect(x: x, y: y, width: frame.width, height: frame.height)
                guard CGRect(origin: .zero, size: area.size).contains(cell) else { throw OffstageError("Outside display") }
                _ = try await recorder.place(.window(WindowQuery(id: id)), on: screen, at: cell)
                guard let actual = AX.frame(w), area.contains(actual) else { throw OffstageError("Not contained") }
                return ["x": actual.minX - area.minX, "y": actual.minY - area.minY,
                        "w": actual.width, "h": actual.height]
            }
            guard input?.lease == nil else { throw OffstageError("Revoke first") }
            let device = try VirtualInput(recorder: recorder, screen: screen, pid: pid, window: id)
            input = device
            return ["lease": device.lease!.uuidString]
        default: break
        }
        guard let input else { throw OffstageError("Not bound") }
        if c.op == "revoke" {
            releasesOK = input.revoke() && releasesOK
            return ["released": releasesOK]
        }
        guard let token = c.lease else { throw VirtualInput.Refusal.staleLease }
        let action: VirtualInput.Action
        switch c.op {
        case "move":
            guard let x = c.x, let y = c.y else { throw OffstageError("Missing point") }
            action = .move(CGPoint(x: x, y: y))
        case "down": action = .down
        case "up": action = .up
        case "keyDown", "keyUp":
            guard let key = c.key else { throw OffstageError("Missing key") }
            action = c.op == "keyDown" ? .keyDown(key) : .keyUp(key)
        case "position":
            guard input.lease == token else { throw VirtualInput.Refusal.staleLease }
            guard let p = input.position else { throw VirtualInput.Refusal.noPosition }
            return ["x": p.x, "y": p.y, "pressed": input.pressed, "keys": input.keysHeld]
        default: throw OffstageError("Unknown action")
        }
        try input.perform(action, lease: token)
        return ["posted": true]
    }
}

@main
enum DesktopProbe {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 2,
              CommandLine.arguments[1] == "host-screen" || inGuest() else {
            report(["error": "This mode requires an Apple virtual machine"])
            exit(2)
        }
        let mode = CommandLine.arguments[1]
        let app = NSApplication.shared
        let display = DisplayTrial()
        var fixture: Fixture?
        var server: ControlServer?
        var desktops: DesktopService?, handover: Handover?
        if mode == "service" {
            // The test service owns a separate socket lifecycle inside the guest.
            guard inGuest(), !FileManager.default.fileExists(atPath: Control.socketPath) else { exit(3) }
            app.setActivationPolicy(.prohibited)
            let service = DesktopService(recorder: display.recorder)
            // Most cases check what is left after the last task.
            display.recorder.spareLife = .zero
            desktops = service
            handover = Handover(recorder: display.recorder, service: service)
            let listener = ControlServer { request in
                guard request.cmd == "desktop", let command = request.desktop else { return ControlResponse(ok: false) }
                let answer = await service.handle(command)
                await handover?.save()
                return answer
            }
            server = listener
        } else if mode == "display" || mode == "host-screen" {
            app.setActivationPolicy(.prohibited)
        } else if mode == "seat" || mode == "documents" || mode == "peer" {
            app.setActivationPolicy(mode == "peer" ? .accessory : .regular)
            fixture = Fixture(seat: mode == "seat")
        } else { exit(2) }

        Task { @MainActor in
            do { try fixture?.show(background: mode == "peer") }
            catch { report(["error": error.localizedDescription]); exit(5) }
            _ = await handover?.takeOver()
            do { try server?.start() } catch { report(["error": error.localizedDescription]); exit(4) }
            handover?.start()
            report(["ready": mode, "pid": getpid()])
            do {
                for try await line in FileHandle.standardInput.bytes.lines {
                    do {
                        let command = try JSONDecoder().decode(Command.self, from: Data(line.utf8))
                        if command.op == "quit" { break }
                        if mode == "service" {
                            switch command.op {
                            case "tryShutdown":
                                guard let desktops else { throw OffstageError("Missing service") }
                                report(["readyToExit": await desktops.shutdown()])
                                continue
                            case "crash": raise(SIGSEGV)
                            case "restart":
                                await desktops?.pauseForRestart()
                                await handover?.leave()
                                exit(0)
                            case "loan":
                                let screen = try await display.recorder.createScreen(width: 2600, height: 1500)
                                report(["screen":screen.id])
                            case "spareLife":
                                display.recorder.spareLife = .seconds(command.seconds ?? 0)
                                report(["done":true])
                            case "patience":
                                desktops?.patience = command.seconds ?? 600
                                report(["done":true])
                            case "inventory":
                                report(["screens":display.recorder.screens.map(\.id)])
                            case "removeLoan":
                                guard let only = display.recorder.screens.first else { throw OffstageError("No idle loan") }
                                try await display.recorder.removeScreen(only.id)
                                report(["done":true])
                            case "tryPlace":
                                guard let window = command.window, let only = display.recorder.screens.first else { throw OffstageError("Missing loan") }
                                do {
                                    _ = try await display.recorder.place(.window(WindowQuery(id:window)),on:only.id,at:nil)
                                    report(["refused":false])
                                } catch let error as DesktopError { report(["refused":error.code == "OCCUPIED"]) }
                            default: throw OffstageError("Use the local socket")
                            }
                            continue
                        }
                        if mode == "host-screen", !["status", "create", "remove"].contains(command.op) {
                            throw OffstageError("Host mode manages only its own test display")
                        }
                        if let fixture {
                            report(try await fixture.run(command))
                        } else {
                            report(try await display.run(command))
                        }
                    } catch let why as VirtualInput.Refusal {
                        report(["error": why.rawValue])
                    } catch { report(["error": error.localizedDescription]) }
                }
            } catch { report(["error": error.localizedDescription]) }
            fixture?.stop()
            await desktops?.shutdown()
            server?.stop()
            _ = display.input?.revoke()
            await display.recorder.shutdown()
            exit(0)
        }
        app.run()
    }
}
