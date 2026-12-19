import Foundation

/// The CLI and service share the same local grant format. An idle timeout
/// or an operator stop has no waiting CLI process to clean up the file.
package struct DesktopGrant: Codable, Equatable {
    package let secret: String
    package let generation: Int
    package init(secret: String, generation: Int) {
        self.secret = secret
        self.generation = generation
    }

    static let directory = DesktopStore.support.deletingLastPathComponent().appendingPathComponent("Controllers", isDirectory: true)

    package static func location(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id) else { throw DesktopError("INVALID_SESSION") }
        try DesktopStore.prepare(directory)
        return directory.appendingPathComponent(uuid.uuidString + ".json")
    }

    /// Never sweep the directory or follow a symlink to another file.
    static func retire(id: UUID, owner: String, in root: URL = directory) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: root.path) else { return }
        try DesktopStore.prepare(root)
        let file = root.appendingPathComponent(id.uuidString + ".json")
        guard files.fileExists(atPath: file.path) else { return }
        let attributes = try files.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let data = try? Data(contentsOf: file), let grant = try? JSONDecoder().decode(Self.self, from: data),
              grant.secret == owner else { return }
        try files.removeItem(at: file)
    }
}
