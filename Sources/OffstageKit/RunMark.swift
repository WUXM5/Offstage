import Darwin
import Foundation
import os

/// `offstage run` puts its session id in the environment of the command. Everything the command starts
/// inherits it, also through `open` and after the parent has quit. macOS hides the environment of its own
/// programs and of a few others, such as Chrome. Those are recognized by their parents, up to the command itself.
package enum RunMark {
    package static let variable = "OFFSTAGE_RUN"

    private static let known = OSAllocatedUnfairLock<[pid_t: (birth: ProcessBirth, mark: String?)]>(initialState: [:])

    /// Every program that starts is looked up for each run, with all its parents, on the main thread. Reading an environment
    /// is most of that work, and it stays the same. Only a process that is just starting can still show its parent's.
    static func of(_ pid: pid_t, _ birth: ProcessBirth, read: (pid_t) -> String?? = read) -> String? {
        if let entry = known.withLock({ $0[pid] }), entry.birth == birth { return entry.mark }
        guard let mark = read(pid) else { return nil }
        if Date().timeIntervalSince1970 - birth.started > 1 { known.withLock { $0[pid] = (birth, mark) } }
        return mark
    }

    /// Nil when macOS does not say, as while the process starts another program.
    private static func read(_ pid: pid_t) -> String?? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let key = Array((variable + "=").utf8)
        return bytes[4..<size].split(separator: 0).first { $0.starts(with: key) }
            .map { String(decoding: $0.dropFirst(key.count), as: UTF8.self) }
    }

    /// Every process of a run, with or without windows.
    package static func processes(_ id: String, command: pid_t) -> [pid_t] {
        processes(FocusRules(processes: ProcessBirth(command).map { [command: $0] } ?? [:], runs: [id]))
    }
    static func processes(_ rules: FocusRules) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(max(0, Int(count))).filter(rules.holds)
    }
}
