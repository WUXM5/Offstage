import AppKit
import Darwin

/// A dedicated browser with an empty profile. Exposes only background
/// window creation and shutdown. No TCP listener or general CDP forwarding.
@MainActor
final class ChromeSession {
    let pid: pid_t
    let birth: ProcessBirth
    private let socket: Int32
    private var sequence = 0
    private var buffer = Data()

    static func url(_ args: DesktopFields) throws -> String {
        guard args["url"] != nil else { return "about:blank" }
        let value = try args.string("url", limit: 4096)
        guard value != "about:blank" else { return value }
        guard let url = URLComponents(string: value), ["http","https"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw DesktopError("INVALID_ARGUMENT") }
        return value
    }

    static func frame(in area: CGRect, index: Int, args: DesktopFields = [:]) throws -> CGRect {
        guard area.width >= 800, area.height >= 600 else { throw DesktopError("INVALID_SIZE") }
        if ["x", "y", "width", "height"].contains(where: { args[$0] != nil }) {
            let rect = try CGRect(x: args.int("x", 0...4096), y: args.int("y", 0...2560),
                                  width: args.int("width", 640...4096), height: args.int("height", 480...2560))
            guard area.contains(rect) else { throw DesktopError("OUT_OF_SCOPE") }
            return rect
        }
        let size = CGSize(width: min(1120, area.width - 32), height: min(760, area.height - 32))
        let step = CGFloat(index % 7) * 36
        return CGRect(x: floor(area.minX + min(40 + step, area.width - size.width - 16)),
                      y: floor(area.minY + min(40 + step, area.height - size.height - 16)),
                      width: size.width, height: size.height)
    }

    /// Variables handed to Chrome. The return type is declared on purpose: strdup takes an optional,
    /// so in one chained expression Swift infers String? elements and a missing variable
    /// (LANG is unset in every app started from Finder or at login) reaches strdup as nil.
    static func environment(_ all: [String: String]) -> [String] {
        ["HOME", "TMPDIR", "USER", "LOGNAME", "PATH", "LANG", "__CF_USER_TEXT_ENCODING"]
            .compactMap { key in all[key].map { "\(key)=\($0)" } }
    }

    init(executable: URL, profile: URL, frame: CGRect) throws {
        var pair = [Int32](repeating: -1, count: 2)
        let failure = DesktopError("BROWSER_PIPE_FAILED")
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw failure }
        var transferred = false
        defer {
            Darwin.close(pair[1])
            if !transferred { Darwin.close(pair[0]) }
        }
        var one: Int32 = 1
        guard setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0 else { throw failure }
        // Use a descriptor above Chrome's reserved fds even when the launching
        // service started with stdin, stdout or stderr closed.
        let child = fcntl(pair[1], F_DUPFD_CLOEXEC, 5)
        guard child >= 5 else { throw failure }
        defer { Darwin.close(child) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, child, 3) == 0,
              posix_spawn_file_actions_adddup2(&actions, child, 4) == 0 else { throw failure }
        let args = [executable.path, "--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check",
                    "--disable-background-networking", "--disable-sync", "--disable-component-update",
                    "--remote-debugging-pipe", "--no-startup-window",
                    "--window-position=\(Int(frame.minX)),\(Int(frame.minY))",
                    "--window-size=\(Int(frame.width)),\(Int(frame.height))"]
        var argv = args.map { strdup($0) } + [nil]
        var envp = Self.environment(ProcessInfo.processInfo.environment).map { strdup($0) } + [nil]
        defer { for ptr in argv + envp { free(ptr) } }
        var childPID: pid_t = 0
        guard argv.dropLast().allSatisfy({ $0 != nil }),
              envp.dropLast().allSatisfy({ $0 != nil }),
              posix_spawn(&childPID, executable.path, &actions, &attrs, &argv, &envp) == 0
        else { throw failure }
        let identifier = childPID
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(identifier, &status, 0) == -1 && errno == EINTR {}
        }
        guard let born = ProcessBirth(childPID) else { throw failure }
        pid = childPID
        birth = born
        socket = pair[0]
        transferred = true
    }

    deinit { Darwin.close(socket) }

    private func send(_ method: String, params: DesktopFields) throws {
        sequence += 1
        let msg: DesktopFields = ["id": .int(sequence), "method": .string(method), "params": .object(params)]
        var payload = try JSONEncoder().encode(msg)
        payload.append(0)
        guard ProcessBirth(pid) == birth, payload.withUnsafeBytes({ Darwin.write(socket, $0.baseAddress, $0.count) }) == payload.count
        else { throw DesktopError("BROWSER_PIPE_FAILED") }
    }

    /// Single outstanding request, bounded buffer and nonblocking polling.
    /// Yield to takeover, expiry and window ownership checks during startup.
    private func call(_ method: String, params: DesktopFields = [:], check: () throws -> Void) async throws -> DesktopFields {
        try check()
        try send(method, params: params)
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        var chunk = [UInt8](repeating: 0, count: 8192)
        repeat {
            try check()
            try Task.checkCancellation()
            while let end = buffer.firstIndex(of: 0) {
                let data = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                guard let reply = try? JSONDecoder().decode(DesktopFields.self, from: data) else { throw DesktopError("BROWSER_PIPE_FAILED") }
                guard reply["id"]?.integer == sequence else { continue }
                guard let result = reply["result"]?.fields else { throw DesktopError("BROWSER_PIPE_FAILED") }
                return result
            }
            let n = Darwin.read(socket, &chunk, chunk.count)
            if n > 0 && buffer.count + n <= 1_048_576 { buffer.append(contentsOf: chunk.prefix(n)) }
            else if n < 0 && (errno == EWOULDBLOCK || errno == EINTR) { try await Task.sleep(for: .milliseconds(25)) }
            else { throw DesktopError("BROWSER_PIPE_FAILED") }
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw DesktopError("BROWSER_PIPE_FAILED")
    }

    func ready(check: () throws -> Void) async throws {
        guard try await call("Browser.getVersion", check: check)["product"]?.text?.hasPrefix("Chrome/") == true
        else { throw DesktopError("BROWSER_PIPE_FAILED") }
    }

    func create(url: String, frame: CGRect, check: () throws -> Void) async throws {
        let params: DesktopFields = ["url": .string(url), "newWindow": true, "background": true,
            "left": .int(Int(frame.minX)), "top": .int(Int(frame.minY)),
            "width": .int(Int(frame.width)), "height": .int(Int(frame.height))]
        let result = try await call("Target.createTarget", params: params, check: check)
        guard let target = result["targetId"]?.text else { throw DesktopError("BROWSER_PIPE_FAILED") }
        let lookup = try await call("Browser.getWindowForTarget", params: ["targetId": .string(target)], check: check)
        guard let bounds = lookup["bounds"]?.fields,
              ["left","top","width","height"].allSatisfy({ bounds[$0] == params[$0] })
        else { throw DesktopError("PLACEMENT_FAILED") }
    }

    func requestClose() { try? send("Browser.close", params: [:]) }
}

extension DesktopStore {
    func profile(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".chrome", isDirectory: true) }

    func removeProfile(_ entry: inout DesktopJournal) throws {
        guard entry.browserProfile == true else { return }
        let dir = profile(entry.session)
        if FileManager.default.fileExists(atPath: dir.path) {
            try Self.prepare(dir)
            try FileManager.default.removeItem(at: dir)
        }
        entry.browserProfile = nil
    }
}
