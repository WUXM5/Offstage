import Foundation

/// Captures and recordings of the tasks, one folder for each. Nobody looks at most captures again, and an afternoon of tests
/// left 11 GB of them (2026-12-26).
enum SavedFiles {
    /// Counted from the end of the task.
    static let captures: TimeInterval = 86_400
    /// Counted from the end of the recording.
    static let movieDays = 30
    private static let mark = "io.github.wuxm5.offstage.keep"

    /// The date of the folder says when its task ended. Without this it is the date of the last file.
    static func ended(_ folder: URL) { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.path) }

    /// This recording stays until someone deletes it.
    static func keep(_ movie: URL, in store: URL) throws {
        let movie = movie.resolvingSymlinksInPath(), folder = movie.deletingLastPathComponent()
        guard movie.pathExtension == "mp4", folder.deletingLastPathComponent().path == store.resolvingSymlinksInPath().path,
              setxattr(movie.path, mark, "1", 1, 0, 0) == 0 else { throw DesktopError("NO_RECORDING") }
    }
    private static func kept(_ movie: URL) -> Bool { getxattr(movie.path, mark, nil, 0, 0, 0) >= 0 || errno != ENOATTR }

    /// Leaves the tasks that are open, and those with something left to recover.
    static func clear(_ store: URL, except open: Set<String>, now: Date = Date()) {
        let files = FileManager.default, keys: Set<URLResourceKey> = [.contentModificationDateKey]
        func list(_ folder: URL) -> [URL] { (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [] }
        func age(_ file: URL) -> TimeInterval {
            (try? file.resourceValues(forKeys: keys).contentModificationDate).map { now.timeIntervalSince($0) } ?? 0
        }
        let entries = list(store), pending = Set(entries.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
        for folder in entries where folder.hasDirectoryPath && UUID(uuidString: folder.lastPathComponent) != nil {
            let task = folder.lastPathComponent, over = age(folder) > captures
            guard !open.contains(task), !pending.contains(task) else { continue }
            // The names Offstage gives. What someone put there stays.
            for file in list(folder) where UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                let old = file.pathExtension == "png" ? over :
                    file.pathExtension == "mp4" && age(file) > Double(movieDays) * 86_400 && !kept(file)
                if old { unlink(file.path) }
            }
            // Fails when something is left.
            if over { rmdir(folder.path) }
        }
    }
}
