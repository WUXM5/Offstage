import Darwin
import Foundation

/// Only root can clear old displays (see DisplayRegistry), and macOS gives no app that right for good. After the user entered the password
/// once, a copy of the command line tool that only root can change may clear them, with this one command and nothing else.
public enum CleanPermission {
    static let tool = "/Library/PrivilegedHelperTools/io.github.wuxm5.vdrec.clean"
    /// sudo skips files with a dot in their name.
    static func rule(_ user: uid_t) -> String { "/etc/sudoers.d/offstage_clean_\(user)" }
    static func text(_ user: uid_t) -> String { "#\(user) ALL=(root) NOPASSWD: \(tool) screen clean\n" }

    /// Whether `clean` can work. Only the user's own rule counts.
    public static var granted: Bool { safe(tool) && access(rule(getuid()), F_OK) == 0 }

    /// Only root can have put it there, and only root can change it.
    private static func safe(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == 0 && info.st_mode & 0o022 == 0
    }

    /// Without a password. False when the rule does not apply, for example on a Mac whose administrator manages sudo.
    public static func clean() async -> Bool {
        guard granted else { return false }
        return await Task.detached { run("/usr/bin/sudo", "-n", tool, "screen", "clean") }.value
    }

    /// As root. The user is the one who entered the password.
    public static func grant(to user: uid_t) throws {
        let folder = (tool as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        guard user != 0, safe(folder), safe("/etc/sudoers.d"), let program = Bundle.main.executableURL else { throw failed }
        try install(Data(contentsOf: program), at: tool, mode: 0o755)
        // A broken file in this folder would stop sudo from working at all.
        try install(Data(text(user).utf8), at: rule(user), mode: 0o440) { run("/usr/sbin/visudo", "-cqf", $0) }
    }

    /// As root. The tool goes with the last rule.
    public static func revoke(from user: uid_t) throws {
        if access(rule(user), F_OK) == 0 { try FileManager.default.removeItem(atPath: rule(user)) }
        let left = try FileManager.default.contentsOfDirectory(atPath: "/etc/sudoers.d").contains { $0.hasPrefix("offstage_clean_") }
        if !left, access(tool, F_OK) == 0 { try FileManager.default.removeItem(atPath: tool) }
    }

    private static var failed: OffstageError { OffstageError(L("没能设好自动清理", "Could not set up automatic clearing")) }

    private static func install(_ data: Data, at path: String, mode: mode_t, check: (String) -> Bool = { _ in true }) throws {
        let new = path + ".new"
        unlink(new)
        let file = open(new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw failed }
        writeAll(file, data)
        let written = lseek(file, 0, SEEK_CUR) == data.count && fchown(file, 0, 0) == 0 && fchmod(file, mode) == 0
        close(file)
        guard written, check(new), rename(new, path) == 0 else { unlink(new); throw failed }
    }

    private static func run(_ command: String...) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        for output in [\Process.standardOutput, \Process.standardError] { process[keyPath: output] = FileHandle.nullDevice }
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
