import Foundation
import Testing
@testable import OffstageKit

@Suite(.serialized) struct DisplayHolderTests {
    /// The holder with displays that are only numbers, and the runs of Offstage as `sleep` processes that can end in any way.
    private final class Trial: @unchecked Sendable {
        let path = NSTemporaryDirectory() + UUID().uuidString.prefix(8) + ".sock"
        let app: Process, connection: Int32, done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var count = 0
        var reopened: Int { lock.withLock { count } }

        init(crashWaits: [Double] = [3], pauses: [Double] = [0]) throws {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw OffstageError("socketpair") }
            app = try Self.run()
            connection = pair[0]
            setTimeout(connection, 5)
            let end = pair[1], owner = app.processIdentifier
            nonisolated(unsafe) var next: UInt32 = 40
            let maker = DisplayHolder.Maker { _ in next += 1; return (next, NSObject()) } apply: { _, sizes, _ in !sizes.isEmpty }
            Thread.detachNewThread { [self] in
                DisplayHolder.serve(end, owner: owner, path: path, maker: maker, crashWaits: crashWaits, pauses: pauses) { _ in lock.withLock { count += 1 } }
                done.signal()
            }
        }
        static func run() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            try process.run()
            return process
        }
        func ask(_ ask: DisplayHolder.Ask, on fd: Int32? = nil) throws -> DisplayHolder.Answer {
            writeAll(fd ?? connection, try JSONEncoder().encode(ask) + [0x0A])
            return try JSONDecoder().decode(DisplayHolder.Answer.self, from: readLine(fd ?? connection))
        }
        func end(_ signal: Int32) {
            Darwin.kill(app.processIdentifier, signal)
            app.waitUntilExit()
            close(connection)
        }
        func next() -> Int32? {
            for _ in 0..<40 {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                var address = makeAddress(path)
                let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
                if ok == 0 { setTimeout(fd, 5); return fd }
                close(fd)
                usleep(50_000)
            }
            return nil
        }
        func ended(within seconds: Double) -> Bool { done.wait(timeout: .now() + seconds) == .success }
        var waiting: Bool { FileManager.default.fileExists(atPath: path) }
    }
    private static let spec = DisplayHolder.Spec(name: "Offstage", serial: 7, pixels: .init(width: 2560, height: 1600), millimeters: CGSize(width: 295, height: 184))

    @Test(arguments: [SIGSEGV, SIGTRAP, SIGABRT]) func theNextRunTakesOverAfterACrash(signal: Int32) throws {
        let trial = try Trial()
        let first = try #require(try trial.ask(.make(Self.spec)).display), second = try #require(try trial.ask(.make(Self.spec)).display)
        #expect(try trial.ask(.apply(first, [.init(width: 1280, height: 800)], retina: true)).ok)
        #expect(try trial.ask(.apply(99, [.init(width: 1280, height: 800)], retina: true)).ok == false)
        _ = try trial.ask(.note(Data("one".utf8)))
        _ = try trial.ask(.release(second))
        trial.end(signal)
        let next = try #require(trial.next())
        #expect(trial.reopened == 1)
        let hello = try trial.ask(.hello, on: next)
        #expect(hello == .init(version: DisplayHolder.version, revision: DisplayHolder.revision, displays: [first], note: Data("one".utf8)))
        // Clients of Offstage wait as long as the socket is there.
        #expect(trial.waiting)
        _ = try trial.ask(.note(Data("two".utf8)), on: next)
        #expect(!trial.waiting)
        // The test process has not crashed, it only lets go.
        close(next)
        #expect(trial.ended(within: 5))
        #expect(!trial.waiting && trial.reopened == 1)
    }

    /// The user forced it to quit, or it ended as it should.
    @Test(arguments: [SIGKILL, SIGTERM]) func theDisplaysGoWithOffstage(signal: Int32) throws {
        let trial = try Trial()
        _ = try trial.ask(.make(Self.spec))
        trial.end(signal)
        #expect(trial.ended(within: 2))
        #expect(!trial.waiting && trial.reopened == 0)
    }

    @Test func aCrashWithoutDisplaysIsLeftAlone() throws {
        let trial = try Trial(), id = try #require(try trial.ask(.make(Self.spec)).display)
        _ = try trial.ask(.release(id))
        trial.end(SIGSEGV)
        #expect(trial.ended(within: 2))
        #expect(trial.reopened == 0)
    }

    @Test func anUpdateIsWaitedFor() throws {
        let trial = try Trial(), id = try #require(try trial.ask(.make(Self.spec)).display)
        _ = try trial.ask(.wait(5))
        trial.end(SIGTERM)
        let next = try #require(trial.next())
        #expect(try trial.ask(.hello, on: next).displays == [id])
        #expect(trial.reopened == 0)
        close(next)
        #expect(trial.ended(within: 5))
    }

    /// The run after an update crashes. That is the first crash. The next ones come after a pause each, until there were too many.
    @Test func oneThatCrashesAgainAndAgainIsOpenedLaterAndLater() throws {
        let trial = try Trial(pauses: [0, 0.5, 1])
        _ = try trial.ask(.make(Self.spec))
        _ = try trial.ask(.wait(5))
        trial.end(SIGTERM)
        var seconds: [Double] = []
        for crash in 0..<4 {
            // Another process, as the next run would be.
            let next = Process()
            next.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            next.arguments = ["-U", trial.path]
            let input = Pipe(), output = Pipe()
            (next.standardInput, next.standardOutput) = (input, output)
            for _ in 0..<40 where !trial.waiting { usleep(50_000) }
            try next.run()
            input.fileHandleForWriting.write(try JSONEncoder().encode(DisplayHolder.Ask.note(Data())) + [0x0A])
            _ = output.fileHandleForReading.availableData
            Darwin.kill(next.processIdentifier, SIGSEGV)
            next.waitUntilExit()
            let start = Date()
            while trial.reopened == crash, Date().timeIntervalSince(start) < 2 { usleep(10_000) }
            seconds.append(Date().timeIntervalSince(start))
        }
        #expect(trial.ended(within: 5))
        #expect(!trial.waiting && trial.reopened == 3)
        #expect(seconds[0] < 0.3 && (0.45...0.9).contains(seconds[1]) && (0.95...1.5).contains(seconds[2]), "\(seconds)")
    }

    @Test func theDisplaysDoNotStayWhenNobodyComes() throws {
        let trial = try Trial(crashWaits: [0.2, 0.3])
        _ = try trial.ask(.make(Self.spec))
        trial.end(SIGSEGV)
        #expect(trial.ended(within: 3))
        #expect(!trial.waiting && trial.reopened == 2)
    }

    /// macOS can fail to open an app that crashed a moment ago.
    @Test func itIsOpenedAgainUntilItComes() throws {
        let trial = try Trial(crashWaits: [0.2, 0.2, 5]), id = try #require(try trial.ask(.make(Self.spec)).display)
        trial.end(SIGSEGV)
        for _ in 0..<60 where trial.reopened < 3 { usleep(50_000) }
        #expect(trial.waiting)
        let next = try #require(trial.next())
        #expect(try trial.ask(.hello, on: next).displays == [id])
        #expect(trial.reopened == 3)
        close(next)
        #expect(trial.ended(within: 5))
    }
}
