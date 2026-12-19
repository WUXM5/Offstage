import Foundation
import Testing
@testable import OffstageKit

@MainActor
struct DesktopReservationTests {
    private func makeReservation() throws -> DesktopReservation {
        let peer = try DesktopPeerIdentity(URL(fileURLWithPath: "/usr/bin/true"))
        let base = DesktopSession(id: UUID(), name: "batch", screen: "s1", display: 17,
            area: CGRect(x: 10, y: 60, width: 1920, height: 1080), borrowed: false, scope: .peer(peer.url),
            follow: false, title: nil, existing: [], ttl: 120, opened: Date(), now: 10)
        return DesktopReservation(base: base, targets: [ReservedTarget(peer: peer)])
    }

    @Test func reservationRequiresADedicatedPeerAndCannotOverrideScope() throws {
        for bad in ["window", "screen", "adapter", "follow", "title"] {
            #expect(throws: DesktopError("INVALID_ARGUMENT")) {
                try DesktopRequest("reserve", deadline: 110, args: [bad: true]).validate(now: 100)
            }
        }
        for bad in ["width", "height", "ttl", "screen", "window", "strict"] {
            #expect(throws: DesktopError("INVALID_ARGUMENT")) {
                try DesktopRequest("acquire", deadline: 110, args: [bad: 1]).validate(now: 100)
            }
        }
        #expect(throws: DesktopError("INVALID_SCOPE")) {
            try DesktopRequest("acquire", args: ["task": "bad\nname"]).taskName()
        }
        let item = try makeReservation()
        _ = try item.select(["executable": "/usr/bin/true"])
        #expect(throws: DesktopError("INSTANCE_MISMATCH")) { try item.select(["executable": "/usr/bin/false"]) }
        #expect(throws: DesktopError("INSTANCE_MISMATCH")) { try item.select(["executable": "true"]) }
    }

    @Test func reservationFreezesAllTargetsAndChildrenSelectExactlyOne() throws {
        let targets = try ReservedTarget.resolve(["executable": .array(["/usr/bin/true", "/usr/bin/false"])])
        let item = try DesktopReservation(base: makeReservation().base, targets: targets)
        #expect(item.summary(now: 11, privateDetails: true)["targetCount"] == 2)
        #expect(item.summary(now: 11, privateDetails: false)["targetCount"] == nil)
        #expect(try item.select(["executable": "/usr/bin/false"]).peer == targets[1].peer)
        #expect(throws: DesktopError("INSTANCE_MISMATCH")) { try item.select(["executable": "/bin/ls"]) }
        #expect(throws: DesktopError("INVALID_SCOPE")) { try item.select(["executable": "/usr/bin/true", "app": "/tmp/no.app"]) }
        for op in ["open", "acquire"] {
            #expect(throws: DesktopError("INVALID_SCOPE")) {
                try DesktopRequest(op, args: ["app": .array(["/tmp/no.app"])]).validate(now: Date().timeIntervalSince1970)
            }
        }
        for invalid: DesktopValue in [.array([]), .array(["/usr/bin/true", "/usr/bin/true"]),
                                      .array(Array(repeating: "/usr/bin/true", count: 17))] {
            #expect(throws: DesktopError("INVALID_SCOPE")) { try ReservedTarget.resolve(["executable": invalid]) }
        }
    }

    @Test func conditionalDisplayChangesCannotAlterAnActiveChild() async throws {
        for op in ["acquire", "open", "keep-alive"] {
            #expect(throws: DesktopError("INVALID_ARGUMENT")) {
                try DesktopRequest(op, args: ["ifIdle": true]).validate(now: Date().timeIntervalSince1970)
            }
        }
        let item = try makeReservation()
        let service = DesktopService(recorder: Recorder())
        let s = item.base
        service.sessions[s.id] = s
        let request = DesktopRequest("close", session: s.id.uuidString, credential: s.owner,
                                     generation: s.gate.generation, args: ["ifIdle": true])
        let response = await service.handle(request)
        #expect(response.code == "INVALID_SCOPE" && s.gate.phase == .running)
    }

    @Test func rechecksExecutableAfterARebuild() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: tmp.path)
        let earlier = try DesktopPeerIdentity(tmp)
        let targets = try ReservedTarget.resolve(["executable": .array(["/usr/bin/true", .string(tmp.path)])])
        let item = try DesktopReservation(base: makeReservation().base, targets: targets)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123)], ofItemAtPath: tmp.path)
        #expect(try DesktopPeerIdentity(tmp) != earlier)
        #expect(throws: DesktopError("INSTANCE_MISMATCH")) { try item.select(["executable": .string(tmp.path)]) }
    }

    @Test func singleOccupantAndIdleTimeout() throws {
        let item = try makeReservation()
        let one = UUID(), two = UUID()
        try item.claim(one, now: 129)
        #expect(!item.expired(999))
        #expect(throws: DesktopError("OCCUPIED")) { try item.claim(two, now: 200) }
        #expect(throws: DesktopError("OCCUPIED")) { try item.startClosing() }
        #expect(throws: DesktopError("STALE_TARGET")) { try item.finish(two, clean: true, now: 300) }
        try item.finish(one, clean: true, now: 1000)
        #expect(!item.expired(1119))
        try item.claim(two, now: 1119)
        try item.finish(two, clean: true, now: 1200)
        #expect(item.expired(1320))
        #expect(throws: DesktopError("RESERVATION_REVOKED")) { try item.claim(UUID(), now: 1320) }
        try item.startClosing()
        #expect(throws: DesktopError("OCCUPIED")) { try item.startClosing() }
    }

    @Test func interruptedChildRevokesReuseButPermitsCleanup() throws {
        let item = try makeReservation()
        let id = UUID()
        try item.claim(id, now: 12)
        try item.finish(id, clean: false, now: 13)
        #expect(item.summary(now: 14, privateDetails: false)["state"] == "revoked")
        #expect(throws: DesktopError("RESERVATION_REVOKED")) { try item.claim(UUID(), now: 14) }
        try item.startClosing()
    }

    @Test func controllerCannotOverrideLocalPauseOrEscape() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = DesktopService(recorder: Recorder(), folder: folder)
        let session = try makeReservation().base
        service.sessions[session.id] = session
        let id = session.id.uuidString
        let denied = await service.handle(DesktopRequest("take-over", session: id, credential: "wrong", generation: 1))
        #expect(denied.code == "NOT_AUTHORIZED")
        let handoff = await service.handle(DesktopRequest("take-over", session: id, credential: session.owner, generation: 1))
        #expect(handoff.ok && session.gate.phase == .manual)
        let manual = try #require(service.overview.first)
        service.leave(manual)
        let epoch = session.gate.generation
        for op in ["resume", "give-back", "take-over", "click"] {
            let response = await service.handle(DesktopRequest(op, session: id, credential: session.owner, generation: epoch))
            #expect(response.code == "CONTROL_REVOKED")
        }
        #expect(session.gate.phase == .paused && session.gate.generation == epoch)
    }

    @Test func idleReservationHasNoInputPathAndLeaksNoCredential() async throws {
        let item = try makeReservation()
        let service = DesktopService(recorder: Recorder())
        service.reservations[item.base.id] = item
        let id = item.base.id.uuidString
        let status = await service.handle(DesktopRequest("status", session: id, credential: "wrong", generation: 1))
        #expect(status.code == "NOT_AUTHORIZED")
        let stale = await service.handle(DesktopRequest("acquire", session: id, credential: item.base.owner, generation: 0))
        #expect(stale.code == "CONTROL_REVOKED")
        for op in ["attach", "click", "text", "begin-action", "take-over", "resume", "capture"] {
            let result = await service.handle(DesktopRequest(op, session: id, credential: item.base.owner, generation: 1))
            #expect(result.code == "INVALID_SCOPE")
        }
        let list = await service.handle(DesktopRequest("list"))
        #expect(list.desktop?["sessions"]?.items?.count == 0)
        #expect(list.desktop?["reservations"]?.items?.count == 1)
        #expect(list.credential == nil)
        let data = try JSONEncoder().encode(list.desktop)
        #expect(!String(decoding: data, as: UTF8.self).contains(item.base.owner))
    }
}
