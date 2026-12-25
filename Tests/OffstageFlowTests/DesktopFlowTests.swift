import AppKit
import Testing
@testable import OffstageKit

/// Whole tasks from `open` to `close`, on a Mac in memory. Requests enter where those of the command line tool do.
/// `idle`, `spares` and `escape` follow the groups of the same name in Tests/Regression/isolation.ts.
@MainActor
struct DesktopFlowTests {
    private let tool = "/usr/bin/true"
    private var area: DesktopFields { ["executable": .string(tool), "width": 1920, "height": 1080] }

    // MARK: idle

    @Test func idle() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            mac.typing = true
            await mac.pass(2.6)
            try await desk.rpc("reserve", ["task": "busy", "ifIdle": true].merging(area) { a, _ in a }, fails: "USER_ACTIVE")
            #expect(try await desk.rpc("list")["pixels"] == 0)
            #expect(mac.connections == 0)
            mac.typing = false
            await mac.pass(3.4)
            let quiet = try await desk.rpc("reserve", ["task": "quiet", "executable": .string(tool), "ifIdle": true])
            mac.typing = true
            await mac.pass(2.6)
            try await desk.rpc("close", on: quiet, ["ifIdle": true], fails: "USER_ACTIVE")
            #expect(try await desk.rpc("status", on: quiet)["state"] == "idle")
            mac.typing = false
            await mac.pass(3.4)
            #expect(try await desk.rpc("close", on: quiet, ["ifIdle": true])["closed"] == true)

            let batch = try await desk.rpc("reserve", ["task": "expiry", "ttl": 10].merging(area) { a, _ in a })
            mac.typing = true
            await mac.pass(10.2)
            #expect(try await desk.rpc("status", on: batch)["removalDeferred"] == true)
            try await desk.rpc("acquire", on: batch, ["task": "expired", "executable": .string(tool)], fails: "RESERVATION_REVOKED")
            #expect(mac.screens.count == 2)
            mac.typing = false
            #expect(try await desk.until(9) { try await desk.rpc("list")["pixels"] == 0 })
            #expect(mac.screens.count == 1)
        }
    }

    // MARK: spares

    @Test func sparesAreListedAndReused() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            func displays() async throws -> [DesktopFields] { try await desk.rpc("list")["displays"]?.items?.compactMap(\.fields) ?? [] }
            func parked() async throws -> Int? { try await desk.rpc("list")["parked"]?.items?.count }
            desk.recorder.spareLife = .seconds(8)
            let first = try await desk.rpc("open", ["task": "first"].merging(area) { a, _ in a })
            #expect(try await displays()[0]["state"] == "busy")
            #expect(try await desk.rpc("close", on: first)["transition"]?.fields?["topologyChanged"] == false)
            #expect(try await parked() == 1)
            #expect(try await displays()[0]["removedIn"]?.integer ?? 99 <= 8)
            // The list says which displays are free and how to take one.
            let standing = try await mac.finish { try await desk.recorder.createScreen(width: 1024, height: 768) }
            let listed = try await displays()
            #expect(listed.map { $0["kind"] } == ["spare", "standing"])
            #expect(listed.map { $0["state"] } == ["free", "free"])
            #expect(listed.map { $0["createdBy"] } == [nil, "user"])
            // It has to outlast the display behind it.
            #expect(listed[0]["removedIn"] == nil)
            func take(_ display: DesktopFields, _ task: DesktopValue) async throws -> DesktopFields {
                try await desk.rpc("open", ["task": task, "executable": .string(tool)].merging(display["open"]?.fields ?? [:]) { a, _ in a })
            }
            let again = try await take(listed[0], "from the list")
            #expect(again["display"] == first["display"])
            let loan = try await take(listed[1], "standing")
            let taken = try await displays()
            #expect(taken.map { $0["state"] } == ["busy", "busy"])
            #expect(taken.map { $0["task"] } == ["from the list", "standing"])
            #expect(taken.map { $0["open"] } == [nil, nil])
            #expect(taken[1]["screen"] == .string(standing.id))
            #expect(try await desk.rpc("close", on: loan)["closed"] == true)
            #expect(try await displays()[1]["state"] == "free")
            #expect(try await desk.rpc("close", on: again)["closed"] == true)
            try await mac.finish { try await desk.recorder.removeScreen(standing.id) }

            mac.typing = true
            await mac.pass(0.5)
            // Nothing connects or disconnects, so typing is no reason to wait.
            let batch = try await desk.rpc("reserve", ["task": "second", "ifIdle": true].merging(area) { a, _ in a })
            #expect(batch["display"] == first["display"])
            #expect(batch["transition"]?.fields?["topologyChanged"] == false)
            #expect(try await desk.rpc("close", on: batch, ["ifIdle": true])["closed"] == true)
            try await desk.rpc("reserve", ["task": "other size", "executable": .string(tool), "width": 1000, "height": 700, "ifIdle": true],
                               fails: "USER_ACTIVE")
            await mac.pass(9)
            #expect(try await parked() == 1, "removed while the user types")
            mac.typing = false
            #expect(try await desk.until(15) { try await desk.rpc("list")["pixels"] == 0 })
            #expect(try await parked() == 0)
            #expect(mac.connections == 2)

            desk.recorder.spareLife = .seconds(600)
            let other = try await desk.rpc("open", ["task": "third"].merging(area) { a, _ in a })
            #expect(try await desk.rpc("close", on: other)["closed"] == true)
            #expect(try await parked() == 1)
            desk.recorder.spareLife = .zero
            #expect(try await desk.until(15) { try await desk.rpc("list")["pixels"] == 0 })
            #expect(try await parked() == 0)
        }
    }

    @Test func aLostAgentCanComeBack() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.service.patience = 40
            let task = try await desk.rpc("open", ["task": "lost", "ttl": 10].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            func lost() async throws {
                #expect(try await desk.until(14) { try await desk.rpc("status", on: task)["state"] != "running" })
                #expect(try await desk.rpc("status", on: task)["reason"] == "HEARTBEAT_EXPIRED")
            }
            try await lost()
            // Its windows still belong on the display.
            let extra = mac.open(app, CGRect(x: 80, y: 120, width: 490, height: 320))
            await mac.pass(1)
            #expect(try desk.area(task).contains(extra.drawn))
            await mac.pass(25)
            #expect(try await desk.rpc("status", on: task)["state"] == "paused")
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            #expect(try await desk.rpc("windows", on: task)["windows"]?.items?.map { $0.fields?["window"] } == [.int(window.number)])
            try await lost()
            #expect(try await desk.until(44) { try await desk.rpc("status", on: task)["state"] != "paused" })
            #expect(try await desk.rpc("status", on: task)["reason"] == "STILL_RUNNING")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    // MARK: escape

    @Test func escape() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "stubborn", "strict": true].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            let target = try await desk.attach(task, app, window)
            let action = try await desk.rpc("begin-action", on: task, ["target": target])
            // An app that insists on its own position.
            let place = CGRect(x: 80, y: 120, width: 490, height: 320), second = mac.open(app, place)
            mac.every(0.02, while: { !app.ended }) { mac.place(second, place) }
            #expect(try await desk.until(5) { try await desk.rpc("status", on: task)["state"] == "paused" })
            let stopped = try await desk.rpc("status", on: task), incident = stopped["incident"]?.fields
            #expect(stopped["reason"] == "WINDOW_ESCAPED")
            #expect(incident?["physical"] == true)
            #expect(incident?["pid"] == .int(app.pid))
            try await desk.rpc("end-action", on: task, ["id": action["receipt"]?.fields?["id"] ?? .null])
            try await desk.rpc("key", on: task, ["target": target, "code": 0], fails: "CONTROL_REVOKED")
            try await desk.rpc("resume", on: task, fails: "WINDOW_ESCAPED")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    // MARK: Two bugs that only a VM had shown

    /// Until 7a0b5c6 the task paused with STALE_TARGET.
    @Test func aHangingAppKeepsItsTask() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "busy"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            let target = try await desk.attach(task, app, window)
            app.hangs = true
            await mac.pass(5)
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            try await desk.rpc("click", on: task, ["target": target, "x": 5, "y": 5], fails: "APP_BUSY")
            app.hangs = false
            await mac.pass(1)
            let after = try await desk.rpc("status", on: task)
            #expect(after["state"] == "running")
            #expect(after["windows"]?.items?.first?.fields?["target"] == target)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Until 2277e4d the task paused with WINDOW_ESCAPED.
    @Test func aMenuMayReachPastTheEdge() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "menu"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            // A list of 200 points at the right edge, with a clear margin of 65 for its shadow.
            let edge = try desk.area(task).maxX
            let list = CGRect(x: edge - 210, y: window.frame.minY + 60, width: 200, height: 160)
            let menu = mac.open(app, list.insetBy(dx: -65, dy: -65), layer: Int(CGWindowLevelForKey(.popUpMenuWindow)))
            await mac.pass(5)
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            mac.close(menu)
            await mac.pass(1)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }
}

/// The service with its own Mac, and a client that keeps the credentials like the command line tool.
@MainActor
private final class FakeDesk {
    let mac = FakeMac(), recorder: Recorder, service: DesktopService
    private var grants: [String: (credential: String?, generation: Int?)] = [:]

    private init(_ folder: URL) {
        recorder = Recorder()
        recorder.spareLife = .zero
        service = DesktopService(recorder: recorder, folder: folder)
    }

    static func run(_ body: @escaping @MainActor (FakeDesk) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let desk = FakeDesk(folder)
        try await MacContext.$current.withValue(desk.mac) {
            try await body(desk)
            #expect(try await desk.mac.finish { await desk.service.shutdown() })
            await desk.mac.pass(60) // Loops that watch something end by themselves.
        }
    }

    @discardableResult
    func rpc(_ op: String, on task: DesktopFields? = nil, _ args: DesktopFields = [:], fails code: String? = nil,
             at place: SourceLocation = #_sourceLocation) async throws -> DesktopFields {
        let id = task?["session"]?.text, grant = id.flatMap { grants[$0] }
        let request = DesktopRequest(op, session: id, credential: grant?.credential, generation: grant?.generation, args: args)
        let reply = try await mac.finish { await self.service.handle(request) }
        let data = reply.desktop ?? [:]
        #expect(reply.code == code, "\(op): \(reply.code ?? "ok") \(data["reason"]?.text ?? "") \(data["incident"].map { "\($0)" } ?? "")", sourceLocation: place)
        if let id = data["session"]?.text {
            grants[id] = (reply.credential ?? grants[id]?.credential, data["generation"]?.integer ?? grants[id]?.generation)
        }
        return data
    }

    func until(_ seconds: TimeInterval, _ ready: () async throws -> Bool) async throws -> Bool {
        let end = mac.uptime + seconds
        while mac.uptime < end {
            if try await ready() { return true }
            await mac.pass(0.1)
        }
        return try await ready()
    }

    func area(_ task: DesktopFields) throws -> CGRect {
        let area = try #require(task["area"]?.fields)
        return try CGRect(x: #require(area["x"]?.double), y: #require(area["y"]?.double),
                          width: #require(area["width"]?.double), height: #require(area["height"]?.double))
    }

    /// An app that opens its first window on the display of the task.
    func peer(_ task: DesktopFields, _ tool: String) throws -> (FakeMac.App, FakeMac.Window) {
        let area = try area(task), app = mac.launch(tool)
        return (app, mac.open(app, CGRect(x: area.minX + 80, y: area.minY + 80, width: 640, height: 480)))
    }

    @discardableResult
    func attach(_ task: DesktopFields, _ app: FakeMac.App, _ window: FakeMac.Window) async throws -> DesktopValue {
        let reply = try await rpc("attach", on: task, ["pid": .int(app.pid), "window": .int(window.number)])
        return try #require(reply["windows"]?.items?.first?.fields?["target"])
    }
}
