import AppKit
import Testing
@testable import OffstageKit

/// Whole tasks from `open` to `close`, on a Mac in memory. Requests enter where those of the command line tool do.
/// `idle`, `lifecycle`, `gather`, `spares` and `escape` follow the groups of the same name in Tests/Regression/isolation.ts.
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

    // MARK: lifecycle

    @Test func aReservationKeepsOneDisplayForEveryRound() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let batch = try await desk.rpc("reserve", ["task": "lifecycle", "idle": "always", "ttl": 45].merging(area) { a, _ in a })
            #expect(batch["idleRemaining"] == .null)
            let place = try #require(batch["workspace"]?.fields), bounds = place["bounds"]?.fields
            #expect(place["area"] == batch["area"])
            #expect(bounds?["height"] == 1110)
            #expect(place["area"]?.fields?["y"]?.double == bounds?["y"]?.double.map { $0 + mac.menuBar })
            for (idle, seconds) in [("30m", 1800.0), ("2h", 7200)] {
                let current = try await desk.rpc("keep-alive", on: batch, ["idle": .string(idle)])
                #expect(abs(try #require(current["idleRemaining"]?.double) - seconds) < 2)
            }
            try await desk.rpc("keep-alive", on: batch, ["idle": "always"])
            let earlier = mac.launch(tool)
            for follow in [false, true] {
                try await round(desk, batch, earlier: earlier, follow: follow)
            }
            #expect(mac.connections == 1)
            let closed = try await desk.rpc("close", on: batch)
            #expect(closed["closed"] == true)
            #expect(closed["transition"]?.fields?["physicalLayoutChanged"] == false)
            #expect(mac.screens.count == 1)
        }
    }

    /// With `follow` a window that comes back is a new element for Accessibility, and otherwise the old one.
    private func round(_ desk: FakeDesk, _ batch: DesktopFields, earlier: FakeMac.App, follow: Bool) async throws {
        let mac = desk.mac
        let task = try await desk.rpc("acquire", on: batch, ["task": "round", "executable": .string(tool), "follow": .bool(follow)])
        #expect(task["ttl"] == 45)
        #expect(task["display"] == batch["display"])
        try await desk.rpc("keep-alive", on: batch, fails: "OCCUPIED")
        var (app, window) = try desk.peer(task, tool)
        func attach(_ pid: pid_t, wait: Int, fails code: String? = nil) async throws -> DesktopFields {
            try await desk.rpc("attach", on: task, ["pid": .int(pid), "window": .int(window.number), "wait": .int(wait)], fails: code)
        }
        func stage(_ reply: DesktopFields) -> String? { reply["attachment"]?.fields?["stage"]?.text }
        #expect(stage(try await attach(earlier.pid, wait: 4000, fails: "INSTANCE_MISMATCH")) == "preexisting")
        // The app draws its window late.
        mac.hide(window)
        mac.after(0.8) { mac.show(window) }
        await mac.pass(0.15)
        #expect(["accessibility", "windowVisible"].contains(stage(try await attach(app.pid, wait: 0, fails: "INSTANCE_NOT_READY"))))
        let live = try await attach(app.pid, wait: 3000)
        #expect(stage(live) == "ready")
        #expect(live["attachment"]?.fields?["attempts"]?.integer ?? 0 > 1)
        let original = try #require(desk.targets(live).first)

        app.hangs = true
        await mac.pass(5)
        #expect(try await desk.rpc("status", on: task)["state"] == "running")
        try await desk.rpc("click", on: task, ["target": original, "x": 5, "y": 5], fails: "APP_BUSY")
        #expect(try await desk.rpc("status", on: task)["state"] == "running")
        app.hangs = false
        await mac.pass(0.5)

        /// Waits for the window, and binds it again if macOS made a new element of it.
        func back() async throws -> DesktopValue {
            var reply: DesktopFields = [:]
            #expect(try await desk.until(5) {
                reply = try await desk.rpc("windows", on: task)
                return desk.targets(reply).count == 1 || desk.waiting(reply).first?["requiresRebind"] == true
            })
            #expect(desk.targets(reply).isEmpty == follow)
            if desk.targets(reply).isEmpty { reply = try await desk.rpc("rebind", on: task, ["window": .int(window.number)]) }
            #expect(reply["interruptions"] == 0)
            return try #require(desk.targets(reply).first)
        }
        mac.hide(window)
        #expect(try await desk.until(5) { try await desk.rpc("windows", on: task)["windowState"] == "waitingForWindow" })
        let gone = try await desk.rpc("status", on: task)
        #expect(desk.waiting(gone).map { $0["window"] } == [.int(window.number)])
        #expect(desk.targets(gone).isEmpty)
        for (op, more) in [("key", ["code": 0]), ("frame", [:]), ("capture", [:])] as [(String, DesktopFields)] {
            try await desk.rpc(op, on: task, more.merging(["target": original]) { a, _ in a }, fails: "WINDOW_UNAVAILABLE")
        }
        mac.show(window, newElement: follow)
        var target = try await back()
        #expect(target != original)
        try await desk.rpc("capture", on: task, ["target": original], fails: "WINDOW_UNAVAILABLE")

        // The app hides during an action of its own controller.
        let external = try await desk.rpc("begin-action", on: task, ["target": target])
        mac.hide(window)
        #expect(try await desk.until(5) { try await desk.rpc("status", on: task)["windowState"] == "waitingForWindow" })
        mac.show(window, newElement: follow)
        await mac.pass(0.4)
        try await desk.rpc("end-action", on: task, ["id": external["receipt"]?.fields?["id"] ?? .null])
        let second = try await back()
        #expect(second != target)

        // The same, announced.
        let action = try await desk.rpc("begin-action", on: task, ["target": second, "mayHide": true])
        mac.hide(window)
        await mac.pass(0.15)
        #expect(try await desk.rpc("end-action", on: task, ["id": action["receipt"]?.fields?["id"] ?? .null])["windowState"] == "waitingForWindow")
        mac.show(window, newElement: follow)
        target = try await back()
        #expect(target != second)

        // A window that was given up on purpose comes back only by `rebind`, also as another window.
        try await desk.rpc("suspend-window", on: task, ["target": target])
        mac.hide(window)
        let previous = window.number
        if follow { mac.show(window) } else {
            mac.close(window)
            window = mac.open(app, window.frame)
        }
        await mac.pass(0.45)
        #expect(desk.targets(try await desk.rpc("windows", on: task)).isEmpty)
        if !follow { try await desk.rpc("rebind", on: task, ["window": .int(window.number)], fails: "WINDOW_UNAVAILABLE") }
        let fresh = try await desk.rpc("rebind", on: task, ["previous": .int(previous), "window": .int(window.number)])
        #expect(desk.windows(fresh) == [window.number])
        #expect(desk.targets(fresh) != [target])

        let sibling = mac.open(app, CGRect(x: window.frame.minX + 900, y: window.frame.minY + 100, width: 640, height: 420))
        await mac.pass(0.5)
        let active = try await desk.rpc("windows", on: task)
        #expect(active["interruptions"] == 0)
        #expect(desk.windows(active) == (follow ? [window.number, sibling.number] : [window.number]))
        #expect(try await desk.rpc("prepare-exit", on: task)["interruptions"] == 0)
        mac.quit(app)
        #expect(try await desk.rpc("close", on: task)["reusable"] == true)
    }

    // MARK: gather

    @Test(arguments: [true, false]) func windowsThatOpenOutsideComeBack(follow: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "gather", "follow": .bool(follow)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            let from = CGRect(x: 80, y: 120, width: 490, height: 320), extra = mac.open(app, from)
            #expect(try await desk.rpc("windows", on: task)["state"] == "running")
            #expect(try await desk.until(5) { desk.windows(try await desk.rpc("windows", on: task)).count == (follow ? 2 : 1) })
            #expect(try desk.area(task).contains(extra.drawn))
            // The window of a process that the app started.
            let helper = mac.launch(tool, by: app), other = mac.open(helper, from)
            await mac.pass(2.6)
            let after = try await desk.rpc("status", on: task)
            #expect(after["state"] == "running")
            #expect(after["interruptions"] == 0)
            #expect(desk.windows(after) == (follow ? [window.number, extra.number] : [window.number]))
            #expect(try desk.area(task).contains(other.drawn))
            #expect(after["returnedWindows"]?.items?.map { $0.fields?["window"] } == [.int(extra.number), .int(other.number)])
            mac.quit(helper)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Before `attach` only the program is known.
    @Test func aWindowComesBackBeforeItsAppIsAttached() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            // The user's own copy of the program was running before. Its window stays.
            let own = mac.launch(tool), kept = CGRect(x: 200, y: 200, width: 500, height: 300), users = mac.open(own, kept)
            let task = try await desk.rpc("open", ["task": "early", "follow": true].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            let extra = mac.open(app, CGRect(x: 80, y: 120, width: 490, height: 320))
            await mac.pass(0.9)
            #expect(try desk.area(task).contains(extra.drawn))
            #expect(users.drawn == kept)
            try await desk.attach(task, app, window)
            #expect(try await desk.until(5) {
                desk.windows(try await desk.rpc("windows", on: task)) == [window.number, extra.number]
            })
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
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
            _ = try await mac.finish { try await desk.recorder.removeScreen(standing.id) }

            mac.typing = true
            await mac.pass(0.5)
            // Nothing connects or disconnects, so typing is no reason to wait.
            let batch = try await desk.rpc("reserve", ["task": "second", "ifIdle": true].merging(area) { a, _ in a })
            #expect(batch["display"] == first["display"])
            #expect(batch["transition"]?.fields?["topologyChanged"] == false)
            #expect(try await desk.rpc("close", on: batch, ["ifIdle": true])["closed"] == true)
            try await desk.rpc("reserve", ["task": "other size", "executable": .string(tool), "width": 2560, "height": 1440, "ifIdle": true],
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

    // MARK: restart

    /// The command does not notice anything. Its heartbeat goes on with the same credentials.
    @Test func aRunGoesOnAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true, "active": true]), area = try desk.area(run)
            let command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            let window = mac.open(command, CGRect(x: area.minX + 100, y: area.minY + 80, width: 640, height: 480))
            await mac.pass(1)
            try await desk.restart()
            #expect(try await desk.rpc("heartbeat", on: run)["generation"] == run["generation"])
            let status = try await desk.rpc("status", on: run)
            #expect(status["state"] == "running" && status["screen"] == run["screen"])
            #expect(area.contains(window.drawn))
            // It still starts programs, and they still belong to it.
            let next = mac.launch(tool, by: command), stray = mac.open(next, CGRect(x: 80, y: 120, width: 490, height: 320))
            await mac.pass(1)
            #expect(area.contains(stray.drawn))
            #expect(mac.connections == 1)
            // Nobody waits for the command any more.
            for app in [command, next] { mac.quit(app) }
            #expect(try await desk.until(120) { try await desk.rpc("list")["sessions"]?.items?.isEmpty == true })
        }
    }

    @Test func aTaskResumesAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            let home = CGRect(x: 120, y: 90, width: 600, height: 400), theirs = mac.launch(tool), own = mac.open(theirs, home)
            let loan = try await desk.rpc("open", ["task": "borrowed", "window": .int(own.number)])
            #expect(desk.windows(try await desk.rpc("bind", on: loan)) == [own.number])
            try await desk.restart()
            for (task, number) in [(task, window.number), (loan, own.number)] {
                // The next command says what happened, and the credentials from before still do.
                try await desk.rpc("windows", on: task, fails: "RESTARTED")
                #expect(try await desk.rpc("resume", on: task)["state"] == "running")
                await mac.pass(1)
                #expect(desk.windows(try await desk.rpc("windows", on: task)) == [number])
            }
            // What the task opens later still comes along, and the window of the user still goes home.
            let extra = mac.open(app, CGRect(x: 80, y: 120, width: 490, height: 320))
            await mac.pass(1)
            #expect(try desk.area(task).contains(extra.drawn))
            #expect(try await desk.rpc("close", on: loan)["closed"] == true)
            #expect(own.drawn == home && !theirs.ended)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    @Test func aStandingDisplayKeepsItsWindowsAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let app = mac.launch(tool), window = mac.open(app, home)
            let screen = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080, by: .agent, backdrop: .color(0x203040)) }
            _ = try await mac.finish { try await desk.recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
            let place = window.drawn
            #expect(place != home)
            try await desk.restart(names: [screen.id: "Mail"])
            #expect(desk.recorder.screens == [ScreenInfo(id: screen.id, size: screen.size, origin: screen.origin, windows: [window.number], recording: nil, background: "#203040")])
            #expect(window.drawn == place)
            // The next display gets a name of its own, and the window its old place.
            let next = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            #expect(next.id != screen.id)
            try await mac.finish { try await desk.recorder.removeScreen(next.id) }
            try await mac.finish { try await desk.recorder.removeScreen(screen.id) }
            await mac.pass(0.1)
            #expect(window.drawn == home)
        }
    }

    /// What this version leaves for a later one. A field that is added must be optional, or an update would drop every display.
    @Test func theCopyOfAnOlderVersionCanBeRead() throws {
        let note = #"""
        {"names":{"s1":"Mail"},"recorder":{"lastRecording":0,"lastScreen":1,"menuBar":30,"screens":[{"agent":"F150D644-5398-42F2-B967-55A89FD95235","atBottom":false,"bar":30,"display":{"agent":false,"display":502,"isolatedTrial":false,"number":1},"emptySince":{"_value":[13417,16329292204945604352]},"full":[1920,1080],"id":"s1","leaving":false,"size":[1920,1080],"temporary":false,"windows":[]}]},"tasks":[{"active":false,"adapter":"ordinary","adopted":[],"attached":true,"borrowed":false,"children":[],"deadline":10090.9,"display":502,"executable":{"device":16777233,"inode":1152921500312490122,"modified":819329830,"url":"file:///usr/bin/true"},"existing":[],"follow":false,"generation":1,"human":false,"id":"F150D644-5398-42F2-B967-55A89FD95235","journal":{"pendingRelease":false,"session":"F150D644-5398-42F2-B967-55A89FD95235","windows":[]},"keepsMovie":false,"layout":2,"opened":820230067.410509,"owner":"secret","phase":"running","pid":900029,"process":{"micros":425950,"pid":900029,"seconds":1798537267},"returned":[],"rules":{"processes":[],"programs":[],"runs":[]},"scope":{"peer":{"_0":"file:///usr/bin/true"}},"screen":"s1","task":"peer","ttl":90,"windows":[26]}]}
        """#
        let state = try JSONDecoder().decode(Handover.State.self, from: Data(note.utf8))
        #expect(state.recorder.screens.first?.display.display == 502 && state.tasks.first?.owner == "secret")
    }

    /// It answers nothing while Offstage opens again. Its place is not forgotten.
    @Test func aBusyWindowGoesHomeAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let app = mac.launch(tool), window = mac.open(app, home)
            let screen = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            _ = try await mac.finish { try await desk.recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
            app.mute = true
            try await desk.restart()
            #expect(desk.recorder.screens.first?.windows == [])
            await mac.pass(20)
            try await desk.restart()
            app.mute = false
            await mac.pass(5)
            #expect(desk.recorder.screens.first?.windows == [window.number])
            try await mac.finish { try await desk.recorder.removeScreen(screen.id) }
            await mac.pass(0.1)
            #expect(window.drawn == home)
        }
    }

    /// Its display is removed while it is still busy, and stays as a spare. The window must not stay there unseen.
    @Test func aBusyWindowLeavesADisplayThatWasRemoved() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let app = mac.launch(tool), window = mac.open(app, home)
            let screen = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            _ = try await mac.finish { try await desk.recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
            app.mute = true
            try await desk.restart()
            desk.recorder.spareLife = .seconds(600)
            #expect(try await mac.finish { try await desk.recorder.removeScreen(screen.id, keep: true) } == .spare)
            #expect(window.drawn != home)
            app.mute = false
            await mac.pass(10)
            #expect(window.drawn == home && desk.recorder.parkedDisplays == [screen.id])
            desk.recorder.spareLife = .zero
        }
    }

    /// The app started, and Offstage crashed before it knew its window. Closing the task quits it.
    @Test func anAppLaunchedInTheLastMomentQuitsWithItsTask() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, chess = "/System/Applications/Chess.app"
            let task = try await desk.rpc("open", ["task": "launch", "app": .string(chess)])
            let app = mac.launch(try #require(Bundle(path: chess)?.executablePath)), session = try #require(desk.service.sessions.values.first)
            (session.journal.launched, session.journal.birth) = (app.pid, ProcessBirth(app.pid))
            try desk.service.store.save(session.journal)
            try await desk.restart()
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(app.ended)
        }
    }

    /// The app started, and Offstage crashed before its first window opened.
    @Test func anAppThatJustStartedStillBelongsToItsTask() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "launched"].merging(area) { a, _ in a })
            let app = mac.launch(tool), session = try #require(desk.service.sessions.values.first)
            (session.journal.launched, session.journal.birth) = (app.pid, ProcessBirth(app.pid))
            session.gate.external = "elsewhere"
            try desk.service.store.save(session.journal)
            try await desk.restart()
            #expect(desk.service.sessions.values.first?.pendingPID == app.pid)
            mac.quit(app)
            // With its app gone, nothing sent to it can be under way.
            try await desk.restart()
            #expect(desk.service.sessions.values.first?.gate.external == nil)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Its browser hangs on a pipe, or its next test on an order that only the old run knew.
    @Test func aDisplayWithoutItsTaskIsFreeAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let kept = try await desk.rpc("reserve", ["task": "rounds", "executable": .string(tool)].merging(area) { a, _ in a })
            #expect(desk.service.tasksThatEnd == ["rounds"])
            desk.service.reservations = [:]
            try await desk.restart()
            #expect(desk.recorder.parkedDisplays == [kept["screen"]?.text])
            #expect(try await desk.until(15) { try await desk.rpc("list")["pixels"] == 0 })
        }
    }

    /// The app asks whether to save, and the user moves it to their screen to answer.
    @Test func aTaskThatNeedsThePersonStillDoesAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "unsaved"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            try await desk.rpc("close", on: task, fails: "CLEANUP_PENDING")
            try await desk.restart()
            let status = try await desk.rpc("status", on: task)
            #expect(status["state"] == "attention" && status["reason"] == "STILL_RUNNING")
            let item = try #require(desk.service.overview.first)
            _ = try await mac.finish { try await desk.service.operate(.bringHere, on: item) }
            await mac.pass(5)
            #expect(try !desk.area(task).intersects(window.drawn))
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Nobody can say any more what was held down.
    @Test func aCrashWithAKeyDownIsNotForgotten() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "held"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            let session = try #require(desk.service.sessions.values.first)
            session.journal.pendingRelease = true
            try desk.service.store.save(session.journal)
            try await desk.restart()
            let status = try await desk.rpc("status", on: task)
            #expect(status["state"] == "attention" && status["reason"] == "RELEASE_UNKNOWN")
            mac.quit(app)
            try await desk.restart()
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A video has no end after a crash. The task is told once and can record again.
    @Test func aVideoThatACrashCutOffIsReported() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "movie"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            let session = try #require(desk.service.sessions.values.first), movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: movie) }
            try Data([1]).write(to: movie)
            // It had only begun. The file is in the journal before the first picture is.
            session.journal.recording = movie.path
            try desk.service.store.save(session.journal)
            try await desk.restart()
            try await desk.rpc("resume", on: task)
            try await desk.rpc("stop-recording", on: task, fails: "RECORDING_FAILED")
            let next = try #require(desk.service.sessions.values.first)
            #expect(next.movieFile == nil && next.journal.recording == nil)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Offstage ended before it could pass on that it had moved the window. That is on disk.
    @Test func aWindowMovedInTheLastMomentStillGoesHome() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let own = mac.open(mac.launch(tool), home)
            let loan = try await desk.rpc("open", ["task": "borrowed", "window": .int(own.number)]), before = desk.state()
            try await desk.rpc("bind", on: loan)
            #expect(own.drawn != home)
            try await desk.restart(from: before)
            #expect(try await desk.rpc("close", on: loan)["closed"] == true)
            await mac.pass(1)
            #expect(own.drawn == home)
        }
    }

    /// What was sent through another channel can still be under way.
    @Test func anActionElsewhereStaysOpenAfterARestart() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "elsewhere"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            let action = try await desk.rpc("begin-action", on: task, ["target": target])
            try await desk.restart()
            try await desk.rpc("resume", on: task, fails: "CONTROL_REVOKED")
            try await desk.rpc("end-action", on: task, ["id": action["receipt"]?.fields?["id"] ?? .null])
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Its app has quit, and it was about to give back the display.
    @Test func aTaskThatWasEndingIsOverAfterARestart() async throws {
        try await FakeDesk.run { desk in
            _ = try await desk.rpc("open", ["task": "ending"].merging(area) { a, _ in a })
            try #require(desk.service.sessions.values.first).vacated = true
            #expect(desk.service.tasksThatEnd.isEmpty && desk.service.cutByUpdate.isEmpty)
            try await desk.restart()
            #expect(try await desk.rpc("list")["sessions"]?.items?.isEmpty == true)
            #expect(desk.recorder.parkedDisplays.count == 1)
            #expect(try await desk.until(15) { try await desk.rpc("list")["pixels"] == 0 })
        }
    }

    /// The process with the displays ended. The next window of the command would open on the user's screen.
    @Test func aRunEndsWithItsDisplay() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            mac.loseDisplays()
            desk.recorder.displaysLost()
            desk.service.displaysLost()
            await mac.pass(15)
            #expect(try await desk.rpc("status", on: run)["state"] == "closed")
            mac.quit(command)
            #expect(try await desk.rpc("list")["pixels"] == 0)
            #expect(desk.recorder.parkedDisplays.isEmpty)
            desk.recorder.spareLife = .zero
        }
    }

    // MARK: The user's screens sleep

    /// macOS calls all displays inactive then, and Offstage took them for gone: a night of tests stopped (0.10.7).
    @Test func tasksGoOnWhileTheScreensSleep() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            mac.asleep = true
            await mac.pass(10)
            for item in [task, run] { #expect(try await desk.rpc("status", on: item)["state"] == "running") }
            // A window that opens on the user's screen still comes to the display.
            let place = try desk.area(run), late = mac.open(command, CGRect(x: 200, y: 200, width: 400, height: 300))
            await mac.pass(1)
            #expect(place.contains(late.drawn))
            // Only pictures have to wait, and that is no reason to pause.
            try await desk.rpc("capture", on: task, ["target": target], fails: "DISPLAYS_ASLEEP")
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            // Another one can start.
            let next = try await desk.rpc("open", ["task": "more tests", "run": true])
            #expect(next["screen"] != run["screen"])
            mac.asleep = false
            await mac.pass(10)
            for item in [task, run, next] { #expect(try await desk.rpc("status", on: item)["state"] == "running") }
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            for app in [app, command] { mac.quit(app) }
            for item in [next, run, task] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
            desk.recorder.spareLife = .zero
        }
    }

    /// macOS keeps a display that is removed then. Each command would connect one more.
    @Test func noDisplayIsRemovedWhileTheScreensSleep() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            func displays() -> Int { mac.screens.count - 1 }
            let standing = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            mac.asleep = true
            for _ in 0..<5 {
                let run = try await desk.rpc("open", ["task": "tests", "run": true, "width": 2560, "height": 1440])
                #expect(try await desk.rpc("close", on: run)["closed"] == true)
                await mac.pass(5)
            }
            #expect(mac.connections == 2 && displays() == 2)
            let spare = try await mac.finish { try await desk.recorder.removeSpares() }
            #expect(spare == .later)
            let gone = try await mac.finish { try await desk.recorder.removeScreen(standing.id) }
            #expect(gone == .later && desk.recorder.screens.isEmpty)
            await mac.pass(60)
            #expect(displays() == 2)
            mac.asleep = false
            #expect(try await desk.until(10) { displays() == 0 })
        }
    }

    /// The user locks the screen and goes to lunch. Tasks paused with STALE_TARGET each time (0.10.7).
    @Test func tasksWaitWhileTheScreenIsLocked() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            let theirs = mac.launch("/bin/ls"), home = CGRect(x: 120, y: 90, width: 600, height: 400), own = mac.open(theirs, home)
            let loan = try await desk.rpc("open", ["task": "loan", "window": .int(own.number)])
            _ = try await desk.rpc("bind", on: loan)
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            await mac.pass(2)
            mac.locked = true
            await mac.pass(3)
            // Its app does not know yet where this one is.
            let place = try desk.area(run), late = mac.open(command, CGRect(x: place.minX + 80, y: place.minY + 80, width: 400, height: 300))
            late.frame.origin = CGPoint(x: 80, y: 80)
            await mac.pass(10)
            for item in [task, loan, run] { #expect(try await desk.rpc("status", on: item)["state"] == "running") }
            try await desk.rpc("windows", on: task, fails: "SCREEN_LOCKED")
            try await desk.rpc("press", on: task, ["target": target, "control": "x"], fails: "SCREEN_LOCKED")
            try await desk.rpc("close", on: loan, fails: "SCREEN_LOCKED")
            try await desk.rpc("open", ["task": "another", "window": .int(own.number)], fails: "SCREEN_LOCKED")
            mac.locked = false
            await mac.pass(3)
            #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            #expect(late.frame.origin == late.drawn.origin)
            for item in [task, loan] { #expect(try await desk.rpc("status", on: item)["interruptions"] == 0) }
            #expect(try await desk.rpc("close", on: loan)["closed"] == true)
            #expect(own.drawn == home)
            for app in [app, command] { mac.quit(app) }
            for item in [run, task] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
        }
    }

    /// What WindowServer shows: Show Desktop, Mission Control, and the windows of one app, where the others are gone.
    enum Spread: CaseIterable {
        case desktop, missionControl, gone
        func place(_ frame: CGRect) -> CGRect? {
            switch self {
            case .desktop: frame.offsetBy(dx: -900, dy: 700)
            case .missionControl: frame.insetBy(dx: 40, dy: 30)
            case .gone: nil
            }
        }
    }

    /// A click on the wallpaper or a swipe on the trackpad was enough to pause every task, with WINDOW_ESCAPED or STALE_TARGET (0.10.8).
    @Test(arguments: Spread.allCases, [("com.apple.dock", 18), ("com.apple.WindowManager", 19)])
    func tasksWaitWhileMacOSMovesTheWindowsAside(kind: Spread, cover: (bundle: String, layer: Int)) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            let theirs = mac.launch("/bin/ls"), home = CGRect(x: 120, y: 90, width: 600, height: 400), own = mac.open(theirs, home)
            let loan = try await desk.rpc("open", ["task": "loan", "window": .int(own.number)])
            _ = try await desk.rpc("bind", on: loan)
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            await mac.pass(2)
            let click: DesktopFields = ["target": target, "x": .number(200), "y": .number(200)]
            mac.spread(by: cover.bundle, layer: cover.layer, to: kind.place)
            await mac.pass(12)
            let start = mac.uptime
            try await desk.rpc("click", on: task, click, fails: "WINDOWS_ASIDE")
            #expect((3..<4).contains(mac.uptime - start))
            try await desk.rpc("windows", on: loan, fails: "WINDOWS_ASIDE")
            mac.gather()
            // They are still on their way.
            await mac.pass(0.2)
            try await desk.rpc("click", on: task, click)
            await mac.pass(5)
            #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            for item in [task, loan, run] {
                let status = try await desk.rpc("status", on: item)
                #expect(status["state"] == "running" && status["interruptions"] == 0)
            }
            #expect(try await desk.rpc("close", on: loan)["closed"] == true)
            #expect(own.drawn == home)
            for app in [app, command] { mac.quit(app) }
            for item in [run, task] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
        }
    }

    /// Most of the time the user only picks a window.
    @Test func aCommandWaitsForMissionControl() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            mac.spread(by: "com.apple.dock", layer: 18, to: Spread.missionControl.place)
            mac.after(1.5) { MainActor.assumeIsolated { mac.gather() } }
            try await desk.rpc("click", on: task, ["target": target, "x": .number(200), "y": .number(200)])
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A window that opens while the user looks at the desktop is in its place. One that was there before is not, and `attach` goes on afterwards.
    @Test(arguments: [true, false]) func attachWhileTheUserLooksAtTheDesktop(before: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let early = before ? try desk.peer(task, tool) : nil
            mac.spread(by: "com.apple.WindowManager", layer: 18, to: Spread.missionControl.place)
            let (app, window) = try early ?? desk.peer(task, tool)
            if before {
                try await desk.rpc("attach", on: task, ["pid": .int(app.pid), "window": .int(window.number)], fails: "WINDOWS_ASIDE")
                mac.gather()
                await mac.pass(1)
            }
            let target = try await desk.attach(task, app, window)
            try await desk.rpc("click", on: task, ["target": target, "x": .number(200), "y": .number(200)])
            if !before { mac.gather() }
            await mac.pass(3)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A window that is not the task's target went aside, and the target opened after that.
    @Test func otherWindowsAsideDoNotStopACommand() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, _) = try desk.peer(task, tool)
            mac.spread(by: "com.apple.dock", layer: 18, to: Spread.desktop.place)
            let target = try await desk.attach(task, app, mac.open(app, desk.area(task).insetBy(dx: 200, dy: 200)))
            await mac.pass(5)
            try await desk.rpc("click", on: task, ["target": target, "x": .number(300), "y": .number(300)])
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// It writes the name of the desktop on every display. That looked like a window of the user (27.2).
    @Test(arguments: [true, false]) func aTaskOpensDuringMissionControl(sized: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let large: DesktopFields = ["width": 2560, "height": 1440]
            let first = try await desk.rpc("open", ["task": "first", "executable": .string(tool)].merging(large) { a, _ in a })
            let label = try desk.area(first).insetBy(dx: 300, dy: 300)
            #expect(try await desk.rpc("close", on: first)["closed"] == true)
            mac.spread(by: "com.apple.WindowManager", layer: 19, to: Spread.missionControl.place, label: label)
            let connections = mac.connections
            // Without a size, any free display that is large enough will do.
            let task = try await desk.rpc("open", ["task": "second", "executable": .string(tool)].merging(sized ? large : [:]) { a, _ in a })
            #expect(mac.connections == connections)
            mac.gather()
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            desk.recorder.spareLife = .zero
        }
    }

    @Test func resumeSaysThatTheWindowsAreAside() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            try await desk.rpc("pause", on: task)
            mac.spread(by: "com.apple.dock", layer: 18, to: Spread.desktop.place)
            await mac.pass(5)
            try await desk.rpc("resume", on: task, fails: "WINDOWS_ASIDE")
            mac.gather()
            await mac.pass(1)
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Its windows are gone for the moment, and it does not answer.
    @Test func aBusyAppKeepsItsTargetsWhileItsWindowsAreGone() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            mac.spread(by: "com.apple.WindowManager", layer: 19, to: Spread.gone.place)
            app.hangs = true
            await mac.pass(5)
            app.hangs = false
            mac.gather()
            await mac.pass(3)
            #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Its app puts it on the user's screen in the meantime. That is no work of Mission Control.
    @Test func aWindowThatLeavesDuringMissionControlIsStillFound() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "restless"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            mac.spread(by: "com.apple.dock", layer: 18, to: Spread.desktop.place)
            await mac.pass(3)
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            var going = true
            mac.every(0.5, while: { going }) { mac.place(window, CGRect(x: 80, y: 120, width: 640, height: 480)) }
            #expect(try await desk.until(6) { try await desk.rpc("status", on: task)["reason"] == "WINDOW_ESCAPED" })
            going = false
            await mac.pass(3)
            #expect(try desk.area(task).contains(window.frame))
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A window follows a drag, and where WindowServer shows it counts. Here that is where Mission Control put it.
    @Test func aDragDuringMissionControlKeepsThePlaceOfTheWindow() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first), there = window.frame.origin, origin = try desk.area(task).origin
            let x = there.x - origin.x + 100, y = there.y - origin.y + 100
            mac.after(0.1) { MainActor.assumeIsolated { mac.spread(by: "com.apple.dock", layer: 18, to: Spread.missionControl.place) } }
            try await desk.rpc("drag", on: task, ["target": target, "x": .number(x), "y": .number(y), "toX": .number(x + 200), "toY": .number(y + 100)], fails: "WINDOWS_ASIDE_MIDWAY")
            await mac.pass(5)
            mac.gather()
            await mac.pass(5)
            try await desk.rpc("click", on: task, ["target": target, "x": .number(x), "y": .number(y)])
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// The app followed the last step of a drag on its corner. Nobody noted the new size.
    @Test func aResizeThatMissionControlCutsOffIsFollowed() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first), there = window.frame.origin, origin = try desk.area(task).origin
            let x = there.x - origin.x + 100, y = there.y - origin.y + 100
            mac.after(0.1) { MainActor.assumeIsolated {
                window.frame.size.width += 24
                mac.spread(by: "com.apple.dock", layer: 18, to: Spread.missionControl.place)
            } }
            try await desk.rpc("drag", on: task, ["target": target, "x": .number(x), "y": .number(y), "toX": .number(x + 200), "toY": .number(y)], fails: "WINDOWS_ASIDE_MIDWAY")
            mac.gather()
            await mac.pass(6)
            try await desk.rpc("click", on: task, ["target": target, "x": .number(x), "y": .number(y)])
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Only the system moves all windows. Here the window did leave the display.
    @Test func anotherAppsFullScreenWindowExcusesNothing() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            mac.spread(by: "com.example.overlay", layer: 18, to: Spread.desktop.place)
            #expect(try await desk.until(6) { try await desk.rpc("status", on: task)["reason"] == "WINDOW_ESCAPED" })
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Right in the middle of a check, or of a command.
    @Test(arguments: [true, false]) func lockingTheScreenPausesNoTask(command: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            for n in 0..<24 {
                try await desk.rpc("heartbeat", on: task)
                await mac.pass(0.9)
                mac.locksAfter = n / 2
                if command { #expect([nil, "SCREEN_LOCKED"].contains(try await desk.send("windows", on: task).code)) }
                await mac.pass(2)
                #expect(mac.locked)
                await mac.pass(2)
                mac.locked = false
                #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            }
            await mac.pass(2)
            #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// The task has the app by then, and the same command has to go on with it.
    @Test(arguments: [true, false]) func connectingGoesOnAfterALock(borrowed: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            var locks = 0
            for n in 0..<25 {
                let home = CGRect(x: 120, y: 90, width: 600, height: 400), task: DesktopFields, app: FakeMac.App, window: FakeMac.Window, op: DesktopFields
                if borrowed {
                    app = mac.launch(tool)
                    window = mac.open(app, home)
                    (task, op) = (try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), [:])
                } else {
                    task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
                    (app, window) = try desk.peer(task, tool)
                    op = ["pid": .int(app.pid), "window": .int(window.number)]
                }
                mac.locksAfter = n
                let reply = try await desk.send(borrowed ? "bind" : "attach", on: task, op)
                if reply.code != nil {
                    #expect(reply.code == "SCREEN_LOCKED")
                    locks += 1
                    await mac.pass(3)
                    mac.locked = false
                    await mac.pass(2)
                    try await desk.rpc(borrowed ? "bind" : "attach", on: task, op)
                }
                (mac.locksAfter, mac.locked) = (nil, false)
                await mac.pass(2)
                #expect(desk.windows(try await desk.rpc("windows", on: task)) == [window.number])
                #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
                if !borrowed { mac.quit(app) }
                #expect(try await desk.rpc("close", on: task)["closed"] == true)
                if borrowed { #expect(window.drawn == home); mac.quit(app) }
            }
            #expect(locks > 3)
        }
    }

    /// The action is over, whatever Offstage can see at the moment.
    @Test func anActionElsewhereCanEndWhileTheScreenIsLocked() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            for _ in 0..<2 {
                let action = try await desk.rpc("begin-action", on: task, ["target": target])
                mac.locked = true
                await mac.pass(2)
                try await desk.rpc("end-action", on: task, ["id": try #require(action["receipt"]?.fields?["id"])])
                mac.locked = false
                await mac.pass(2)
                #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            }
            // Or while it looks at the windows for that.
            for n in 0..<10 {
                let action = try await desk.rpc("begin-action", on: task, ["target": target])
                mac.locksAfter = n
                try await desk.rpc("end-action", on: task, ["id": try #require(action["receipt"]?.fields?["id"])])
                await mac.pass(2)
                (mac.locked, mac.locksAfter) = (false, nil)
                await mac.pass(2)
                #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            }
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// An alert, for example.
    @Test func aDialogThatMacOSMovedGoesHomeToo() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 320, y: 190, width: 420, height: 180), app = mac.launch("/bin/ls"), window = mac.open(app, home)
            window.dialog = true
            await mac.pass(1)
            (mac.locked, mac.remembered) = (true, [window])
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            mac.locked = false
            await mac.pass(5)
            #expect(window.drawn == home && desk.recorder.saved.guests == nil)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
            mac.quit(app)
        }
    }

    /// The user is back for a moment only, and another display brings another window along. Then Offstage crashes.
    @Test func everyWindowThatMacOSMovedGoesHome() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let homes = [CGRect(x: 120, y: 90, width: 600, height: 400), CGRect(x: 320, y: 190, width: 500, height: 300)]
            let windows = homes.map { mac.open(mac.launch("/bin/ls"), $0) }
            await mac.pass(1)
            var runs: [DesktopFields] = []
            for (number, window) in windows.enumerated() {
                (mac.locked, mac.remembered) = (true, [window])
                runs.append(try await desk.rpc("open", ["task": .string("tests \(number)"), "run": true]))
                await mac.pass(3)
                if number == 0 {
                    // Its app is busy just then, and for a while after the user is back for good.
                    window.app.mute = true
                    mac.locked = false
                    await mac.pass(0.6)
                }
            }
            #expect(try desk.area(runs[1]).intersects(windows[1].drawn))
            try await desk.restart()
            await mac.pass(3)
            #expect(windows[1].drawn != homes[1])
            mac.locked = false
            await mac.pass(20)
            windows[0].app.mute = false
            await mac.pass(5)
            #expect(windows.map(\.drawn) == homes)
            for run in runs { #expect(try await desk.rpc("close", on: run)["closed"] == true) }
            for window in windows { mac.quit(window.app) }
        }
    }

    /// The first one is on its way home while macOS still brings the second one along.
    @Test(arguments: [0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5]) func theUserComesBackWhileADisplayConnects(after: TimeInterval) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let homes = [CGRect(x: 120, y: 90, width: 600, height: 400), CGRect(x: 320, y: 190, width: 500, height: 300)]
            let windows = homes.map { mac.open(mac.launch("/bin/ls"), $0) }
            await mac.pass(1)
            (mac.locked, mac.remembered) = (true, [windows[0]])
            let first = try await desk.rpc("open", ["task": "tests", "run": true])
            await mac.pass(3)
            mac.remembered = [windows[1]]
            mac.after(after) { mac.locked = false }
            let second = try await desk.rpc("open", ["task": "more tests", "run": true])
            await mac.pass(5)
            #expect(windows.map(\.drawn) == homes)
            for run in [first, second] { #expect(try await desk.rpc("close", on: run)["closed"] == true) }
            for window in windows { mac.quit(window.app) }
        }
    }

    /// Both run the same app, so macOS takes the window of one along to the display of the other.
    @Test(arguments: ["peer", "loan", "run"]) func aWindowOfAnotherTaskGoesBackToItsDisplay(kind: String) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            var task: DesktopFields, app: FakeMac.App, window: FakeMac.Window, target: DesktopValue?
            if kind == "loan" {
                app = mac.launch(tool)
                window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
                task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
                target = desk.targets(try await desk.rpc("bind", on: task)).first
            } else if kind == "peer" {
                task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
                (app, window) = try desk.peer(task, tool)
                target = try await desk.attach(task, app, window)
            } else {
                task = try await desk.rpc("open", ["task": "tests", "run": true])
                (app, window) = try desk.peer(task, tool)
                _ = try await desk.rpc("attach", on: task, ["pid": .int(app.pid)])
            }
            await mac.pass(1)
            let place = window.drawn
            (mac.locked, mac.remembered) = (true, [window])
            let run = try await desk.rpc("open", ["task": "more tests", "run": true])
            #expect(try desk.area(run).contains(window.drawn))
            await mac.pass(5)
            mac.locked = false
            await mac.pass(4)
            #expect(window.drawn == place)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            if let target { #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target]) }
            mac.quit(app)
            for item in [run, task] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
        }
    }

    /// The agent has only one of them.
    @Test func theOtherWindowOfABorrowedAppGoesHome() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 320, y: 190, width: 500, height: 300)
            let app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400)), other = mac.open(app, home)
            let loan = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            _ = try await desk.rpc("bind", on: loan)
            await mac.pass(2)
            (mac.locked, mac.remembered) = (true, [other])
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            await mac.pass(3)
            #expect(other.drawn != home)
            mac.locked = false
            await mac.pass(5)
            #expect(other.drawn == home)
            for item in [run, loan] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
            mac.quit(app)
        }
    }

    /// A window that is out when the screen locks has no less time to come back.
    @Test func aWindowThatIsOutWhenTheScreenLocksComesBack() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), place = window.frame, target = try await desk.attach(task, app, window)
            for n in 0..<12 {
                await mac.pass(6)
                try await desk.rpc("heartbeat", on: task)
                let action = n % 2 == 0 ? try await desk.rpc("begin-action", on: task, ["target": target]) : nil
                // Its app is busy, or it would be back at once.
                app.mute = n > 5
                mac.place(window, CGRect(x: 80, y: 120, width: 640, height: 480))
                await mac.pass(0.02 * Double(n / 2) * (n > 5 ? 10 : 1))
                (mac.locked, app.mute) = (true, false)
                await mac.pass(5)
                if let id = action?["receipt"]?.fields?["id"] { try await desk.rpc("end-action", on: task, ["id": id]) }
                await mac.pass(5)
                mac.locked = false
                await mac.pass(3)
                #expect(try window.drawn == place && desk.area(task).contains(window.drawn), "\(n)")
                #expect(try await desk.rpc("status", on: task)["interruptions"] == 0, "\(n)")
            }
            #expect(desk.targets(try await desk.rpc("windows", on: task)) == [target])
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// It is in the strip of Stage Manager by then, and nothing can move it. Its app does answer.
    @Test func aWindowThatCannotBeMovedIsLeftAlone() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 320, y: 190, width: 500, height: 300), app = mac.launch("/bin/ls"), window = mac.open(app, home)
            await mac.pass(1)
            (mac.locked, mac.remembered) = (true, [window])
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            #expect(desk.recorder.saved.guests?.count == 1)
            window.drawn = CGRect(x: 16, y: 355, width: 102, height: 102)
            mac.locked = false
            await mac.pass(10)
            #expect(desk.recorder.saved.guests == nil)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
            mac.quit(app)
        }
    }

    /// The screen locks just when Offstage looks whether the user closed a window.
    @Test func aStandingDisplayKeepsItsWindowsThroughALock() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let screen = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            _ = try await mac.finish { try await desk.recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
            for n in 0..<4 {
                mac.locksAfter = n
                await mac.pass(5)
                #expect(mac.locked)
                mac.locked = false
                await mac.pass(2)
                #expect(desk.recorder.screens.first?.windows == [window.number], "\(n)")
            }
            try await mac.finish { try await desk.recorder.removeScreen(screen.id) }
            await mac.pass(0.1)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// The user is back for a moment only.
    @Test func windowsGoBackAfterASecondLock() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, recorder = desk.recorder, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            recorder.spareLife = .seconds(600)
            let app = mac.launch(tool), window = mac.open(app, home)
            for n in 0..<12 {
                let screen = try await mac.finish { try await recorder.createScreen(width: 1920, height: 1080) }
                _ = try await mac.finish { try await recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
                let there = window.drawn
                mac.locked = true
                await mac.pass(2)
                _ = try await mac.finish { try await recorder.removeScreen(screen.id, keep: true) }
                (mac.locked, mac.locksAfter) = (false, n)
                await mac.pass(5)
                (mac.locked, mac.locksAfter) = (false, nil)
                await mac.pass(15)
                #expect(window.drawn == home, "\(n) \(there)")
            }
            recorder.spareLife = .zero
            mac.quit(app)
        }
    }

    /// Only until they are home.
    @Test func aWindowThatIsBackOnTheDisplayKeepsItInUse() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch("/bin/ls"), window = mac.open(app, home)
            await mac.pass(1)
            (mac.locked, mac.remembered) = (true, [window])
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a }), there = window.drawn
            #expect(try desk.area(task).contains(there))
            mac.locked = false
            await mac.pass(3)
            #expect(window.drawn == home)
            mac.place(window, there)
            await mac.pass(1)
            try await desk.rpc("close", on: task, fails: "CLEANUP_PENDING")
            mac.quit(app)
            await mac.pass(1)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// macOS takes windows of the user along to a display that their app was on before. That looked like a display in use, so no task
    /// could start, and the next one connected yet another display.
    @Test(arguments: [true, false]) func aWindowThatMacOSMovedWhileLockedGoesHomeLater(locked: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let app = mac.launch("/bin/ls"), home = CGRect(x: 120, y: 90, width: 600, height: 400), window = mac.open(app, home)
            await mac.pass(1)
            (mac.locked, mac.asleep, mac.remembered) = (locked, locked, [window])
            for _ in 0..<3 {
                let run = try await desk.rpc("open", ["task": "tests", "run": true]), place = try desk.area(run)
                #expect(place.intersects(window.drawn) == locked)
                #expect(try await desk.rpc("close", on: run)["closed"] == true)
                #expect(try await desk.rpc("list")["displays"]?.items?.first?.fields?["state"] == "free")
            }
            #expect(mac.connections == 1)
            (mac.locked, mac.asleep) = (false, false)
            await mac.pass(1)
            #expect(window.drawn == home)
            desk.recorder.spareLife = .zero
            mac.quit(app)
        }
    }

    /// Nobody can move the windows back until the user has unlocked the screen.
    @Test(arguments: [true, false]) func aDisplayThatIsRemovedWhileLockedGivesItsWindowsBackLater(keep: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, recorder = desk.recorder
            recorder.spareLife = keep ? .seconds(600) : .zero
            let app = mac.launch(tool), home = CGRect(x: 120, y: 90, width: 600, height: 400), window = mac.open(app, home)
            let screen = try await mac.finish { try await recorder.createScreen(width: 1920, height: 1080) }
            _ = try await mac.finish { try await recorder.place(.window(WindowQuery(id: window.number)), on: screen.id, at: nil) }
            #expect(window.drawn != home)
            // Its app opened this one there by itself.
            let other = mac.launch(tool), there = window.drawn
            let extra = mac.open(app, there.offsetBy(dx: 40, dy: 40)), late = mac.open(other, there.offsetBy(dx: 80, dy: 80))
            mac.locked = true
            await mac.pass(5)
            let removal = try await mac.finish { try await recorder.removeScreen(screen.id, keep: true) }
            #expect(removal == .later && recorder.screens.isEmpty)
            await mac.pass(30)
            #expect(window.drawn != home && mac.screens.count == 2)
            // It is busy when the user is back.
            (app.mute, other.mute) = (true, true)
            mac.locked = false
            await mac.pass(4)
            #expect(mac.screens.count == 2)
            app.mute = false
            #expect(try await desk.until(10) { window.drawn == home })
            await mac.pass(30)
            #expect(mac.screens.count == 2)
            other.mute = false
            #expect(try await desk.until(10) { mac.screens.count == (keep ? 2 : 1) })
            #expect(try await desk.until(3) { !there.intersects(late.drawn) })
            #expect(window.drawn == home && !there.intersects(extra.drawn))
            recorder.spareLife = .zero
            for app in [app, other] { mac.quit(app) }
        }
    }

    /// Its command went on, and nobody else would let it continue. A task of an agent waits for the agent.
    @Test func aRunGoesOnWhenItsDisplayIsBack() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            mac.mirrored = Set(mac.screens.keys).subtracting([FakeMac.main])
            await mac.pass(10)
            for item in [task, run] { #expect(try await desk.rpc("status", on: item)["reason"] == "DISPLAY_CHANGED") }
            mac.mirrored = []
            await mac.pass(10)
            #expect(try await desk.rpc("status", on: run)["state"] == "running")
            #expect(try await desk.rpc("status", on: task)["state"] == "paused")
            mac.quit(command)
            for item in [run, task] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
        }
    }

    /// The client sends it again, to the updated one.
    @Test func aRequestThatAnUpdateCutsOffIsSentAgain() async throws {
        try await FakeDesk.run { desk in
            let request = DesktopRequest("open", args: ["task": "late"].merging(area) { a, _ in a })
            let reply = try await desk.mac.finish {
                async let reply = desk.service.handle(request)
                try await mac.sleep(.milliseconds(300))
                await desk.service.pauseForRestart()
                return await reply
            }
            #expect(reply.code == "RESTARTING")
            try await desk.restart()
            let again = try await desk.mac.finish { await desk.service.handle(request) }
            #expect(again.ok)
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

    /// For a window in the strip of Stage Manager, WindowServer reports the thumbnail. Up to 0.10.4 a user who turned to that window
    /// while a display came or went found it as small as the thumbnail.
    @Test(arguments: [0.5, 2, 4]) func aWindowFromTheStripKeepsItsSize(turned: TimeInterval) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 250, y: 100, width: 1000, height: 632)
            let window = mac.open(mac.launch(tool), home), other = mac.open(mac.launch(tool), home)
            func change(_ work: () async throws -> DesktopFields) async throws -> DesktopFields {
                window.drawn = CGRect(x: 16, y: 355, width: 102, height: 102)
                mac.after(turned) { window.drawn = window.frame }
                // macOS pushes the one on the stage aside.
                mac.after(1) { mac.place(other, home.offsetBy(dx: 200, dy: 40)) }
                let reply = try await work()
                await mac.pass(8)
                #expect(window.frame == home)
                #expect(other.frame == home)
                return reply
            }
            let batch = try await change { try await desk.rpc("reserve", ["task": "strip"].merging(area) { a, _ in a }) }
            _ = try await change { try await desk.rpc("close", on: batch) }
            #expect(mac.connections == 1)
            #expect(mac.screens.count == 1)
        }
    }

    /// The same while the user unlocks the screen. Nobody could ask the app before.
    @Test(arguments: [0.3, 0.8, 1.2], [1, 2.5]) func aWindowFromTheStripKeepsItsSizeAfterALock(unlocked: TimeInterval, turned: TimeInterval) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 250, y: 100, width: 1000, height: 632), window = mac.open(mac.launch("/bin/ls"), home)
            await mac.pass(1)
            window.drawn = CGRect(x: 16, y: 355, width: 102, height: 102)
            mac.locked = true
            mac.after(unlocked) { mac.locked = false }
            mac.after(turned) { window.drawn = window.frame }
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            await mac.pass(8)
            #expect(window.frame == home)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
            mac.quit(window.app)
        }
    }

    /// A display that is removed before a later one stays connected as a spare. What the user left on it goes to their screen.
    @Test func aWindowFromTheStripOfARemovedDisplayKeepsItsSize() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let first = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            let second = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            let bounds = try #require(mac.screens.values.first { $0.minX == mac.screens[FakeMac.main]?.maxX })
            let window = mac.open(mac.launch(tool), CGRect(x: bounds.minX + 330, y: bounds.minY + 190, width: 640, height: 480))
            window.drawn = CGRect(x: bounds.minX + 15, y: bounds.minY + 490, width: 106, height: 97)
            _ = try await mac.finish { try await desk.recorder.removeScreen(first.id) }
            #expect(window.frame.size == CGSize(width: 640, height: 480))
            #expect(mac.screens.count == 3)
            _ = try await mac.finish { try await desk.recorder.removeScreen(second.id) }
        }
    }

    /// In 0.10.1 the sixth time was the end of it: the window stayed on the user's screen and the task could not go on.
    @Test func aWindowComesBackEveryTime() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "restless"].merging(area) { a, _ in a }), area = try desk.area(task)
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            let away = CGRect(x: 80, y: 120, width: 640, height: 480)
            for _ in 0..<12 {
                mac.place(window, away)
                await mac.pass(2)
                #expect(area.contains(window.drawn))
            }
            #expect(try await desk.rpc("status", on: task)["state"] == "running")

            // It leaves again as soon as it is back. The task pauses, and the window still comes back.
            var going = true
            mac.every(0.5, while: { going }) { mac.place(window, away) }
            #expect(try await desk.until(6) { try await desk.rpc("status", on: task)["reason"] == "WINDOW_ESCAPED" })
            await mac.pass(3)
            going = false
            await mac.pass(1)
            #expect(area.contains(window.drawn))
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            mac.place(window, away)
            await mac.pass(1)
            #expect(area.contains(window.drawn))
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// In 0.10.1 an app that had been in front once before `attach` could never be attached.
    @Test func anAppThatWentBackToTheBackgroundCanBeAttached() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "eager"].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            mac.activate(app)
            await mac.pass(0.5)
            mac.front = nil
            try await desk.rpc("attach", on: task, ["pid": .int(app.pid), "window": .int(window.number)], fails: "ISOLATION_BREACH")
            try await desk.rpc("status", on: task)
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            try await desk.attach(task, app, window)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    // MARK: Display sizes

    @Test func aSizeThatAPresetHoldsIsNotConnected() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let sizes = try await desk.rpc("list")["sizes"]?.items?.compactMap(\.fields)
            #expect(sizes == [["width": 1512, "height": 982, "default": true], ["width": 1920, "height": 1080], ["width": 2560, "height": 1440]])
            // Each answer names the smallest one that holds it.
            for (width, height, preset) in [(600, 800, "1512 × 982"), (1400, 1000, "1920 × 1080"), (1000, 1200, "2560 × 1440")] {
                for op in ["open", "reserve"] {
                    let request = DesktopRequest(op, args: ["task": "custom", "executable": .string(tool), "width": .int(width), "height": .int(height)])
                    let reply = try await mac.finish { await desk.service.handle(request) }
                    #expect(reply.code == "USE_PRESET")
                    #expect(reply.error?.contains(preset) == true)
                }
            }
            #expect(mac.connections == 0)
            // Nothing holds this one.
            let large = try await desk.rpc("open", ["task": "large", "executable": .string(tool), "width": 3000, "height": 1600])
            #expect(try desk.area(large).size == CGSize(width: 3000, height: 1600))
            #expect(mac.connections == 1)
            #expect(try await desk.rpc("close", on: large)["closed"] == true)
        }
    }

    @Test func aTaskWithoutASizeTakesTheSmallestFreeDisplay() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            func open(_ op: String, _ size: DesktopFields = [:]) async throws -> DesktopFields {
                try await desk.rpc(op, ["task": "any", "executable": .string(tool)].merging(size) { a, _ in a })
            }
            let large = try await open("open", ["width": 2560, "height": 1440]), middle = try await open("open", ["width": 1920, "height": 1080])
            for task in [large, middle] { #expect(try await desk.rpc("close", on: task)["closed"] == true) }
            let first = try await open("open"), second = try await open("reserve")
            #expect(first["display"] == middle["display"])
            #expect(second["display"] == large["display"])
            #expect(mac.connections == 2)
            // None is free now, and a size that was asked for is what it gets.
            let third = try await open("open")
            #expect(try desk.area(third).size == CGSize(width: 1512, height: 982))
            #expect(try await desk.rpc("close", on: first)["closed"] == true)
            let exact = try await open("open", ["width": 1512, "height": 982])
            #expect(exact["display"] != middle["display"])
            #expect(mac.connections == 4)
        }
    }

    /// The display is taller than the area by its menu bar, so a maximized window is as large as the area.
    @Test(arguments: [24.0, 30, 37]) func aMaximizedWindowFillsTheArea(menuBar: Double) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            mac.menuBar = menuBar
            for size in [CGSize(width: 1920, height: 1080), CGSize(width: 2560, height: 1440)] {
                let task = try await desk.rpc("open", ["task": "bar", "executable": .string(tool), "width": .int(Int(size.width)), "height": .int(Int(size.height))])
                let place = try #require(task["workspace"]?.fields), work = try #require(place["workArea"]?.fields)
                #expect(try desk.area(task).size == size)
                // The first display finds out how tall a lower menu bar is.
                if menuBar >= 30 || size.width > 1920 { #expect(work["height"] == .number(size.height)) }
            }
            #expect(mac.connections == (menuBar > 30 ? 3 : 2))
            #expect(mac.screens.count == 3)
        }
    }

    // MARK: Requests that cannot work

    @Test func aWindowOnAVirtualDisplayIsNotBorrowed() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let screen = try await mac.finish { try await desk.recorder.createScreen(width: 1920, height: 1080) }
            let bounds = try #require(mac.screens.values.first { $0.width == 1920 })
            // The app put it there by itself.
            let window = mac.open(mac.launch(tool), CGRect(x: bounds.minX + 100, y: bounds.minY + 100, width: 400, height: 300))
            for place in [["screen": .string(screen.id)], [:]] as [DesktopFields] {
                try await desk.rpc("open", ["task": "borrow", "window": .int(window.number)].merging(place) { a, _ in a }, fails: "ON_DISPLAY")
            }
            _ = try await mac.finish { try await desk.recorder.removeScreen(screen.id) }
        }
    }

    // MARK: Borrowed apps

    /// The user's app opens a window because of the agent, and another one later for the user.
    @Test(arguments: [true, false]) func newWindowsOfABorrowedAppComeAlong(follow: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool)
            let home = CGRect(x: 100, y: 80, width: 640, height: 480), window = mac.open(app, home)
            let own = mac.open(app, CGRect(x: 700, y: 200, width: 500, height: 400))
            let task = try await desk.rpc("open", ["task": "borrow", "window": .int(window.number)].merging(follow ? [:] : ["follow": false]) { a, _ in a })
            let area = try desk.area(task)
            #expect(desk.windows(try await desk.rpc("bind", on: task)) == [window.number])
            await mac.pass(0.5)
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil })
            session.lastInput = mac.uptime
            await mac.pass(1)
            let place = CGRect(x: 200, y: 150, width: 400, height: 300), new = mac.open(app, place)
            await mac.pass(1.5)
            #expect(area.contains(new.drawn) == follow)
            #expect(desk.windows(try await desk.rpc("windows", on: task)) == (follow ? [window.number, new.number] : [window.number]))
            // It opened next to the borrowed one.
            session.lastInput = mac.uptime
            let beside = mac.open(app, CGRect(x: window.frame.minX + 40, y: window.frame.minY + 40, width: 420, height: 300))
            await mac.pass(4)
            #expect(desk.windows(try await desk.rpc("windows", on: task)).contains(beside.number) == follow)
            // Long after the agent did anything.
            let users = mac.open(app, CGRect(x: 300, y: 300, width: 300, height: 200))
            await mac.pass(1.5)
            #expect(users.drawn.minX == 300)
            #expect(own.drawn.minX == 700)
            // The app may resize its window. It still goes back.
            if follow { mac.place(new, CGRect(origin: new.frame.origin, size: CGSize(width: 520, height: 360))) }
            await mac.pass(1.5)
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            #expect(new.drawn == (follow ? CGRect(x: 200, y: 150, width: 520, height: 360) : place))
            if follow { #expect(mac.bounds(mac.mainDisplay).contains(beside.drawn)) }
        }
    }

    /// The agent drags it by its title bar or a corner, or the app chooses another size. It stayed on the virtual display then.
    @Test(arguments: [CGSize(width: 600, height: 400), CGSize(width: 720, height: 460), CGSize(width: 480, height: 300)], [false, true])
    func aBorrowedWindowGoesBackAfterItChanged(size: CGSize, fixed: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            window.fixed = fixed
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            try await desk.rpc("bind", on: task)
            mac.place(window, CGRect(origin: CGPoint(x: window.frame.minX - 40, y: window.frame.minY - 30), size: size))
            await mac.pass(0.1)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            // Nobody else can give a window of a fixed size its old one.
            #expect(window.drawn == CGRect(origin: home.origin, size: fixed ? size : home.size))
            mac.quit(app)
        }
    }

    /// Somebody put it somewhere else on the user's screen in the meantime, or on another virtual display. That is where it stays.
    @Test(arguments: [true, false]) func aBorrowedWindowThatIsNoLongerThereStaysWhereItIs(onScreen: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
            let other = try desk.area(try await desk.rpc("open", ["task": "other", "executable": .string(tool)].merging(area) { a, _ in a }))
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            let place = onScreen ? CGRect(x: 300, y: 200, width: 600, height: 400) : CGRect(x: other.minX + 50, y: other.minY + 60, width: 640, height: 420)
            try await desk.rpc("bind", on: task)
            mac.place(window, place)
            await mac.pass(5)
            #expect(window.frame == place)
            #expect(try await desk.rpc("status", on: task)["reason"] == "STALE_TARGET")
            try await desk.rpc("close", on: task, fails: "CLEANUP_PENDING")
            #expect(window.frame == place)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    enum Own: CaseIterable { case moves, grows, shrinks, grewPastTheEdge, movedPastTheEdge }
    private func change(_ window: FakeMac.Window, _ own: Own, in area: CGRect) -> CGRect {
        var frame = window.frame
        switch own {
        case .moves: frame = frame.offsetBy(dx: 80, dy: 60)
        case .grows: frame.size = CGSize(width: frame.width + 90, height: frame.height + 70)
        case .shrinks: frame.size = CGSize(width: frame.width - 120, height: frame.height - 80)
        case .grewPastTheEdge: frame.size.width = area.maxX - frame.minX + 150
        case .movedPastTheEdge: frame.origin.x = area.maxX - frame.width + 150
        }
        return frame
    }

    /// Many apps resize their window after a click. Only a program that the agent started itself was followed (0.10.9, reported 2027-01-02).
    @Test(arguments: Own.allCases, [true, false]) func aWindowThatItsAppChangesStaysUsable(own: Own, borrowed: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let app: FakeMac.App, window: FakeMac.Window, task: DesktopFields, target: DesktopValue
            if borrowed {
                app = mac.launch(tool)
                window = mac.open(app, home)
                task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
                target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            } else {
                task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
                (app, window) = try desk.peer(task, tool)
                target = try await desk.attach(task, app, window)
            }
            let area = try desk.area(task)
            @MainActor func click() async throws {
                try await desk.rpc("click", on: task, ["target": target, "x": .number(window.frame.midX - area.minX), "y": .number(window.frame.midY - area.minY)])
            }
            try await click()
            let changed = change(window, own, in: area)
            let old = window.frame
            mac.place(window, changed)
            // At once, with the place from before. What is there now is something else if the window moved.
            let at: DesktopFields = ["target": target, "x": .number(old.minX + 100 - area.minX), "y": .number(old.minY + 100 - area.minY)]
            let code = try await desk.send("click", on: task, at).code
            #expect(code == (window.drawn.origin == old.origin ? nil : "WINDOW_MOVED"))
            await mac.pass(4)
            let frame = try #require(desk.targets(try await desk.rpc("windows", on: task)) == [target] ? window.drawn : nil)
            #expect(area.contains(frame))
            if area.contains(changed) { #expect(frame == changed) } else if borrowed { #expect(frame.size == changed.size) }
            try await click()
            let status = try await desk.rpc("status", on: task)
            #expect(status["state"] == "running" && status["interruptions"] == 0)
            if !borrowed { mac.quit(app) }
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            if borrowed { #expect(window.drawn == home) }
        }
    }

    /// Nobody looked after its windows while the task was paused, and no number of attempts helped.
    @Test(arguments: [true, false]) func aTaskResumesAfterItsWindowChanged(borrowed: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400)
            let app: FakeMac.App, window: FakeMac.Window, task: DesktopFields
            if borrowed {
                app = mac.launch(tool)
                window = mac.open(app, home)
                task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
                try await desk.rpc("bind", on: task)
            } else {
                task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
                (app, window) = try desk.peer(task, tool)
                try await desk.attach(task, app, window)
            }
            try await desk.rpc("pause", on: task)
            mac.place(window, window.frame.offsetBy(dx: 40, dy: 30))
            await mac.pass(1)
            #expect(try await desk.rpc("resume", on: task)["state"] == "running")
            await mac.pass(2)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 1)
            if !borrowed { mac.quit(app) }
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// The user operates the window in Offstage. A click resizes it, or the user drags it by its title bar.
    @Test(arguments: [true, false]) func aWindowChangesWhileTheUserOperatesIt(dragged: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            @MainActor func now() throws -> DesktopOverview { try #require(desk.service.overview.first) }
            try await mac.finish { try await desk.service.operate(.takeOver, on: now()) }
            @MainActor func send(_ action: VirtualInput.Action) throws { try desk.service.manualInput(action, window: window.number, on: now()) }
            try send(.move(CGPoint(x: 200, y: 100)))
            try send(.down)
            if !dragged { try send(.up) }
            for step in 1...3 {
                var next = window.frame.offsetBy(dx: 20, dy: 10)
                if !dragged { next.size.width += 30 }
                mac.place(window, next)
                // The pointer moves before WindowServer shows it, and after.
                for pause in [0, 0.05] {
                    await mac.pass(pause)
                    try send(.move(CGPoint(x: 200 + 20 * step, y: 100 + 10 * step)))
                }
                if !dragged { try send(.down); try send(.up) }
            }
            if dragged {
                await mac.pass(1)
                var shown: CGRect?
                desk.service.onChange = { shown = desk.service.overview.first?.layout.windows.first?.frame }
                try send(.up)
                let area = try desk.area(task)
                #expect(shown == window.frame.offsetBy(dx: -area.minX, dy: -area.minY))
                desk.service.onChange = nil
            }
            await mac.pass(1)
            try send(.move(CGPoint(x: 240, y: 140)))
            #expect(try now().manual)
            try await mac.finish { try await desk.service.operate(.handBack, on: now()) }
            await mac.pass(1)
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A window that is partly off the display cannot be used. The user may be the one who moves it while the task is paused.
    @Test(arguments: [true, false]) func aBorrowedWindowIsBroughtBackWhenTheTaskGoesOn(byUser: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), area = try desk.area(task)
            try await desk.rpc("bind", on: task)
            @MainActor func operate(_ action: DesktopService.OperatorAction) async throws {
                let item = try #require(desk.service.overview.first)
                try await mac.finish { try await desk.service.operate(action, on: item) }
            }
            if byUser { try await operate(.pause) } else { try await desk.rpc("pause", on: task) }
            let outside = change(window, .movedPastTheEdge, in: area)
            mac.place(window, outside)
            await mac.pass(3)
            #expect(window.drawn == outside)
            if byUser {
                // The user paused it, so the agent cannot go on and must not touch the window either.
                try await desk.rpc("status", on: task)
                try await desk.rpc("resume", on: task, fails: "CONTROL_REVOKED")
                #expect(window.drawn == outside)
            }
            if byUser { try await operate(.handBack) } else { try await desk.rpc("resume", on: task) }
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            #expect(area.contains(window.drawn))
            await mac.pass(4)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 1)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// The agent calculated with the place it knew. It hears of the new one with the refusal, and a second attempt is meant.
    @Test func coordinatesFromBeforeAMoveAreRefusedOnce() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), area = try desk.area(task)
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            let x = window.frame.minX - area.minX + 100, y = window.frame.minY - area.minY + 100
            for (op, extra) in [("click", [:]), ("move", [:]), ("scroll", ["dx": 0, "dy": 20]), ("drag", ["toX": .number(x + 40), "toY": .number(y)])] as [(String, DesktopFields)] {
                let at: DesktopFields = ["target": target, "x": .number(x), "y": .number(y)].merging(extra) { a, _ in a }
                mac.place(window, window.frame.offsetBy(dx: 10, dy: 0))
                await mac.pass(2)
                // A loop in the background sends these, and the agent does not see the reply.
                try await desk.rpc("heartbeat", on: task)
                try await desk.rpc("progress", on: task, ["completed": 3, "total": 2], fails: "INVALID_ARGUMENT")
                let reply = try await desk.rpc(op, on: task, at, fails: "WINDOW_MOVED")
                #expect(reply["windows"]?.items?.first?.fields?["frame"]?.fields?["x"]?.double == Double(window.frame.minX - area.minX))
                try await desk.rpc(op, on: task, at)
            }
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            mac.quit(app)
        }
    }

    /// The user plugs in a monitor, and macOS moves the virtual display with everything on it. In the task's area nothing has moved.
    @Test(arguments: [true, false]) func aDisplayThatMovesIsNoMoveOfTheWindow(paused: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), area = try desk.area(task)
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            let inside = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
            if paused { try await desk.rpc("pause", on: task) }
            mac.plugIn(CGRect(x: 0, y: 2000, width: 1920, height: 1080), moving: 1920)
            await mac.pass(6)
            if paused { try await desk.rpc("resume", on: task) }
            try await desk.rpc("click", on: task, ["target": target, "x": .number(inside.minX + 100), "y": .number(inside.minY + 100)])
            #expect(window.drawn == inside.offsetBy(dx: area.minX + 1920, dy: area.minY))
            #expect(try await desk.rpc("status", on: task)["interruptions"] == (paused ? 1 : 0))
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// The user paused the task and took the window back. Plugging in a monitor must not move it again.
    @Test func aWindowTheUserTookBackStaysWhenAMonitorIsPluggedIn() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            try await desk.rpc("bind", on: task)
            try await desk.rpc("pause", on: task)
            let place = CGRect(x: 300, y: 200, width: 600, height: 400)
            mac.place(window, place)
            await mac.pass(2)
            mac.plugIn(CGRect(x: 0, y: 2000, width: 1920, height: 1080), moving: 1920)
            await mac.pass(6)
            #expect(window.drawn == place)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Its window is not there yet when the agent gives control back. Before it is, the user decides otherwise.
    @Test func theUserLeavesWhileTheAgentGivesBack() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            try await desk.rpc("bind", on: task)
            try await desk.rpc("take-over", on: task)
            let outside = change(window, .movedPastTheEdge, in: try desk.area(task))
            mac.hide(window)
            await mac.pass(0.5)
            mac.after(0.3) { MainActor.assumeIsolated { if let item = desk.service.overview.first { desk.service.leave(item) } } }
            mac.after(0.35) { MainActor.assumeIsolated { mac.place(window, outside); mac.show(window) } }
            try await desk.rpc("give-back", on: task, fails: "CONTROL_REVOKED")
            await mac.pass(2)
            #expect(window.drawn == outside)
            mac.quit(app)
            let item = try #require(desk.service.overview.first)
            _ = try await mac.finish { try await desk.service.operate(.stop, on: item) }
        }
    }

    /// When displays change, macOS sends a window back to the screen where the user last had it. That is not the user taking it back.
    @Test(arguments: [false, true]) func aWindowThatMacOSSendsHomeComesBack(asleep: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), area = try desk.area(task)
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first), inside = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
            try await desk.rpc("pause", on: task)
            await mac.pass(2)
            // No window shows while the screens sleep.
            if asleep { mac.hide(window); await mac.pass(3) }
            mac.plugIn(CGRect(x: 0, y: 2000, width: 1920, height: 1080), moving: 1920)
            if asleep { mac.show(window) }
            mac.place(window, home)
            await mac.pass(6)
            #expect(window.drawn == inside.offsetBy(dx: area.minX + 1920, dy: area.minY))
            try await desk.rpc("resume", on: task)
            try await desk.rpc("click", on: task, ["target": target, "x": .number(inside.minX + 100), "y": .number(inside.minY + 100)])
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// A movie of the window goes on while the task is paused, and nobody brings a borrowed window back then.
    @Test func aMovieGoesOnWhileTheWindowReachesPastTheEdge() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool), window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            try await desk.rpc("pause", on: task)
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil })
            session.streamTarget = target.text
            mac.place(window, change(window, .grewPastTheEdge, in: try desk.area(task)))
            await mac.pass(5)
            #expect(session.streamTarget != nil && session.gate.reason == "PAUSED")
            // It is gone for a moment, twice. Each time counts for itself.
            for _ in 0..<2 {
                mac.hide(window)
                await mac.pass(1)
                mac.show(window)
                await mac.pass(4)
            }
            #expect(session.streamTarget != nil && session.gate.reason == "PAUSED")
            try await desk.rpc("resume", on: task)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            mac.quit(app)
        }
    }

    /// The agent holds a modifier key for several clicks, and the first one resizes the window.
    @Test func keysStayDownWhenTheWindowChanges() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool), target = try await desk.attach(task, app, window)
            app.key = window
            try await desk.rpc("move", on: task, ["target": target, "x": 120, "y": 120])
            try await desk.rpc("key-down", on: task, ["target": target, "code": 56])
            for own in [Own.grows, .moves] {
                mac.place(window, change(window, own, in: try desk.area(task)))
                await mac.pass(2)
                #expect(try await desk.rpc("status", on: task)["keysHeld"] == 1)
            }
            // The pointer is no longer where it was in the window.
            try await desk.rpc("click", on: task, ["target": target], fails: "NOT_POSITIONED")
            try await desk.rpc("key-up", on: task, ["target": target, "code": 56])
            #expect(try await desk.rpc("status", on: task)["keysHeld"] == 0)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// The window follows the pointer for longer than it takes to look at it again.
    @Test func aSlowDragIsNotDisturbed() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)]), area = try desk.area(task)
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            let x = window.frame.minX - area.minX + 100, y = window.frame.minY - area.minY + 10
            try await desk.rpc("down", on: task, ["target": target, "x": .number(x), "y": .number(y)])
            for step in 1...3 {
                mac.place(window, window.frame.offsetBy(dx: 20, dy: 0))
                await mac.pass(1.5)
                try await desk.rpc("move", on: task, ["target": target, "x": .number(x + Double(20 * step)), "y": .number(y)])
            }
            // It catches up with the pointer a little later.
            mac.place(window, window.frame.offsetBy(dx: 5, dy: 0))
            await mac.pass(1.5)
            try await desk.rpc("up", on: task, ["target": target])
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// Offstage shows the user where the windows are and takes their clicks there.
    @Test func theUserSeesAWindowThatMovesByItself() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
            let (app, window) = try desk.peer(task, tool)
            try await desk.attach(task, app, window)
            for action in [DesktopService.OperatorAction.takeOver, .leave] {
                let item = try #require(desk.service.overview.first)
                try await mac.finish { try await desk.service.operate(action, on: item) }
                mac.place(window, window.frame.offsetBy(dx: 30, dy: 20))
                await mac.pass(0.5)
                let area = try desk.area(task)
                #expect(desk.service.overview.first?.layout.windows.first?.frame == window.frame.offsetBy(dx: -area.minX, dy: -area.minY))
            }
            // Mission Control shows it elsewhere for a while. That is not its place.
            let place = desk.service.overview.first?.layout.windows.first?.frame
            mac.spread(by: "com.apple.dock", layer: 18, to: Spread.missionControl.place)
            await mac.pass(3)
            #expect(desk.service.overview.first?.layout.windows.first?.frame == place)
            mac.gather()
            await mac.pass(4)
            let item = try #require(desk.service.overview.first)
            try await mac.finish { try await desk.service.operate(.handBack, on: item) }
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Offstage ends without a word and cannot go on with the task. It has to know the window again that the app or the agent has moved meanwhile.
    @Test(arguments: [true, false]) func aBorrowedWindowThatMovedIsRecovered(dragged: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, home = CGRect(x: 120, y: 90, width: 600, height: 400), app = mac.launch(tool), window = mac.open(app, home)
            let task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
            let target = try #require(desk.targets(try await desk.rpc("bind", on: task)).first)
            if dragged {
                let area = try desk.area(task), x = window.frame.minX - area.minX + 100, y = window.frame.minY - area.minY + 10
                mac.after(0.1) { MainActor.assumeIsolated { mac.place(window, window.frame.offsetBy(dx: 40, dy: 30)) } }
                try await desk.rpc("drag", on: task, ["target": target, "x": .number(x), "y": .number(y), "toX": .number(x + 40), "toY": .number(y + 30)])
            } else { mac.place(window, window.frame.offsetBy(dx: 40, dy: 30)) }
            await mac.pass(2)
            #expect(window.drawn != home)
            desk.service.sessions = [:]
            await mac.pass(1)
            #expect(try await desk.rpc("recover", on: task)["restored"] == true)
            #expect(window.drawn == home)
            mac.quit(app)
        }
    }

    /// A command of `offstage run` operates the windows it opened, by window and by program.
    @Test func commandsInsideARunShareItsDisplay() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true, "width": 1920, "height": 1080])
            let inside: DesktopFields = ["inside": try #require(run["session"])], area = try desk.area(run)
            @MainActor func start() async throws -> FakeMac.App {
                let app = mac.launch(tool)
                _ = try await desk.rpc("attach", on: run, ["pid": .int(app.pid)])
                return app
            }
            let app = try await start(), window = mac.open(app, CGRect(x: area.minX + 100, y: area.minY + 80, width: 640, height: 480))
            let one = try await desk.rpc("open", ["task": "one", "window": .int(window.number)].merging(inside) { a, _ in a })
            #expect(one["screen"] == run["screen"] && one["run"] == run["session"])
            #expect(desk.windows(try await desk.rpc("bind", on: one)) == [window.number])
            #expect(try await desk.rpc("list")["displays"]?.items?.compactMap { $0.fields?["task"]?.text } == ["tests"])
            // The command still has its window afterwards.
            #expect(try await desk.rpc("close", on: one)["closed"] == true)
            #expect(!app.ended && area.contains(window.drawn))

            let two = try await desk.rpc("open", ["task": "two", "executable": .string(tool)].merging(inside) { a, _ in a })
            let other = try await start(), second = mac.open(other, CGRect(x: area.minX + 300, y: area.minY + 200, width: 500, height: 400))
            #expect(desk.windows(try await desk.rpc("attach", on: two, ["pid": .int(other.pid), "window": .int(second.number)])) == [second.number])
            #expect(mac.connections == 1)

            // A window of the user's is borrowed as always, on a display of its own.
            let theirs = mac.launch(tool), home = CGRect(x: 120, y: 90, width: 600, height: 400), own = mac.open(theirs, home)
            let three = try await desk.rpc("open", ["task": "three", "window": .int(own.number)].merging(inside) { a, _ in a })
            #expect(three["screen"] != run["screen"] && three["run"] == nil)
            #expect(desk.windows(try await desk.rpc("bind", on: three)) == [own.number])
            #expect(try await desk.rpc("close", on: three)["closed"] == true)
            #expect(own.drawn == home)

            // The task is still open when the run ends.
            for app in [app, other] { mac.quit(app) }
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
            #expect(try await desk.rpc("list")["sessions"]?.items?.isEmpty == true)
        }
    }

    /// A night of tests in `offstage run` starts hundreds of thousands of programs.
    @Test func programsOfARunLeaveNoPortsBehind() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            let command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            var programs: [FakeMac.App] = []
            for step in 0..<40 {
                // Some register just before Offstage takes its regular look.
                await mac.pass(0.17 + Double(step % 10) * 0.001)
                programs.append(mac.launch(tool, by: command))
                if step % 4 == 3 { mac.quit(programs[step - 2]) }
            }
            await mac.pass(1)
            #expect(mac.keptPorts.isEmpty)
            // Its first window can come 60 ms after it registers.
            #expect(programs.allSatisfy { mac.assigned[$0.pid, default: 9] < 0.06 })
            for app in programs + [command] where !app.ended { mac.quit(app) }
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// On a busy Mac `NSApplication.init` takes as long as it takes. A program without AppKit is not waited for forever.
    @Test(arguments: [0.05, 0.2, 0.6, nil]) func aProgramThatStartsSlowlyLeavesNoPortBehind(initializes: TimeInterval?) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            let command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            let program = mac.launch(tool, by: command, initializes: initializes)
            await mac.pass(2)
            #expect(mac.keptPorts.isEmpty)
            let ready = initializes ?? 1
            #expect(abs(mac.assigned[program.pid, default: 9] - ready) < 0.01)
            for app in [program, command] { mac.quit(app) }
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// Offstage knows the number of a program it starts before that registers as an app.
    @Test(arguments: [0.02, 0.3, 6]) func aProgramThatRegistersLateLeavesNoPortBehind(delay: TimeInterval) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer"].merging(area) { a, _ in a })
            let app = mac.launch(tool, registersAfter: delay)
            _ = try await desk.rpc("attach", on: task, ["pid": .int(app.pid), "window": 1, "wait": .int(Int(delay * 1000))], fails: "INSTANCE_NOT_READY")
            await mac.pass(1)
            #expect(mac.keptPorts.isEmpty)
            #expect(mac.assigned[app.pid, default: 9] < 0.06)
            mac.quit(app)
            _ = try await desk.rpc("close", on: task)
        }
    }

    @Test func anAppOfTheUserThatGetsTheNumberOfALostPeerIsLeftAlone() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "peer"].merging(area) { a, _ in a })
            let app = mac.launch(tool, registersAfter: 60)
            _ = try await desk.rpc("attach", on: task, ["pid": .int(app.pid), "window": 1, "wait": 100], fails: "INSTANCE_NOT_READY")
            mac.quit(app)
            await mac.pass(1)
            let users = mac.launch("/bin/cat", pid: app.pid)
            await mac.pass(1)
            #expect(mac.assigned[users.pid] == nil)
            mac.quit(users)
            _ = try await desk.rpc("close", on: task)
        }
    }

    /// A program that registers while the menu bar icon changes costs WindowServer a port for good. The guard is one, and each command starts it.
    @Test func theGuardOfACommandStartsBeforeItsTaskShows() async throws {
        try await FakeDesk.run { desk in
            var shown: [Int] = []
            desk.mac.guardStarts = { shown.append(desk.service.overview.count) }
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            #expect(shown.first == 0)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// 0.10.6 did not write down since when it asks launchd about apps that hide their environment.
    @Test func aCommandFromAnOlderVersionStillKnowsItsApps() async throws {
        try await FakeDesk.run { desk in
            let run = try await desk.rpc("open", ["task": "tests", "run": true, "app": "/System/Applications/Calculator.app"])
            let saved = try #require(desk.service.saved.first)
            #expect(saved.rules.since == saved.opened.timeIntervalSince1970 && saved.rules.programs.first?.run == saved.id.uuidString)
            var copy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
            var rules = try #require(copy["rules"] as? [String: Any]), program = try #require((rules["programs"] as? [[String: Any]])?.first)
            #expect(rules.removeValue(forKey: "since") != nil && program.removeValue(forKey: "run") != nil)
            rules["programs"] = [program]
            copy["rules"] = rules
            let old = try JSONDecoder().decode(DesktopSession.Saved.self, from: JSONSerialization.data(withJSONObject: copy))
            #expect(old.rules.since == nil)
            #expect(DesktopSession(old, area: .zero).rules == saved.rules)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// Logging the user out would end the open tasks too. They go on, and what they open belongs to them.
    @Test func noNewTasksWhenWindowServerHasTooManyPorts() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            // Offstage has only just started. The first task waits for the number.
            mac.ports = ServerPorts.full
            try await desk.rpc("open", ["task": "tests", "run": true], fails: "RESTART_NEEDED")
            mac.ports = ServerPorts.full - 1
            await mac.pass(3601)
            let run = try await desk.rpc("open", ["task": "tests", "run": true, "ttl": 3600])
            // It is read again after a while, and sooner when that failed.
            mac.ports = nil
            await mac.pass(601)
            mac.ports = ServerPorts.full
            await mac.pass(62)
            #expect(desk.recorder.ports == ServerPorts.full)
            for more: DesktopFields in [["run": true], ["executable": .string(tool)]] {
                try await desk.rpc("open", ["task": "more"].merging(more) { a, _ in a }, fails: "RESTART_NEEDED")
            }
            #expect(mac.connections == 1)
            #expect(try await desk.rpc("heartbeat", on: run)["state"] == "running")
            mac.ports = 1_000
            await mac.pass(601)
            #expect(desk.recorder.ports == 1_000)
            let next = try await desk.rpc("open", ["task": "more", "run": true])
            for task in [next, run] { #expect(try await desk.rpc("close", on: task)["closed"] == true) }
        }
    }

    @Test(arguments: [true, false]) func aProgramThatNeverAnswersIsAskedLessAndLess(window: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            let command = mac.launch(tool)
            command.mute = true
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            let area = try desk.area(run)
            if window { _ = mac.open(command, CGRect(x: area.minX + 80, y: area.minY + 80, width: 640, height: 480)) }
            await mac.pass(2)
            // One that starts slowly is noticed soon.
            #expect(command.questions >= 5)
            for _ in 0..<35 {
                await mac.pass(10)
                _ = try await desk.rpc("heartbeat", on: run)
            }
            #expect(command.questions < (window ? 200 : 100))
            // Every 5 s at least, so one that answers after all is noticed.
            let before = command.questions
            command.mute = false
            await mac.pass(5.3)
            #expect(command.questions > before)
            mac.quit(command)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// An app does not hear that its window opened on the display of the task, so Offstage tells it.
    @Test func aWindowThatMovesForAWhileIsStillToldItsPlace() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true])
            let app = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(app.pid)])
            let area = try desk.area(run)
            let window = mac.open(app, CGRect(x: area.minX + 80, y: area.minY + 80, width: 640, height: 480))
            window.frame.origin = CGPoint(x: 80, y: 80)
            var going = true
            mac.every(0.1, while: { going }) { window.drawn.origin.x += 1 }
            await mac.pass(3)
            #expect(window.frame.origin == CGPoint(x: 80, y: 80))
            going = false
            await mac.pass(0.6)
            #expect(window.frame.origin == window.drawn.origin)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    /// The first question to an app that hangs takes 250 ms.
    @Test func anAppThatHangsDoesNotDelayTheProgramsOfOtherTasks() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            var runs: [(DesktopFields, FakeMac.App)] = []
            for name in ["a", "b", "c", "d"] {
                let run = try await desk.rpc("open", ["task": .string(name), "run": true]), command = mac.launch(tool)
                _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
                runs.append((run, command))
            }
            for step in 0..<12 {
                let busy = runs.map { mac.launch(tool, by: $0.1, registersAfter: 0.01) }
                for app in busy { app.mute = true }
                // At some of these moments they are due to be asked again.
                await mac.pass(1 + Double(step) * 0.03)
                for app in busy { (app.mute, app.hangs) = (false, true) }
                let new = mac.launch(tool, by: runs[step % runs.count].1)
                await mac.pass(0.5)
                #expect(mac.assigned[new.pid, default: 9] < 0.06)
                for app in busy { app.hangs = false }
                for app in busy + [new] { mac.quit(app) }
            }
            for (run, command) in runs {
                mac.quit(command)
                _ = try await desk.rpc("close", on: run)
            }
        }
    }

    /// The other tasks waited for it, and their windows stayed on the user's screen in the meantime (0.10.7).
    @Test func aProgramThatIsBusyWhileItStartsHoldsNobodyUp() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let run = try await desk.rpc("open", ["task": "tests", "run": true]), command = mac.launch(tool)
            _ = try await desk.rpc("attach", on: run, ["pid": .int(command.pid)])
            await mac.pass(1)
            let before = mac.stalled
            for _ in 0..<10 {
                let app = mac.launch(tool, by: command)
                app.hangs = true
                await mac.pass(0.8)
                app.hangs = false
                await mac.pass(0.2)
                mac.quit(app)
            }
            #expect(mac.stalled == before)
            mac.quit(command)
            #expect(try await desk.rpc("close", on: run)["closed"] == true)
        }
    }

    @Test func launchSaysWhichTaskItNeeds() async throws {
        try await FakeDesk.run { desk in
            let task = try await desk.rpc("open", ["task": "peer"].merging(area) { a, _ in a })
            try await desk.rpc("launch", on: task, fails: "NEEDS_APP")
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// The client learns the new generation only from a reply that succeeds.
    @Test func aTaskThatPausedByItselfCanBeClosedAtOnce() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "stopped"].merging(area) { a, _ in a })
            let app = mac.launch(tool)
            mac.activate(app)
            try await desk.rpc("attach", on: task, ["pid": .int(app.pid), "window": 1], fails: "ISOLATION_BREACH")
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    // MARK: Many displays

    /// With a display on HDMI ColorSync has more to do, but nothing piles up. In 0.10.0 this already looked like too many
    /// displays. Besides the warning, no display was kept for the next task, so more of them connected and disconnected.
    @Test func workForColorSyncIsNoReasonToWarn() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            (mac.colorShare, mac.threads) = (0.27, 35)
            for name in ["first", "second"] {
                let task = try await desk.rpc("open", ["task": .string(name)].merging(area) { a, _ in a })
                await mac.pass(60)
                #expect(!desk.recorder.strained)
                #expect(try await desk.rpc("close", on: task)["displayParked"] == true)
                await mac.pass(60)
            }
            #expect(mac.connections == 1)
            desk.recorder.spareLife = .zero
        }
    }

    /// Only a display that connects or disconnects adds requests. With three real displays, one on HDMI, they stay even
    /// after every virtual one is gone. 0.10.0 disconnected its displays then, and the next task connected one again.
    @Test func displaysStayConnectedWhileMacOSIsBehind() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let task = try await desk.rpc("open", ["task": "first", "ttl": 600].merging(area) { a, _ in a })
            (mac.colorShare, mac.threads) = (0.6, 40)
            await mac.pass(80)
            #expect(desk.recorder.strained)
            #expect(try await desk.rpc("close", on: task)["displayParked"] == true)
            await mac.pass(60)
            let next = try await desk.rpc("open", ["task": "second"].merging(area) { a, _ in a })
            #expect(mac.connections == 1)
            #expect(try await desk.rpc("close", on: next)["closed"] == true)
            (mac.colorShare, mac.threads) = (0, 32)
            desk.recorder.spareLife = .zero
        }
    }

    /// Slow answers alone do no harm. Together with what is waiting already, one more display would be too much.
    @Test func aDisplayThatWouldBeTooMuchIsNotConnected() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            // ColorSync has nothing to do yet.
            mac.colorTime = 0.17
            let task = try await desk.rpc("open", ["task": "first", "ttl": 600].merging(area) { a, _ in a })
            let small = try await desk.rpc("open", ["task": "second", "ttl": 600, "executable": .string(tool)])
            #expect(mac.connections == 2)
            let request = DesktopRequest("open", args: ["task": "third", "executable": .string(tool)])
            let reply = try await mac.finish { await desk.service.handle(request) }
            #expect(reply.code == "DISPLAY_OVERLOAD")
            #expect(reply.error?.contains(L("s1 任务在用、s2 任务在用", "s1 used by a task, s2 used by a task")) == true)
            #expect(mac.connections == 2)
            // The free display goes first. Another size does not fit on it.
            #expect(try await desk.rpc("close", on: small)["displayParked"] == true)
            let next = try await desk.rpc("open", ["task": "third", "executable": .string(tool), "width": 2560, "height": 1440])
            #expect(mac.connections == 3 && mac.screens.count == 3)
            for item in [task, next] { #expect(try await desk.rpc("close", on: item)["closed"] == true) }
            desk.recorder.spareLife = .zero
        }
    }

    /// Both see the free one. The second has to ask for room first.
    @Test func oneOfTwoGetsTheFreeDisplay() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let task = try await desk.rpc("open", ["task": "first"].merging(area) { a, _ in a })
            #expect(try await desk.rpc("close", on: task)["displayParked"] == true)
            mac.colorTime = 0.3
            let made = try await mac.finish {
                let all = (0..<2).map { _ in Task { try? await desk.recorder.createScreen(width: 1920, height: 1080).id } }
                var made: [String] = []
                for one in all { if let id = await one.value { made.append(id) } }
                return made
            }
            #expect(made.count == 1 && mac.connections == 1)
            for id in made { try await mac.finish { try await desk.recorder.removeScreen(id) } }
            desk.recorder.spareLife = .zero
        }
    }

    /// A task and a standing display want the free one at the same moment.
    @Test func aTaskWhoseFreeDisplayIsTakenGetsAnother() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            desk.recorder.spareLife = .seconds(600)
            let first = try await desk.rpc("open", ["task": "first"].merging(area) { a, _ in a })
            #expect(try await desk.rpc("close", on: first)["displayParked"] == true)
            async let opened = desk.rpc("open", ["task": "second"].merging(area) { a, _ in a })
            let made = Task { try await desk.recorder.createScreen(width: 1920, height: 1080).id }
            let task = try await opened, screen = try await mac.finish { try await made.value }
            #expect(mac.connections == 2 && task["screen"] != .string(screen))
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            try await mac.finish { try await desk.recorder.removeScreen(screen) }
            desk.recorder.spareLife = .zero
        }
    }

    /// Each counts those before it. Asked for together, all of them would see an empty Mac.
    @Test func displaysAskedForTogetherConnectOneByOne() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            mac.colorTime = 0.17
            let made = try await mac.finish {
                let all = (0..<4).map { _ in Task { try? await desk.recorder.createScreen(width: 1920, height: 1080).id } }
                var made: [String] = []
                for one in all { if let id = await one.value { made.append(id) } }
                return made
            }
            #expect(made.count == 2 && mac.connections == 2)
            for id in made { try await mac.finish { try await desk.recorder.removeScreen(id) } }
        }
    }

    @Test(arguments: [true, false]) func oldDisplaysAreClearedWithPermissionOnly(allowed: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            (mac.colorTime, mac.old, mac.mayClear) = (0.012, 90, allowed)
            let task = try await desk.rpc("open", ["task": "first"].merging(area) { a, _ in a })
            #expect(mac.old == (allowed ? 0 : 90))
            if allowed {
                let next = try await desk.rpc("open", ["task": "second", "executable": .string(tool)])
                #expect(try await desk.rpc("close", on: next)["closed"] == true)
            } else { try await desk.rpc("open", ["task": "second", "executable": .string(tool)], fails: "DISPLAY_OVERLOAD") }
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    @Test func displaysStopBeforeMacOSFallsBehind() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "first", "ttl": 600].merging(area) { a, _ in a })
            for (share, threads) in [(0.6, 40), (0.1, 85)] {
                (mac.colorShare, mac.threads) = (share, threads)
                await mac.pass(80)
                #expect(desk.recorder.strained)
                try await desk.rpc("open", ["task": "second"].merging(area) { a, _ in a }, fails: "DISPLAY_OVERLOAD")
                (mac.colorShare, mac.threads) = (0, 32)
                await mac.pass(60)
                #expect(!desk.recorder.strained)
            }
            #expect(mac.connections == 1)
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

    /// Every question to it waited for its timeout, on the thread that serves all tasks.
    @Test func aHangingAppDoesNotHoldUpTheOthers() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, other = "/bin/ls"
            let stuck = try await desk.rpc("open", ["task": "stuck", "executable": .string(tool)])
            let task = try await desk.rpc("open", ["task": "fine", "executable": .string(other)])
            let (app, window) = try desk.peer(stuck, tool), (peer, second) = try desk.peer(task, other)
            let target = try await desk.attach(stuck, app, window)
            try await desk.attach(task, peer, second)
            for _ in 0..<2 {
                let before = mac.stalled
                app.hangs = true
                try await desk.rpc("click", on: stuck, ["target": target, "x": 5, "y": 5], fails: "APP_BUSY")
                await mac.pass(10)
                try await desk.rpc("heartbeat", on: task)
                #expect(mac.stalled - before == 0.25)
                app.hangs = false
                await mac.pass(1)
                // It answers again, so it is asked again.
                #expect(try await desk.rpc("windows", on: stuck)["windows"]?.items?.first?.fields?["target"] == target)
                // For a moment only, as after a display change. The command waits for it.
                app.hangs = true
                mac.after(1) { app.hangs = false }
                try await desk.rpc("click", on: stuck, ["target": target, "x": 5, "y": 5], fails: "OUTSIDE_WINDOW")
            }
            for (session, app) in [(stuck, app), (task, peer)] {
                mac.quit(app)
                #expect(try await desk.rpc("close", on: session)["closed"] == true)
            }
        }
    }

    enum Asker: CaseIterable { case task, agent, user }
    /// It looks like any other window to Accessibility, so a task without `--follow` never saw it.
    /// In an app of the user it is the user's, unless the agent just did something there.
    @Test(arguments: Asker.allCases) func aFilePanelThatLeavesTheAppUsableIsADialog(asker: Asker) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let app: FakeMac.App, window: FakeMac.Window, task: DesktopFields, borrowed = asker != .task
            if borrowed {
                app = mac.launch(tool)
                window = mac.open(app, CGRect(x: 120, y: 90, width: 600, height: 400))
                task = try await desk.rpc("open", ["task": "loan", "window": .int(window.number)])
                _ = try await desk.rpc("bind", on: task)
            } else {
                task = try await desk.rpc("open", ["task": "peer", "executable": .string(tool)].merging(area) { a, _ in a })
                (app, window) = try desk.peer(task, tool)
                try await desk.attach(task, app, window)
            }
            await mac.pass(5)
            if asker == .agent { try #require(desk.service.sessions.values.first { $0.endedAt == nil }).lastInput = mac.uptime }
            let panel = mac.open(app, window.frame.insetBy(dx: 60, dy: 60))
            panel.identifier = "open-panel"
            await mac.pass(3)
            let reply = try await desk.rpc("windows", on: task)
            #expect(Set(desk.windows(reply)) == (asker == .user ? [window.number] : [window.number, panel.number]))
            #expect(reply["windows"]?.items?.filter { $0.fields?["dialog"] == true }.count == (asker == .user ? 0 : 1))
            mac.close(panel)
            await mac.pass(3)
            #expect(desk.windows(try await desk.rpc("windows", on: task)) == [window.number])
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            if !borrowed { mac.quit(app) }
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            if borrowed { mac.quit(app) }
        }
    }

    /// It answers the first questions about its windows and not the rest. None of them has closed.
    @Test func anAppThatHangsHalfwayKeepsItsWindows() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "halfway", "executable": .string(tool), "follow": true])
            let (app, first) = try desk.peer(task, tool)
            mac.open(app, first.frame.offsetBy(dx: 40, dy: 40))
            mac.open(app, CGRect(x: first.frame.minX + 90, y: first.frame.minY + 90, width: 300, height: 180)).dialog = true
            try await desk.attach(task, app, first)
            await mac.pass(1)
            let targets = desk.targets(try await desk.rpc("windows", on: task))
            #expect(targets.count == 3)
            for answers in 0..<40 {
                app.patience = answers
                await mac.pass(2)
                (app.hangs, app.patience) = (false, nil)
                await mac.pass(1)
                #expect(desk.targets(try await desk.rpc("windows", on: task)) == targets, "\(answers)")
            }
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// Until 0.10.3 the task paused, even when a screenshot tool covered the display for a moment.
    @Test func aCoveredClickIsRefusedAndTheTaskGoesOn() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac, app = mac.launch(tool)
            let window = mac.open(app, CGRect(x: 100, y: 80, width: 640, height: 480))
            let task = try await desk.rpc("open", ["task": "covered", "window": .int(window.number)]), area = try desk.area(task)
            let bound = try await desk.rpc("bind", on: task), target = try #require(desk.targets(bound).first)
            await mac.pass(5)
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil }), before = session.lastInput
            let cover = mac.open(mac.launch("/bin/ls"), area, layer: 25)
            let place = CGPoint(x: window.drawn.midX - area.minX, y: window.drawn.midY - area.minY), start = mac.uptime
            try await desk.rpc("click", on: task, ["target": target, "x": .number(place.x), "y": .number(place.y)], fails: "OCCLUDED")
            #expect((3...4).contains(mac.uptime - start))
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            // What the app opens now is not the agent's doing.
            #expect(session.lastInput == before)
            // The user closed the menu that the agent wanted to click in. The click must not reach what is under it.
            let menu = mac.open(app, CGRect(x: window.drawn.midX - 50, y: window.drawn.midY - 50, width: 100, height: 100), layer: 101)
            mac.close(cover)
            mac.open(cover.app, area, layer: 25)
            mac.after(1) { mac.close(menu) }
            let again = mac.uptime
            try await desk.rpc("click", on: task, ["target": target, "x": .number(place.x), "y": .number(place.y)], fails: "OCCLUDED")
            #expect((1...1.5).contains(mac.uptime - again))
            mac.quit(cover.app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// A click of the user closes every open menu, also on other displays. The agent saw it a moment ago and clicks in it.
    @Test func aClickInAMenuThatHasClosedIsRefused() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "menu"].merging(area) { a, _ in a }), origin = try desk.area(task).origin
            let (app, window) = try desk.peer(task, tool)
            let target = try await desk.attach(task, app, window)
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil })
            let frame = CGRect(x: window.frame.midX, y: window.frame.midY, width: 120, height: 90)
            @MainActor func click(_ x: CGFloat) async throws -> String? {
                try await desk.send("click", on: task, ["target": target, "x": .number(x - origin.x), "y": .number(frame.midY - origin.y)]).code
            }
            @MainActor func open() async throws -> FakeMac.Window {
                let menu = mac.open(app, frame, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)))
                try await desk.rpc("controls", on: task, ["target": target])
                #expect(session.menus.contains(frame))
                return menu
            }
            var menu = try await open()
            #expect(try await click(frame.midX) == nil)
            mac.close(menu)
            // The click can have closed it, so the agent may click there again without a look.
            #expect(try await click(frame.midX) == nil)
            menu = try await open()
            mac.close(menu)
            #expect(try await click(frame.midX) == "MENU_CLOSED")
            #expect(try await desk.rpc("status", on: task)["state"] == "running")
            // It was told. If it clicks there again, it means what is there now.
            #expect(try await click(frame.midX) == nil)
            menu = try await open()
            mac.close(menu)
            #expect(try await click(frame.minX - 50) == nil)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    @Test(arguments: [true, false]) func anAppLearnsWhereItsWindowIs(attached: Bool) async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "position", "executable": .string(tool)])
            let area = try desk.area(task), place = CGPoint(x: area.minX + 313, y: area.minY + 336)
            let (app, first) = try desk.peer(task, tool)
            if attached { try await desk.attach(task, app, first) }
            let window = mac.open(app, CGRect(x: 200, y: 200, width: 400, height: 300), shownAt: place)
            await mac.pass(1)
            #expect(window.frame.origin == place && window.drawn == window.frame)
            // The app may still move the window itself.
            mac.place(window, window.frame.offsetBy(dx: 40, dy: 0))
            await mac.pass(1)
            #expect(window.frame.origin.x == place.x + 40)
            #expect(try await desk.rpc("status", on: task)["interruptions"] == 0)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    /// The app says so before the next look at the windows.
    @Test func aWindowThatMovesAwayComesBackAtOnce() async throws {
        try await FakeDesk.run { desk in
            let mac = desk.mac
            let task = try await desk.rpc("open", ["task": "mover", "executable": .string(tool)]), area = try desk.area(task)
            let (app, window) = try desk.peer(task, tool), away = CGRect(x: 80, y: 120, width: 640, height: 480)
            try await desk.attach(task, app, window)
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil })
            @MainActor func moves() {
                mac.place(window, away)
                session.receive(.moved(window.element))
            }
            moves()
            #expect(area.contains(window.frame))
            // An app that insists gets it once a second, and the looks count how often.
            moves()
            #expect(window.frame == away)
            await mac.pass(1)
            #expect(area.contains(window.drawn))
            // A window that moves on its display is left alone.
            mac.place(window, window.frame.offsetBy(dx: 30, dy: 0))
            let place = window.frame
            session.receive(.moved(window.element))
            #expect(window.frame == place)
            mac.quit(app)
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
        }
    }

    // MARK: Files

    /// The user pressed Record in the window of the task.
    @Test(arguments: [true, false]) func aRecordingOfTheUserStays(user: Bool) async throws {
        try await FakeDesk.run { desk in
            let task = try await desk.rpc("open", ["task": "movie"].merging(area) { a, _ in a })
            let session = try #require(desk.service.sessions.values.first { $0.endedAt == nil }), store = desk.service.store.folder
            let folder = store.appendingPathComponent(session.id.uuidString), movie = folder.appendingPathComponent(UUID().uuidString + ".mp4")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data([1]).write(to: movie)
            (session.movieFile, session.keepsMovie, session.finishingFeed) = (movie, user, Task { true })
            #expect(try await desk.mac.finish { try? await desk.service.finishFeed(session) }?["expiresInDays"] == (user ? nil : 30))
            #expect(try await desk.rpc("close", on: task)["closed"] == true)
            SavedFiles.clear(store, except: [], now: Date().addingTimeInterval(400 * 86_400))
            #expect(FileManager.default.fileExists(atPath: movie.path) == user)
        }
    }

    @Test func aRecordingIsKeptByItsPath() async throws {
        try await FakeDesk.run { desk in
            let task = desk.service.store.folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: task, withIntermediateDirectories: true)
            let movie = task.appendingPathComponent(UUID().uuidString + ".mp4"), capture = task.appendingPathComponent(UUID().uuidString + ".png")
            for file in [movie, capture] { try Data([1]).write(to: file) }
            #expect(try await desk.rpc("keep", ["movie": .string(movie.path)])["kept"] == true)
            try await desk.rpc("keep", ["movie": .string(capture.path)], fails: "NO_RECORDING")
            try await desk.rpc("keep", ["movie": .string(task.appendingPathComponent("b.mp4").path)], fails: "NO_RECORDING")
            try await desk.rpc("keep", ["movie": "/usr/share/none.mp4"], fails: "NO_RECORDING")
            SavedFiles.clear(desk.service.store.folder, except: [], now: Date().addingTimeInterval(400 * 86_400))
            #expect(FileManager.default.fileExists(atPath: movie.path) && !FileManager.default.fileExists(atPath: capture.path))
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
    let mac = FakeMac(), folder: URL
    private(set) var recorder: Recorder, service: DesktopService
    private var grants: [String: (credential: String?, generation: Int?)] = [:]

    private init(_ folder: URL) {
        self.folder = folder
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

    func state(_ names: [String: String] = [:]) -> Handover.State { Handover(recorder: recorder, service: service) { names }.state }

    /// Offstage ends without a word, and opens again. Its displays stay connected.
    func restart(names: [String: String] = [:], from state: Handover.State? = nil) async throws {
        let note = try JSONEncoder().encode(state ?? self.state(names))
        service.sessions = [:]
        await mac.pass(1)
        recorder = Recorder()
        recorder.spareLife = .zero
        service = DesktopService(recorder: recorder, folder: folder)
        let next = Handover(recorder: recorder, service: service)
        let state = try JSONDecoder().decode(Handover.State.self, from: note)
        #expect(state.names == names)
        try await mac.finish { await next.restore(state) }
    }

    @discardableResult
    func rpc(_ op: String, on task: DesktopFields? = nil, _ args: DesktopFields = [:], fails code: String? = nil,
             at place: SourceLocation = #_sourceLocation) async throws -> DesktopFields {
        let reply = try await send(op, on: task, args), data = reply.desktop ?? [:]
        #expect(reply.code == code, "\(op): \(reply.code ?? "ok") \(data["reason"]?.text ?? "") \(data["incident"].map { "\($0)" } ?? "")", sourceLocation: place)
        return data
    }

    func send(_ op: String, on task: DesktopFields? = nil, _ args: DesktopFields = [:]) async throws -> ControlResponse {
        let id = task?["session"]?.text, grant = id.flatMap { grants[$0] }
        let request = DesktopRequest(op, session: id, credential: grant?.credential, generation: grant?.generation, args: args)
        let reply = try await mac.finish { await self.service.handle(request) }
        if reply.ok, let data = reply.desktop, let id = data["session"]?.text {
            grants[id] = (reply.credential ?? grants[id]?.credential, data["generation"]?.integer ?? grants[id]?.generation)
        }
        return reply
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

    func windows(_ reply: DesktopFields) -> [Int] { reply["windows"]?.items?.compactMap { $0.fields?["window"]?.integer } ?? [] }
    func targets(_ reply: DesktopFields) -> [DesktopValue] { reply["windows"]?.items?.compactMap { $0.fields?["target"] } ?? [] }
    func waiting(_ reply: DesktopFields) -> [DesktopFields] { reply["waitingWindows"]?.items?.compactMap(\.fields) ?? [] }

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
