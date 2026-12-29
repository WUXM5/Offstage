import Foundation
import os

/// App 和命令行之间的本地通信：Unix 套接字，一次连接一问一答，各一行 JSON。
public enum Control {
    public static let bundleID = "io.github.wuxm5.vdrec"

    public static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Offstage/offstage.sock").path
    }
}

public struct ControlRequest: Codable, Sendable {
    package var desktop: DesktopRequest?
    /// start、stop、status、list、screen
    public var cmd: String
    /// cmd 是 screen 时：create、place、background、remove、list
    public var action: String?
    // 录谁
    public var windowId: Int?
    public var app: String?
    public var title: String?
    public var pid: Int32?
    public var space: String?
    public var spaceId: Int?
    /// 常驻虚拟屏的 id（start 录它；screen place / remove 操作它）
    public var screen: String?
    // 怎么录
    public var output: String?
    public var size: String?
    public var fps: Int?
    public var cursor: Bool?
    public var audio: Bool?
    public var codec: String?
    public var scale: Int?
    public var duration: Double?
    /// stop 哪一段
    public var id: String?
    /// screen place：窗口在画面里的位置和大小，"x,y,宽,高"（点）
    public var frame: String?
    /// 虚拟屏的背景：#RRGGBB、图片的绝对路径或 default
    public var background: String?

    public init(cmd: String) { self.cmd = cmd }
}

/// status 里的一段录制
public struct RecordingStatus: Codable, Sendable {
    public var id: String
    public var target: String
    public var output: String
    public var elapsed: Double
    public var screen: String?

    public init(id: String, target: String, output: String, elapsed: Double, screen: String?) {
        self.id = id
        self.target = target
        self.output = output
        self.elapsed = elapsed
        self.screen = screen
    }
}

public struct ControlResponse: Codable, Sendable {
    package var desktop: DesktopFields?
    package var code: String?
    package var credential: String?
    public var ok: Bool
    public var error: String?
    /// 有没有在录的
    public var servicePID: Int32?
    public var recording: Bool?
    public var recordings: [RecordingStatus]?
    /// 这一段录制的 id
    public var id: String?
    public var target: String?
    public var output: String?
    /// start 时实际录的画面大小（点），如 "1512x982"
    public var size: String?
    public var seconds: Double?
    public var width: Int?
    public var height: Int?
    public var bytes: Int64?
    public var windows: [WindowInfo]?
    public var spaces: [EgoSpace]?
    public var screens: [ScreenInfo]?
    /// screen create / place 操作的那块虚拟屏
    public var screen: ScreenInfo?
    /// screen remove 之后这块屏是不是还接着（留着备用，或在等后面的屏）
    public var connected: Bool?
    /// 做成了，但有一点要知道
    public var note: String?

    public init(ok: Bool, error: String? = nil) {
        self.ok = ok
        self.error = error
    }
}

func makeAddress(_ path: String) -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        path.withCString { _ = strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), $0, buf.count - 1) }
    }
    return addr
}

func readLine(_ fd: Int32, limit: Int = 2 * 1024 * 1024) -> Data {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        data.append(buf, count: n)
        if data.count > limit { return Data() }
        if buf[..<n].contains(0x0A) { break }
    }
    return data
}

func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { return }
            off += n
        }
    }
}

func setTimeout(_ fd: Int32, _ seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
}

/// App 这边：监听套接字，把请求交给 handler。
public final class ControlServer: @unchecked Sendable {
    private var fd: Int32 = -1
    private var endpoint: (path: String, device: dev_t, inode: ino_t)?
    private var source: DispatchSourceRead?
    private let handler: @Sendable (ControlRequest) async -> ControlResponse
    /// Requests without an answer so far
    private let open = OSAllocatedUnfairLock(initialState: 0)

    public init(handler: @escaping @Sendable (ControlRequest) async -> ControlResponse) {
        self.handler = handler
    }

    public func start() throws { try start(at: Control.socketPath) }

    func start(at path: String) throws {
        guard fd < 0, path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DesktopError("INVALID_SOCKET")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = makeAddress(path)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { throw OffstageError(L("监听 \(path) 失败：\(String(cString: strerror(errno)))", "Could not listen on \(path): \(String(cString: strerror(errno)))")) }
        var identity = stat()
        guard lstat(path, &identity) == 0 else { throw DesktopError("INVALID_SOCKET") }
        endpoint = (path, identity.st_dev, identity.st_ino)
        chmod(path, 0o600)
        // 排不进队的连接会被拒，命令行就以为 Offstage 没开。很多任务一起来时 16 个不够
        listen(fd, SOMAXCONN)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        let listening = fd
        src.setCancelHandler { close(listening) }
        src.setEventHandler { [weak self] in self?.acceptOne() }
        src.resume()
        source = src
    }

    // Shutdown can follow a failed startup or a replacement of the local
    // service. Never unlink another server's socket.
    package func stop() {
        if let endpoint {
            var file = stat()
            if lstat(endpoint.path, &file) == 0, file.st_dev == endpoint.device,
               file.st_ino == endpoint.inode, file.st_mode & S_IFMT == S_IFSOCK {
                unlink(endpoint.path)
            }
            self.endpoint = nil
        }
        source?.cancel()
    }

    /// Until everyone who asked has an answer
    package func drain(within seconds: Double) async {
        _ = await waitUntil(seconds) { open.withLock { $0 } == 0 }
    }

    deinit {
        stop()
        if source == nil && fd >= 0 { close(fd) }
    }

    private func acceptOne() {
        let c = accept(fd, nil, nil)
        guard c >= 0 else { return }
        setTimeout(c, 10)
        let handler = self.handler, open = self.open
        open.withLock { $0 += 1 }
        DispatchQueue.global().async {
            let line = readLine(c)
            Task {
                let resp: ControlResponse
                if let req = try? JSONDecoder().decode(ControlRequest.self, from: line) {
                    resp = await handler(req)
                } else {
                    resp = ControlResponse(ok: false, error: L("请求不是合法的 JSON", "The request is not valid JSON"))
                }
                var out = (try? JSONEncoder().encode(resp)) ?? Data()
                out.append(0x0A)
                writeAll(c, out)
                close(c)
                open.withLock { $0 -= 1 }
            }
        }
    }
}

/// 命令行这边：连上 App，发一个请求，等回答。
public enum ControlClient {
    public struct NotRunning: Error {}

    public static func send(_ req: ControlRequest, timeout: Int = 180) throws -> ControlResponse {
        try send(req, to: Control.socketPath, timeout: timeout)
    }

    /// Waits while Offstage restarts, after a crash or for an update. A request that may have arrived is not sent again.
    package static func deliver(_ req: ControlRequest, grace: Double = 0.3) throws -> ControlResponse {
        let end = Date() + 150
        while true {
            do {
                let answer = try send(req)
                guard answer.code == "RESTARTING", Date() < end else { return answer }
                usleep(250_000)
            } catch is NotRunning where Date() < end && DisplayHolder.waitForReturn(grace: grace) {}
        }
    }

    static func send(_ req: ControlRequest, to path: String, timeout: Int) throws -> ControlResponse {
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw DesktopError("INVALID_SOCKET") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = makeAddress(path)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { throw NotRunning() }
        setTimeout(fd, timeout)
        var body = try JSONEncoder().encode(req)
        body.append(0x0A)
        writeAll(fd, body)
        let line = readLine(fd, limit: 128 * 1024 * 1024)
        guard !line.isEmpty else { throw OffstageError(L("Offstage 没有回答（\(timeout) 秒超时）", "Offstage did not answer (timed out after \(timeout) s)")) }
        return try JSONDecoder().decode(ControlResponse.self, from: line)
    }
}
