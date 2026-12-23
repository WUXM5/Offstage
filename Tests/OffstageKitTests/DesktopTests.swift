import Foundation
import Testing
@testable import OffstageKit

struct DesktopTests {
    @Test func sharingIndicatorNeedsAnUnambiguousButtonAndBoundWindow() {
        let target = CGRect(x: 400, y: 200, width: 1440, height: 940)
        let badge = CGRect(x: 412, y: 213, width: 66, height: 20)
        func match(_ frame: CGRect, modal: Bool? = false, main: Bool? = false,
                   focused: Bool? = false, children: Int = 1, button: Bool = true) -> SharingIndicator {
            SharingIndicator.identify(frame: frame, targets: [target], modal: modal, main: main,
                                      focused: focused, children: children, sharingButton: button)
        }
        #expect(match(badge, children: 0, button: false) == .pending)
        #expect(match(badge) == .confirmed)
        #expect(match(badge, button: false) == .unrelated)
        #expect(match(badge, children: 2) == .unrelated)
        #expect(match(badge, modal: true) == .unrelated)
        #expect(match(badge, modal: nil) == .unrelated)
        #expect(match(badge, main: true) == .unrelated)
        #expect(match(badge, focused: true) == .unrelated)
        #expect(match(badge, focused: nil) == .unrelated)
        #expect(match(badge.offsetBy(dx: 0, dy: 100)) == .unrelated)
        #expect(match(badge.offsetBy(dx: -20, dy: 0)) == .unrelated)
        #expect(SharingIndicator.identify(frame: badge, targets: [], modal: false, main: false,
                                          focused: false, children: 1, sharingButton: true) == .unrelated)
    }

    @Test func slowCensusDoesNotConsumeSharingButtonReadinessTime() {
        let target = CGRect(x: 4145, y: 2317, width: 1110, height: 905)
        let badge = CGRect(x: 4151, y: 2323, width: 66, height: 20)
        func read(_ count: Int, _ button: Bool) -> SharingIndicator {
            SharingIndicator.identify(frame: badge, targets: [target], modal: false, main: false, focused: false,
                                      children: count, sharingButton: button)
        }
        var probe = SharingIndicator.Verification(scanStart: 100)
        // A slow first AX census, then the 214 ms delay seen in a real preview.
        let first = probe.shouldRetry(read(0, false), at: 100.6)
        let second = probe.shouldRetry(read(0, false), at: 100.8)
        #expect(first && second)
        let complete = read(1, true)
        #expect(complete == .confirmed)
        let decisions = [
            probe.shouldRetry(complete, at: 100.814),
            probe.shouldRetry(read(1, false), at: 100.82),
            probe.shouldRetry(read(2, true), at: 100.83),
            probe.shouldRetry(read(0, false), at: 101.06),
        ]
        #expect(decisions.allSatisfy { !$0 })
        #expect(probe.waitingSince == 100.6)
    }

    @MainActor @Test func recoveryKeepsUnconfirmedWorkUntilAcknowledged() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = DesktopService(recorder: Recorder(), folder: folder)
        var entry = DesktopJournal(session: UUID())
        entry.pendingRelease = true
        try service.store.save(entry)
        let id = entry.session.uuidString
        let first = await service.handle(DesktopRequest("recover", session: id))
        #expect(first.ok && first.desktop?["pending"] == true)
        #expect(first.desktop?["unconfirmedRelease"] == true)
        let acknowledged = await service.handle(DesktopRequest("recover", session: id, args: ["acknowledge": true]))
        #expect(acknowledged.ok && acknowledged.desktop?["pending"] == false)
        let again = await service.handle(DesktopRequest("recover", session: id))
        #expect(again.code == "NO_RECOVERY")
    }

    @Test @MainActor func minutesLeftRoundUpAndStopAtZero() {
        #expect(Recorder.minutes(.seconds(540)) == 9)
        #expect(Recorder.minutes(.seconds(541)) == 10)
        #expect(Recorder.minutes(.seconds(1)) == 1)
        #expect(Recorder.minutes(.zero) == 0)
        #expect(Recorder.minutes(.seconds(-20)) == 0)
    }

    @Test func budgetReservesBeforeAllocating() throws {
        let ids = (0..<17).map { _ in UUID() }
        var b = DesktopBudget()
        for id in ids.prefix(16) { try b.reserve(id, width: 1920, height: 1080) }
        #expect(throws: DesktopError("DISPLAY_BUDGET")) { try b.reserve(ids[16], width: 640, height: 480) }
        #expect(throws: DesktopError("DISPLAY_BUDGET")) { try b.reserve(ids[16], width:640,height:480,replacing:ids[0]) }
        #expect(b.reservations[ids[0]] != nil && b.reservations[ids[16]] == nil)
        let replacement = UUID()
        try b.reserve(replacement,width:1920,height:1080,replacing:ids[0])
        #expect(b.reservations.count == 16 && b.reservations[ids[0]] == nil)
        b.release(replacement)
        #expect(throws: DesktopError("DISPLAY_BUDGET")) { try b.reserve(ids[16], width: 1920, height: 1440) }
        #expect(throws: DesktopError("INVALID_SIZE")) { try b.reserve(ids[16], width: Int.max, height: 1440) }
        try b.reserve(ids[16], width: 800, height: 600)
        #expect(b.reservations.count == 16)
    }

    @Test func retryNeverDispatchesTwice() throws {
        let cmd = DesktopRequest("click", generation:1, request:"a-1", args:["x":1,"y":2])
        var gate = DesktopGate()
        #expect(try gate.begin(cmd) == nil)
        #expect(try gate.begin(cmd)?["delivery"] == "unknown")
        var other = cmd
        other.request = "b"
        #expect(throws: DesktopError("OCCUPIED")) { try gate.begin(other) }
        other.request = cmd.request
        other.args["x"] = 5
        #expect(throws: DesktopError("REQUEST_CONFLICT")) { try gate.begin(other) }
        gate.finish(cmd.request, result:["delivery":"posted","effect":"unknown"])
        try gate.verify(cmd.request, effect:"mismatch")
        #expect(try gate.begin(cmd)?["effect"] == "mismatch")
        #expect(gate.pending == nil && gate.count == 1)
    }

    @Test func manualControlNeedsExplicitHandoffAndQuiescence() throws {
        var gate = DesktopGate()
        let cmd = DesktopRequest("begin-action", generation:1)
        _ = try gate.begin(cmd)
        gate.external = cmd.request
        gate.finish(cmd.request, result:["delivery":"pending"])
        gate.interrupt(.paused, reason:"STOP", byHuman:true)
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.resume(generation:2, byHuman:true) }
        gate.endExternal("wrong", failed:false)
        #expect(gate.external != nil)
        gate.endExternal(cmd.request, failed:true)
        #expect(gate.receipt(cmd.request)?["delivery"] == "unknown")
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.resume(generation:2, byHuman:false) }
        try gate.resume(generation:2, byHuman:true)
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.begin(cmd) }
        #expect(gate.phase == .running && gate.generation == 3)
    }

    @Test func retiringPeerCannotResumeOrPostAfterStartingExit() throws {
        var gate = DesktopGate()
        let exit = DesktopRequest("prepare-exit",generation:1)
        #expect(try gate.begin(exit) == nil)
        gate.interrupt(.retiring,reason:"PEER_EXIT")
        gate.finish(exit.request,result:["delivery":"completed"])
        #expect(gate.phase == .retiring && gate.pending == nil)
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.check(2) }
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.resume(generation:2,byHuman:true) }
        #expect(throws: DesktopError("CONTROL_REVOKED")) { try gate.begin(DesktopRequest("click",generation:2)) }
    }

    @Test func projectionsAreBoundToAnImageWindowAndEpoch() throws {
        let ticket = ImageTicket(target:"W",layout:3,generation:4,rect:CGRect(x:30,y:45,width:600,height:400),
                                 size:CGSize(width:900,height:800),expires:12)
        let point = try ticket.project(CGPoint(x:300,y:100),target:"W",layout:3,generation:4,now:11)
        #expect(point == CGPoint(x:230,y:95))
        for (ref,layout,epoch,now,x) in [("Z",3,4,12,0),("W",4,4,12,0),("W",3,5,12,0),("W",3,4,13,0),("W",3,4,10,-1),("W",3,4,10,900)] {
            #expect(throws: DesktopError("STALE_CAPTURE")) {
                try ticket.project(CGPoint(x:x,y:0),target:ref,layout:layout,generation:epoch,now:Double(now))
            }
        }
    }

    @Test func localProtocolValidatesVersionDeadlineAndExactTypes() throws {
        var request = DesktopRequest("open",deadline:101,args:["follow":true,"width":0,"height":.number(0.25)])
        try request.validate(now:100)
        let copy = try JSONDecoder().decode(DesktopRequest.self, from:JSONEncoder().encode(request))
        #expect(request.args == copy.args)
        #expect(throws: DesktopError("INVALID_ARGUMENT")) { try copy.args.int("height",0...1) }
        #expect(throws: DesktopError("INVALID_ARGUMENT")) { try copy.args.flag("width") }
        #expect(throws: DesktopError("DEADLINE")) { try copy.validate(now:101) }
        #expect(throws: DesktopError("INVALID_ARGUMENT")) {
            try DesktopRequest("click", deadline:101, args:["xx":10,"yy":120]).validate(now:100)
        }
        #expect(throws: DesktopError("INVALID_POINT")) {
            try DesktopRequest("click", deadline:101, args:["x":10]).validate(now:100)
        }
        request.version = 99
        #expect(throws: DesktopError("INVALID_REQUEST")) { try request.validate(now:100) }
    }

    @Test func recoveryPersistsOnlyUnfinishedWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = DesktopStore(folder:dir)
        var entry = DesktopJournal(session:UUID())
        entry.pendingRelease = true
        try store.save(entry)
        let data = try String(contentsOf:store.journal(entry.session),encoding:.utf8)
        #expect(!data.contains("credential") && !data.contains("text"))
        #expect(try store.load().first?.pendingRelease == true)
        entry.pendingRelease = false
        try store.save(entry)
        #expect(try store.load().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:dir.path)
        #expect(throws: DesktopError("PRIVATE_DIRECTORY_REQUIRED")) { try store.load() }
    }
}

extension DesktopTests {
    @Test func localSocketSupportsOldStatusLargeRepliesAndScopedRefusals() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vd" + UUID().uuidString.prefix(8))
        try DesktopStore.prepare(folder)
        defer { try? FileManager.default.removeItem(at:folder) }
        let file = folder.appendingPathComponent("test.sock").path
        let service = await DesktopService(recorder:Recorder(),folder:folder)
        let server = ControlServer { req in
            var reply = ControlResponse(ok:true)
            if let cmd = req.desktop {
                if cmd.op == "frame" { reply.desktop = ["image":.string(String(repeating:"A",count:3_000_000))] }
                else { return await service.handle(cmd) }
            } else { reply.recording = false }
            return reply
        }
        try server.start(at:file)
        defer { withExtendedLifetime(server) {} }
        let attrs = try FileManager.default.attributesOfItem(atPath:file)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let old = try ControlClient.send(ControlRequest(cmd:"status"),to:file,timeout:4)
        #expect(old.ok && old.recording == false && old.desktop == nil)
        var req = ControlRequest(cmd:"desktop")
        req.desktop = DesktopRequest("click",session:UUID().uuidString,credential:"wrong",generation:1)
        let failure = try ControlClient.send(req,to:file,timeout:4)
        #expect(!failure.ok && failure.code == "NOT_AUTHORIZED" && failure.credential == nil)
        req.desktop = DesktopRequest("frame")
        let result = try ControlClient.send(req,to:file,timeout:4)
        #expect(result.desktop?["image"]?.text?.count == 3_000_000)
    }
}

extension DesktopTests {
    @Test func sessionScreensCanTouchCornersOnly() {
        let a = CGRect(x:-1024,y:-848,width:1024,height:848)
        let b = CGRect(x:0,y:0,width:1024,height:848)
        #expect(!VirtualScreen.adjoins(a,b))
        #expect(VirtualScreen.adjoins(a,b.offsetBy(dx:-1,dy:0)))
        #expect(VirtualScreen.adjoins(a,b.offsetBy(dx:0,dy:-1)))
    }
}
