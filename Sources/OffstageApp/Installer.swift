import Foundation
import OffstageKit

/// 给 AI agent 用：把命令行链接到 ~/.local/bin/offstage，把说明（SKILL.md）放进各家 agent 的 skills 目录。
enum Installer {
    struct Target: Identifiable {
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

    /// 把命令行链接到 ~/.local/bin/offstage。那里已经是别的普通文件时不覆盖。
    static func installCLI() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: cliLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: cliLink.path) {
            if dest != cliTarget.path { try fm.removeItem(at: cliLink) }
        } else if fm.fileExists(atPath: cliLink.path) {
            throw OffstageError(L("\(cliLink.path) 已经有一个文件（不是链接），没有覆盖", "\(cliLink.path) already exists and is not a link; left as it is"))
        }
        if !cliInstalled { try fm.createSymbolicLink(at: cliLink, withDestinationURL: cliTarget) }
    }

    /// 给一家 agent 装说明；说明里用的是 offstage 命令，所以命令行一起装上。
    static func install(_ t: Target) throws {
        try installCLI()
        guard let text = skillText() else { return }
        try FileManager.default.createDirectory(at: t.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: t.file, atomically: true, encoding: .utf8)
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
