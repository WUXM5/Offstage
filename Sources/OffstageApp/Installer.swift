import Foundation
import OffstageKit

/// 给 AI agent 用：把命令行链接到 ~/.local/bin/offstage，把说明（SKILL.md）放进各家 agent 的 skills 目录。
enum Installer {
    struct Target: Identifiable, Sendable {
        let name: String
        /// skills 目录（相对家目录）
        let dir: String
        /// 有其中任何一个目录，就算这台机器在用这个 agent
        let detect: [String]
        var id: String { dir }
        var file: URL { home.appendingPathComponent("\(dir)/offstage/SKILL.md") }
        var label: String { "~/\(dir)/offstage" }
    }

    enum State { case installed, missing, noAgent }

    /// Claude Code 读 ~/.claude/skills；Codex、pi 都读 ~/.agents/skills（2026-12-04 查过 codex 0.173、pi 的代码）。
    static let targets = [
        Target(name: "Claude Code", dir: ".claude/skills", detect: [".claude"]),
        Target(name: "Codex / pi", dir: ".agents/skills", detect: [".agents", ".codex", ".pi"]),
    ]

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var cliLink: URL { home.appendingPathComponent(".local/bin/offstage") }
    static var cliTarget: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/offstage") }

    static var cliInstalled: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: cliLink.path)) == cliTarget.path
    }

    static func state(_ t: Target) -> State {
        let fm = FileManager.default
        guard t.detect.contains(where: { fm.fileExists(atPath: home.appendingPathComponent($0).path) }) else { return .noAgent }
        return fm.fileExists(atPath: t.file.path) ? .installed : .missing
    }

    static func skillText() -> String? {
        Bundle.main.url(forResource: "SKILL", withExtension: "md").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    static var temporaryCopy: Bool {
        let url = Bundle.main.bundleURL
        return url.path.contains("/AppTranslocation/") ||
            (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    static func installCLI() throws { try install([]) }
    static func install(_ t: Target) throws { try install([t]) }

    static func install(_ selected: [Target]) throws {
        guard !temporaryCopy else {
            throw OffstageError(L("请先从「应用程序」打开 Offstage。","Open Offstage from Applications first."))
        }
        try writeTools(link: cliLink, executable: cliTarget, skills: selected.map(\.file), text: skillText())
    }

    /// 只撤自己放进去的那一份。目录或文件是链接时不动：删了会伤到链接另一头。
    static func remove(_ t: Target) throws { try removeSkill(t.file) }

    static func removeSkill(_ file: URL) throws {
        let fm = FileManager.default, folder = file.deletingLastPathComponent()
        for path in [folder.path, file.path] where (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
            throw OffstageError(L("\(path) 是一个链接，没有删除。", "\(path) is a link. Left it untouched."))
        }
        try fm.removeItem(at: file)
        if try fm.contentsOfDirectory(atPath: folder.path).isEmpty { try fm.removeItem(at: folder) }
    }

    static func writeTools(link: URL, executable: URL, skills: [URL], text: String?) throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: executable.path), skills.isEmpty || text?.isEmpty == false else {
            throw OffstageError(L("应用内缺少命令行或 Skill，请重新安装 Offstage。",
                                  "Missing the bundled CLI or skill. Reinstall Offstage."))
        }
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let old = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            if old != executable.path {
                let tmp = link.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                try fm.createSymbolicLink(at: tmp, withDestinationURL: executable)
                defer { try? fm.removeItem(at: tmp) }
                guard rename(tmp.path, link.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            }
        } else if fm.fileExists(atPath: link.path) {
            throw OffstageError(L("\(link.path) 已有普通文件，没有覆盖。", "\(link.path) already exists. Left it untouched."))
        } else {
            try fm.createSymbolicLink(at: link, withDestinationURL: executable)
        }
        guard let text else { return }
        for file in skills {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// Only run our bundled executable; check that the user link and responding app match it.
    static func connected() async -> Bool {
        await Task.detached(priority: .utility) {
            guard cliInstalled else { return false }
            let helper = Process(), output = Pipe()
            helper.executableURL = cliTarget
            helper.arguments = ["status", "--no-launch"]
            helper.standardOutput = output
            helper.standardError = FileHandle.nullDevice
            do {
                try helper.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                helper.waitUntilExit()
                guard helper.terminationStatus == 0 else { return false }
                let reply = try JSONDecoder().decode(ControlResponse.self, from: data)
                return cliInstalled && reply.ok && reply.servicePID == getpid()
            } catch { return false }
        }.value
    }

    /// 启动时把已经装过的说明换成这一版 App 自带的，App 更新后 agent 读到的说明跟着更新。
    static func syncInstalledSkills() {
        guard let text = skillText() else { return }
        for t in targets where state(t) == .installed {
            if (try? String(contentsOf: t.file, encoding: .utf8)) != text {
                try? text.write(to: t.file, atomically: true, encoding: .utf8)
            }
        }
    }
}
