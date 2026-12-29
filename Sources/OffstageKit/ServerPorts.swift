import Foundation

/// WindowServer keeps a port for good for some of the programs that connect to it. macOS 27 does so for every one that starts,
/// with or without Offstage. At 305,832 ports macOS ended the login session of a user, with every app in it (26.7.1, 2026-12-29).
/// Only a restart of the Mac takes them back. After logging out the same WindowServer goes on (26.6.2 and 27.2, in a VM).
package enum ServerPorts {
    /// Time to plan a restart.
    package static let many = 150_000
    /// No new tasks from here on. That night added about 16,000 an hour, so the tasks under way still have hours.
    package static let full = 200_000

    /// Lines of `top -stats command,ports`.
    static func parse(_ list: String) -> Int? {
        list.split(separator: "\n").last { $0.hasPrefix("WindowServer ") }
            .flatMap { Int($0.split(separator: " ")[1].prefix(while: \.isNumber)) }
    }

    /// top may read this without a password. It takes about a second of one core. Nil when WindowServer has fewer than others.
    static func read() async -> Int? {
        await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/top")
            process.arguments = ["-l", "1", "-o", "ports", "-n", "5", "-stats", "command,ports"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.environment = ["LC_ALL": "C"]
            guard (try? process.run()) != nil else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return parse(String(decoding: data, as: UTF8.self))
        }.value
    }
}
