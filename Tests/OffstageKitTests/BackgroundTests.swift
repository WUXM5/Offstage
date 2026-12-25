import AppKit
import Testing
import OffstagePlacement
@testable import OffstageKit

@MainActor
struct BackgroundTests {
    @Test func releaseOnlyRetiresTheMatchingLocalGrant() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try DesktopStore.prepare(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), other = UUID()
        let first = root.appendingPathComponent(id.uuidString + ".json")
        let second = root.appendingPathComponent(other.uuidString + ".json")
        let data = try JSONEncoder().encode(DesktopGrant(secret: "owner", generation: 3))
        try data.write(to: first)
        try data.write(to: second)
        try DesktopGrant.retire(id: id, owner: "different", in: root)
        #expect(try Data(contentsOf: first) == data)
        try DesktopGrant.retire(id: id, owner: "owner", in: root)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(try Data(contentsOf: second) == data)
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
        try DesktopGrant.retire(id: id, owner: "owner", in: root)
        #expect(try Data(contentsOf: first) == data)
    }

    @Test func shutdownDoesNotRemoveAReplacedSocket() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("os" + UUID().uuidString.prefix(8))
        try DesktopStore.prepare(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("app.sock").path
        let first = ControlServer { _ in ControlResponse(ok: true) }
        let second = ControlServer { _ in ControlResponse(ok: true) }
        try first.start(at: path)
        try second.start(at: path)
        first.stop()
        #expect(try ControlClient.send(ControlRequest(cmd: "status"), to: path, timeout: 2).ok)
        second.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func distinctDisplayWorkAndInputRectangles() throws {
        for (height, expected) in [(1080, 791), (900, 665)] {
            let full = CGRect(x: -1920, y: 1200, width: 1920, height: height + 80)
            let appkit = CGRect(x: -1920, y: -(height + 80), width: 1920, height: height + 80)
            let area = CGRect(x: -1920, y: 1230, width: 1920, height: height)
            let work = CGRect(x: -1920, y: -(height + 80), width: 1920, height: height + 50)
            let w = OffstageWorkspace(display: 14, bounds: full, screen: appkit, visible: work, area: area,
                                      scale: 2, pixels: CGSize(width: 3840, height: (height + 80) * 2))
            let data = try JSONEncoder().encode(w.desktopValue)
            #expect(try JSONDecoder().decode(OffstageWorkspace.self, from: data) == w)
            #expect(w.workArea.height == CGFloat(height + 50))
            #expect(Int(min(w.workArea.height * 0.7, w.usable.height).rounded()) == expected)
            #expect(w.usable == CGRect(origin: .zero, size: area.size))
            let local = CGRect(x: 30, y: 10, width: 100, height: 80)
            #expect(w.globalFrame(local)?.origin == CGPoint(x: -1890, y: 1240))
            #expect(w.appKitFrame(local)?.origin == CGPoint(x: -1890, y: -120))
            #expect(w.displayPixel(local.origin) == CGPoint(x: 60, y: 80))
            #expect(w.displayPixel(CGPoint(x: 1920, y: 2)) == nil)
            #expect(w.appKitFrame(local.offsetBy(dx: 0, dy: CGFloat(height))) == nil)
            #expect(w.desktopValue.fields?["insets"]?.fields?["top"] == 30)
        }
    }

    @Test func insetWorkAreaAndFlippedOrigin() throws {
        let full = CGRect(x: 80, y: -900, width: 1600, height: 900)
        let screen = CGRect(x: 80, y: 1000, width: 1600, height: 900)
        let w = OffstageWorkspace(display: 2, bounds: full, screen: screen,
            visible: CGRect(x: 140, y: 1024, width: 1540, height: 846),
            area: CGRect(x: 80, y: -870, width: 1600, height: 860), scale: 2, pixels: CGSize(width: 3200, height: 1800))
        #expect(w.usable == CGRect(x: 60, y: 0, width: 1540, height: 846))
        #expect(w.globalFrame(CGRect(x: 0, y: 0, width: 64, height: 48)) == nil)
        #expect(w.appKitFrame(w.usable) == CGRect(x: 140, y: 1024, width: 1540, height: 846))
        #expect(w.globalFrame(w.usable) == w.workArea.cgRect)
    }

    /// Apps started from Finder or at login have no LANG. A missing variable must not stop Chrome.
    @Test func startsWithoutOptionalVariables() throws {
        #expect(ChromeSession.environment(["HOME": "/h", "PATH": "/b"]) == ["HOME=/h", "PATH=/b"])
        let lang = getenv("LANG").map { String(cString: $0) }
        unsetenv("LANG")
        defer { if let lang { setenv("LANG", lang, 1) } }
        let session = try ChromeSession(executable: URL(fileURLWithPath: "/usr/bin/yes"),
                                        profile: FileManager.default.temporaryDirectory,
                                        frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        Darwin.kill(session.pid, SIGKILL)
    }

    @Test func browserConstraintsAndRouting() throws {
        #expect(try ChromeSession.url([:]) == "about:blank")
        #expect(try ChromeSession.url(["url":"https://example.org/a"]) == "https://example.org/a")
        for invalid: DesktopValue in ["chrome://settings", "file:///etc/hosts", "javascript:alert(0)", "https://user:pass@example.org", 6] {
            #expect(throws: DesktopError("INVALID_ARGUMENT")) { try ChromeSession.url(["url": invalid]) }
        }
        let area = CGRect(x: 24, y: 31, width: 800, height: 600)
        for i in 0...16 { #expect(try area.contains(ChromeSession.frame(in: area, index: i))) }
        let positioned: DesktopFields = ["x": 30, "y": 35, "width": 680, "height": 580]
        #expect(try ChromeSession.frame(in: area, index: 0, args: positioned) == CGRect(x: 30, y: 35, width: 680, height: 580))
        #expect(throws: DesktopError("OUT_OF_SCOPE")) {
            try ChromeSession.frame(in: area, index: 0, args: ["x": 900, "y": 50, "width": 680, "height": 580])
        }
        #expect(throws: DesktopError("INVALID_ARGUMENT")) { try ChromeSession.frame(in: area, index: 0, args: ["x": 1]) }
        #expect(throws: DesktopError("INVALID_SIZE")) { try ChromeSession.frame(in: .zero, index: 0) }
        #expect(DesktopAdapter.supported(URL(fileURLWithPath: "/tmp/Google Chrome.app")) == nil)
        #expect(DesktopAdapter.supported(URL(fileURLWithPath: "/tmp/TextEdit.app")) == nil)
        #expect(throws: DesktopError("UNSUPPORTED_BACKGROUND")) {
            try DesktopAdapter.select(URL(fileURLWithPath: "/System/Applications/TextEdit.app"), args: ["adapter": "chrome"])
        }
        for flag in ["executable", "args", "profile", "port", "userDataDir", "force"] {
            #expect(throws: DesktopError("INVALID_ARGUMENT")) {
                try DesktopRequest("launch", args: [flag: "ignored"]).validate(now: Date().timeIntervalSince1970)
            }
        }
    }

    @Test func explicitIdlePolicyNeverExtendsAChildLease() throws {
        let peer = try DesktopPeerIdentity(URL(fileURLWithPath: "/usr/bin/true"))
        let base = DesktopSession(id: UUID(), name: "pinned", screen: "s0", display: 100, area: .zero,
            borrowed: false, scope: .peer(peer.url), follow: false, title: nil, existing: [],
            ttl: 90, opened: Date(), now: 1)
        let item = DesktopReservation(base: base, targets: [ReservedTarget(peer: peer)], idle: try DesktopIdle("always", fallback: 90))
        #expect(!item.expired(1e12))
        #expect(base.ttl == 90)
        #expect(item.summary(now: 1, privateDetails: true)["idleRemaining"] == .null)
        _ = try JSONEncoder().encode(item.summary(now: 1, privateDetails: true))
        try item.renew(DesktopIdle("2h", fallback: 90), now: 500)
        #expect(!item.expired(7699) && item.expired(7700))
        try item.renew(DesktopIdle("30m", fallback: 90), now: 600)
        #expect(!item.expired(2399))
        #expect(!item.readyToRemove(at: 2400, active: true))
        #expect(item.deferred)
        #expect(throws: DesktopError("RESERVATION_REVOKED")) { try item.renew(.always, now: 2400) }
        #expect(item.readyToRemove(at: 2403, active: false))
        #expect(throws: DesktopError("INVALID_ARGUMENT")) { try DesktopIdle("infinite", fallback: 90) }
    }

    @Test func uncleanPinnedChildCannotLeakAnInfiniteReservation() throws {
        let peer = try DesktopPeerIdentity(URL(fileURLWithPath: "/usr/bin/true"))
        let base = DesktopSession(id: UUID(), name: "busy", screen: "s0", display: 100, area: .zero,
            borrowed: false, scope: .peer(peer.url), follow: false, title: nil, existing: [],
            ttl: 90, opened: Date(), now: 1)
        let item = DesktopReservation(base: base, targets: [ReservedTarget(peer: peer)], idle: .always)
        let id = UUID()
        try item.claim(id, now: 100)
        #expect(throws: DesktopError("OCCUPIED")) { try item.renew(nil, now: 101) }
        try item.finish(id, clean: false, now: 999)
        #expect(item.revoked && item.expired(1089))
        #expect(throws: DesktopError("RESERVATION_REVOKED")) { try item.claim(UUID(), now: 1000) }
    }
}
