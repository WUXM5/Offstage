import AppKit

/// Each approved target binds to one executable. A rebuild needs a new reservation
/// even if the launcher kept the same path.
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

/// Freeze paths, executable identities and launch modes before connecting
/// the display. An app grant cannot be used as a peer grant for its binary.
@MainActor
struct ReservedTarget {
    let peer: DesktopPeerIdentity
    let app: URL?
    let adapter: DesktopAdapter
    var scope: DesktopSession.Scope { app.map(DesktopSession.Scope.launch) ?? .peer(peer.url) }

    init(peer: DesktopPeerIdentity, app: URL? = nil, adapter: DesktopAdapter = .ordinary) {
        self.peer = peer
        self.app = app
        self.adapter = adapter
    }

    static func resolve(_ args: DesktopFields) throws -> [Self] {
        var result: [Self] = []
        var binaries = Set<URL>()
        for key in ["executable", "app"] {
            guard let field = args[key] else { continue }
            let values = field.items ?? [field]
            guard !values.isEmpty, result.count + values.count <= DesktopRequest.maximumReservationTargets
            else { throw DesktopError("INVALID_SCOPE") }
            for value in values {
                let item = [key: value]
                let target: Self
                if key == "app" {
                    let url = try DesktopAdapter.appURL(item)
                    let adapter = try DesktopAdapter.select(url, args: item)
                    guard let file = Bundle(url: url)?.executableURL else { throw DesktopError("INVALID_SCOPE") }
                    guard adapter.available(url) else { throw DesktopError("OCCUPIED") }
                    target = try Self(peer: DesktopPeerIdentity(file.resolvingSymlinksInPath()), app: url, adapter: adapter)
                } else {
                    let path = try item.string(key, limit: 4096)
                    guard path.hasPrefix("/") else { throw DesktopError("INVALID_SCOPE") }
                    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                    guard FileManager.default.isExecutableFile(atPath: url.path) else { throw DesktopError("INVALID_SCOPE") }
                    target = try Self(peer: DesktopPeerIdentity(url))
                }
                guard binaries.insert(target.peer.url).inserted else { throw DesktopError("INVALID_SCOPE") }
                result.append(target)
            }
        }
        guard !result.isEmpty else { throw DesktopError("INVALID_SCOPE") }
        return result
    }

    func revalidate() throws {
        if let app {
            guard DesktopAdapter.supported(app) == adapter,
                  Bundle(url: app)?.executableURL?.resolvingSymlinksInPath() == peer.url else {
                throw DesktopError("INSTANCE_MISMATCH")
            }
            guard adapter.available(app) else { throw DesktopError("OCCUPIED") }
        }
        guard try DesktopPeerIdentity(peer.url) == peer else { throw DesktopError("INSTANCE_MISMATCH") }
    }
}

/// The reservation owns the recorder's display slot. Its grant is never
/// registered as an input session. Each use gets a new identity and gate.
@MainActor
final class DesktopReservation {
    let base: DesktopSession
    let targets: [ReservedTarget]
    private(set) var child: UUID?
    private(set) var closing = false
    private(set) var revoked = false
    private(set) var idle: DesktopIdle
    private(set) var deferred = false

    init(base: DesktopSession, targets: [ReservedTarget], idle: DesktopIdle? = nil) {
        self.base = base
        self.targets = targets
        self.idle = idle ?? .seconds(base.ttl)
        base.deadline = self.idle.deadline(from: base.deadline - base.ttl)
    }

    func expired(_ now: Double) -> Bool { child == nil && now >= base.deadline }

    func renew(_ policy: DesktopIdle?, now: Double) throws {
        try checkAvailable(now: now)
        if let policy { idle = policy }
        base.deadline = idle.deadline(from: now)
    }

    func readyToRemove(at now: Double, active: Bool) -> Bool {
        guard !closing, expired(now) else { return false }
        deferred = active
        return !active
    }

    func authorize(_ cmd: DesktopRequest) throws {
        guard cmd.credential == base.owner else { throw DesktopError("NOT_AUTHORIZED") }
        guard cmd.generation == base.gate.generation else { throw DesktopError("CONTROL_REVOKED") }
    }

    func select(_ args: DesktopFields) throws -> ReservedTarget {
        let launch = args["app"] != nil
        guard launch != (args["executable"] != nil),
              targets.contains(where: { ($0.app != nil) == launch }) else { throw DesktopError("INVALID_SCOPE") }
        let selected: ReservedTarget?
        if launch {
            let url = try DesktopAdapter.appURL(args)
            selected = targets.first { $0.app == url }
        } else {
            let path = try args.string("executable", limit: 4096)
            guard path.hasPrefix("/") else { throw DesktopError("INSTANCE_MISMATCH") }
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            selected = targets.first { $0.app == nil && $0.peer.url == url }
        }
        guard let selected else { throw DesktopError("INSTANCE_MISMATCH") }
        try selected.revalidate()
        return selected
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
        base.deadline = clean ? idle.deadline(from: now) : now + min(base.ttl, 90)
    }

    func startClosing() throws {
        guard child == nil, !closing else { throw DesktopError("OCCUPIED") }
        closing = true
    }

    func summary(now: Double, privateDetails: Bool) -> DesktopFields {
        let state = closing ? "closing" : child != nil ? "busy" : revoked || expired(now) ? "revoked" : "idle"
        var data: DesktopFields = ["session": .string(base.id.uuidString), "state": .string(state),
            "generation": .int(base.gate.generation), "screen": .string(base.screen),
            "task": .string(base.task), "kind": "reservation", "ttl": .number(base.ttl),
            "idle": idle.label, "removalDeferred": .bool(deferred), "pixels": .int(Int(base.initialArea.width * (base.initialArea.height + 80) * 4))]
        if privateDetails {
            data["area"] = base.initialArea.desktopValue
            data["adapter"] = targets.count == 1 ? .string(base.adapter.rawValue) : .null
            data["targetCount"] = .int(targets.count)
            data["workspace"] = base.workspace?.desktopValue ?? .null
            data["transition"] = base.transition
            data["display"] = .int(base.display)
            if let child { data["activeSession"] = .string(child.uuidString) }
            else { data["idleRemaining"] = base.deadline.isFinite ? .number(max(0, base.deadline - now)) : .null }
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
        let selected = try reservation.select(cmd.args)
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
            area: base.initialArea, borrowed: false, scope: selected.scope, follow: try cmd.args.flag("follow"),
            title: nil, existing: existing, ttl: base.ttl, opened: Date(), now: now, reservation: base.id)
        s.executable = selected.peer
        s.adapter = selected.adapter
        try cmd.validate(now: Date().timeIntervalSince1970)
        try reservation.claim(s.id, now: now)
        sessions[s.id] = s
        onChange?()
        return s
    }

    func closeReservation(_ reservation: DesktopReservation) async throws -> DesktopFields {
        let base = reservation.base
        guard reservations[base.id] === reservation else { throw DesktopError("STALE_TARGET") }
        guard base.displayVacant else { throw DesktopError("OCCUPIED") }
        try reservation.startClosing()
        defer {
            reservations[base.id] = nil
            retireGrant(base)
            onChange?()
        }
        let before = DesktopTransition()
        try await recorder.returnDesktop(base.screen, owner: base.id, borrowed: false)
        let transition = before.measure("release")
        lastTransition = transition
        return ["session": .string(base.id.uuidString), "generation": .int(base.gate.generation),
                "transition": transition,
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
