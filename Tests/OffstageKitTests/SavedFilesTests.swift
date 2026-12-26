import Foundation
import Testing
@testable import OffstageKit

struct SavedFilesTests {
    @Test func capturesGoAfterADayAndRecordingsAfterThirty() throws {
        let files = FileManager.default, store = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: store) }
        let now = Date(), id = UUID().uuidString, both = ["\(id).mp4", "\(id).png"], movie = ["\(id).mp4"]
        /// A task that ended so many days ago, with a capture and a recording from then.
        func task(_ days: Double, _ name: String = UUID().uuidString) throws -> URL {
            let folder = store.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in ["\(id).png", "\(id).mp4"] {
                try Data([1]).write(to: folder.appendingPathComponent(file))
                try files.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: folder.appendingPathComponent(file).path)
            }
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: folder.path)
            return folder
        }
        func left(_ folder: URL) -> [String]? { try? files.contentsOfDirectory(atPath: folder.path).sorted() }
        let fresh = try task(0.9), old = try task(1.1), month = try task(29), older = try task(31)
        let open = try task(40), unsettled = try task(40), foreign = try task(40, "notes"), kept = try task(40)
        try Data("{}".utf8).write(to: store.appendingPathComponent(unsettled.lastPathComponent + ".json"))
        try SavedFiles.keep(kept.appendingPathComponent(movie[0]), in: store)
        // It took its captures days ago and ended just now.
        let long = try task(5)
        SavedFiles.ended(long)

        // Someone put these there.
        try files.createDirectory(at: old.appendingPathComponent(UUID().uuidString + ".png"), withIntermediateDirectories: true)
        try Data([1]).write(to: old.appendingPathComponent("holiday.png"))
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-1.1 * 86_400)], ofItemAtPath: old.path)

        SavedFiles.clear(store, except: [open.lastPathComponent], now: now)
        #expect(left(fresh) == both)
        #expect(left(old)?.count == 3 && left(old)?.contains("holiday.png") == true && left(month) == movie)
        #expect(left(older) == nil)
        for folder in [open, unsettled, foreign, long] { #expect(left(folder) == both) }
        #expect(left(kept) == movie)
    }

    @Test func aWindowListIsUsedAgainForAMoment() {
        var recent = RecentList<Int>()
        #expect(recent.list(at: 5) == nil)
        recent.keep(7, asked: 5)
        #expect(recent.list(at: 5.014) == 7)
        #expect(recent.list(at: 5.016) == nil)
        recent.drop(at: 5.002)
        #expect(recent.list(at: 5.003) == nil)
        // Asked before the change, answered after it.
        recent.keep(8, asked: 5.001)
        #expect(recent.list(at: 5.004) == nil)
        recent.keep(9, asked: 5.003)
        #expect(recent.list(at: 5.004) == 9)
    }
}
