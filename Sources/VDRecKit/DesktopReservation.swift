import AppKit

/// The caller approves repeated launches of one executable. A rebuild needs
/// fresh approval, even if the launcher kept the same path.
struct DesktopPeerIdentity: Equatable {
    let url: URL
    private let device: UInt64
    private let inode: UInt64
    private let modified: Date

    init(_ url: URL) throws {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: url.path),
              let info = try? files.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular,
              let device = info[.systemNumber] as? NSNumber,
              let inode = info[.systemFileNumber] as? NSNumber,
              let modified = info[.modificationDate] as? Date else { throw DesktopError("INSTANCE_MISMATCH") }
        self.url = url
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.modified = modified
    }
}

/// The reservation owns the recorder's display slot. Its grant is never
/// registered as an input session. Each use gets a new identity and gate.
@MainActor
final class DesktopReservation {
    let base: DesktopSession
    let peer: DesktopPeerIdentity
    private(set) var child: UUID?
    private(set) var closing = false
    private(set) var revoked = false

    init(base: DesktopSession, peer: DesktopPeerIdentity) {
        self.base = base
        self.peer = peer
    }

    func expired(_ now: Double) -> Bool { child == nil && now >= base.deadline }

    func authorize(_ cmd: DesktopRequest) throws {
        guard cmd.credential == base.owner else { throw DesktopError("NOT_AUTHORIZED") }
        guard cmd.generation == base.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
    }

    func checkPeer(_ path: String) throws {
        guard path.hasPrefix("/"), try DesktopPeerIdentity(URL(fileURLWithPath: path).resolvingSymlinksInPath()) == peer
        else { throw DesktopError("INSTANCE_MISMATCH") }
    }

    func checkAvailable(now: Double) throws {
        guard !closing, child == nil else { throw DesktopError("OCCUPIED") }
        guard !revoked, !expired(now) else { throw DesktopError("RESERVATION_REVOKED") }
    }

    func claim(_ id: UUID, now: Double) throws {
        try checkAvailable(now: now)
        child = id
    }

    func finish(_ id: UUID, clean: Bool, now: Double) throws {
        guard child == id else { throw DesktopError("STALE_TARGET") }
        child = nil
        revoked = !clean
        base.deadline = now + base.ttl
    }

    func startClosing() throws {
        guard child == nil, !closing else { throw DesktopError("OCCUPIED") }
        closing = true
    }

    func summary(now: Double, privateDetails: Bool) -> DesktopFields {
        let state = closing ? "closing" : child != nil ? "busy" : revoked || expired(now) ? "revoked" : "idle"
        var data: DesktopFields = ["session": .string(base.id.uuidString), "state": .string(state),
            "generation": .int(base.gate.generation), "screen": .string(base.screen),
            "task": .string(base.task), "kind": "reservation", "ttl": .number(base.ttl)]
        if privateDetails {
            data["area"] = base.initialArea.desktopValue
            data["display"] = .int(base.display)
            if let child { data["activeSession"] = .string(child.uuidString) }
            else { data["idleRemaining"] = .number(max(0, base.deadline - now)) }
        }
        return data
    }
}

extension DesktopService {
    /// No display creation, allocation, window movement or async gap between
    /// validating the empty screen and handing out the new grant.
    func acquire(_ cmd: DesktopRequest, from reservation: DesktopReservation) throws -> DesktopSession {
        try reservation.checkAvailable(now: now)
        let base = reservation.base
        let name = try cmd.taskName()
        try reservation.checkPeer(cmd.args.string("executable", limit: 4096))
        guard recorder.pending == 0, !allocating else { throw DesktopError("OCCUPIED") }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw DesktopError("PERMISSION_REQUIRED") }
        try base.displayCheck(recorder)
        let bounds = CGDisplayBounds(base.display)
        guard let mode = CGDisplayCopyDisplayMode(base.display), mode.pixelWidth == Int(bounds.width) * 2,
              mode.pixelHeight == Int(bounds.height) * 2,
              VirtualScreen.origins().keys.allSatisfy({ $0 == base.display || !VirtualScreen.adjoins(bounds, CGDisplayBounds($0)) })
        else { throw DesktopError("DISPLAY_CHANGED") }
        guard let point = CGEvent(source: nil)?.location, !bounds.contains(point),
              let windows = Windows.visibleWindowSnapshot(),
              !windows.values.contains(where: { bounds.intersects($0.frame) }) else { throw DesktopError("OCCUPIED") }

        let existing = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let s = DesktopSession(id: UUID(), name: name, screen: base.screen, display: base.display,
            area: base.initialArea, borrowed: false, scope: .peer(reservation.peer.url), follow: false,
            title: nil, existing: existing, ttl: base.ttl, opened: Date(), now: now, reservation: base.id)
        try cmd.validate(now: Date().timeIntervalSince1970)
        try reservation.claim(s.id, now: now)
        sessions[s.id] = s
        onChange?()
        return s
    }

    func closeReservation(_ reservation: DesktopReservation) async throws -> DesktopFields {
        let base = reservation.base
        guard reservations[base.id] === reservation else { throw DesktopError("STALE_TARGET") }
        try reservation.startClosing()
        defer {
            reservations[base.id] = nil
            onChange?()
        }
        try await recorder.returnDesktop(base.screen, owner: base.id, borrowed: false)
        return ["session": .string(base.id.uuidString), "generation": .int(base.gate.generation),
                "closed": true, "state": "closed", "displayParked": .bool(recorder.parkedDisplays.contains(base.screen))]
    }
}

extension DesktopRequest {
    func taskName() throws -> String {
        let name = try args.string("task", limit: 96)
        guard !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw DesktopError("INVALID_SCOPE")
        }
        return name
    }
}
