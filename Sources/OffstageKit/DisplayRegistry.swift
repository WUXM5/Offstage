import ColorSync
import CoreGraphics
import Foundation

/// macOS remembers every display it has ever seen, and each one makes the work after a display change longer (see
/// DisplayLoad). Offstage's displays that are gone can be forgotten. Only root may do that without a password dialog.
public enum DisplayRegistry {
    static let profiles = URL(fileURLWithPath: "/Library/ColorSync/Profiles/Displays")

    /// Names Offstage has given its displays, also under its former name.
    static func isOurs(_ name: String) -> Bool {
        name.wholeMatch(of: #/(Offstage|VDRec)( Agent)?( Test| \d+)?/#) != nil
    }

    /// macOS names a profile after its display and the display's UUID.
    static func parse(profile file: String) -> (name: String, id: String)? {
        guard let m = file.wholeMatch(of: #/(.+)-([0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})\.icc/#) else { return nil }
        return (String(m.1), String(m.2))
    }

    /// Displays that are connected now. Empty outside a login session, where macOS doesn't say.
    private static func connected() -> Set<String> {
        var ids = [CGDirectDisplayID](repeating: 0, count: 256), count: UInt32 = 0
        CGGetOnlineDisplayList(256, &ids, &count)
        return Set(ids.prefix(Int(count)).compactMap { CGDisplayCreateUUIDFromDisplayID($0).map { text($0.takeRetainedValue()) } })
    }
    private static func text(_ id: CFUUID) -> String { CFUUIDCreateString(nil, id) as String }

    /// Offstage's displays that macOS remembers although they are gone, and the profiles left from them.
    public static func gone() throws -> (displays: Set<String>, profiles: [URL]) {
        let connected = connected()
        guard !connected.isEmpty else {
            throw OffstageError(L("要在登录了桌面的终端里运行", "Run this in a terminal on the desktop you are logged in to"))
        }
        var known: [String: String] = [:]
        withUnsafeMutablePointer(to: &known) { known in
            ColorSyncIterateDeviceProfiles({ info, known in
                guard let info = info as? [String: Any], let known,
                      info[kColorSyncDeviceClass.takeUnretainedValue() as String] as? String == kColorSyncDisplayDeviceClass.takeUnretainedValue() as String,
                      let id = info[kColorSyncDeviceID.takeUnretainedValue() as String], CFGetTypeID(id as CFTypeRef) == CFUUIDGetTypeID() else { return true }
                known.assumingMemoryBound(to: [String: String].self).pointee[DisplayRegistry.text(id as! CFUUID)] = info["DeviceDescription"] as? String
                return true
            }, known)
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil)) ?? []
        return (Set(known.filter { isOurs($0.value) && !connected.contains($0.key) }.keys), files.filter {
            guard let p = parse(profile: $0.lastPathComponent) else { return false }
            return isOurs(p.name) && !connected.contains(p.id)
        })
    }

    /// Returns how many displays macOS has forgotten.
    public static func clean() throws -> Int {
        let (displays, profiles) = try gone()
        let done = displays.filter { ColorSyncUnregisterDevice(kColorSyncDisplayDeviceClass.takeUnretainedValue(), CFUUIDCreateFromString(nil, $0 as CFString)) }
        for file in profiles { try FileManager.default.removeItem(at: file) }
        return done.count
    }
}
