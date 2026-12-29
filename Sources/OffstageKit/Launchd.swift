import Foundation

/// What launchd knows about a process it started, such as an app that was opened with `open`. Each question takes about 5 ms.
enum Launchd {
    /// Nil once the process is gone and macOS has cleaned up after it.
    static func label(_ pid: pid_t) -> String? { label(pid, in: ask(["list"])) }
    static func label(_ pid: pid_t, in list: String) -> String? {
        list.split(separator: "\n").first { $0.hasPrefix("\(pid)\t") }?.split(separator: "\t").last.map(String.init)
    }

    /// What it was started with, as text. Nil when launchd does not say.
    static func job(_ label: String) -> String? {
        let text = ask(["print", "gui/\(getuid())/\(label)"])
        return text.isEmpty ? nil : text
    }
    static func variable(_ name: String, in job: String) -> String? {
        let start = name + " => "
        return job.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix(start) }
            .map { String($0.dropFirst(start.count)) }
    }

    private static func ask(_ arguments: [String]) -> String {
        // An app that is taken for a stranger once stays one, so one failure must not decide.
        for _ in 0..<3 {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            // Not `waitUntilExit`, which runs whatever else waits for this thread.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            if !data.isEmpty { return String(decoding: data, as: UTF8.self) }
        }
        return ""
    }
}
