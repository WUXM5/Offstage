import Foundation

/// After every display change WindowServer asks ColorSync for the profiles of all displays, and waits 50 ms for them.
/// If they come later, it asks again every 5 s for as long as that stays so, once for each change so far. ColorSync
/// answers one request at a time. With enough displays, or a list of known displays that has grown long, the requests
/// pile up until WindowServer has no thread left and macOS ends the login session, with every app in it. A display on the
/// built-in HDMI port adds to the work of each request. (macOS 26.7 report of 2026-12-25, reproduced on 27.2 in a VM.)
enum DisplayLoad {
    struct Reading: Equatable {
        /// Share of one core that ColorSync's display service used lately, in percent.
        var color = 0.0
        /// CPU seconds it has used since it started.
        var used = 0.0
        /// WindowServer runs 20 to 40 threads. Each request that waits holds one, and there are about 90 to hold.
        var threads = 0
        var busy: Bool { color >= DisplayLoad.limit * 100 }
        var critical: Bool { threads >= 80 }
        /// Whether ColorSync was that busy all the time since `last`.
        func busy(since last: Reading, seconds: Double) -> Bool { used - last.used >= DisplayLoad.limit * seconds }
    }
    /// Share of one core. Requests pile up from about 60 %. Below that they cost CPU, but none has to wait: with a display
    /// on HDMI, five others already make it 25 %, and WindowServer has as many threads as without them.
    static let limit = 0.4

    /// Lines of `ps -axo pid=,%cpu=,cputime=,ucomm=`. ps may read processes of the system, other programs may not.
    static func parse(_ list: String) -> (reading: Reading, server: Int?) {
        var reading = Reading(), server: Int?
        for line in list.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 4 else { continue }
            if parts[3] == "WindowServer" { server = Int(parts[0]) }
            // ps cuts the name after 16 characters.
            if parts[3].hasPrefix("colorsync.displ") {
                reading.color = Double(parts[1]) ?? 0
                reading.used = parts[2].split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
            }
        }
        return (reading, server)
    }

    static func read() async -> Reading {
        await Task.detached {
            func ps(_ arguments: [String]) -> String {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/ps")
                process.arguments = arguments
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.environment = ["LC_ALL": "C"]
                guard (try? process.run()) != nil else { return "" }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            }
            var (reading, server) = parse(ps(["-axo", "pid=,%cpu=,cputime=,ucomm="]))
            if let server { reading.threads = max(0, ps(["-M", "-p", "\(server)"]).split(separator: "\n").count - 1) }
            return reading
        }.value
    }

    /// Whether another display can be connected without adding to a pile. Connecting several in a row keeps ColorSync
    /// busy for a moment, so give it time.
    static func hasRoom(within seconds: Double = 20) async -> Bool {
        var last = await mac.displayLoad()
        guard last.busy || last.critical else { return true }
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            // WindowServer asks every 5 s, so a shorter look can miss all of it.
            try? await Task.sleep(for: .seconds(5))
            let next = await mac.displayLoad()
            if !next.critical, !next.busy(since: last, seconds: 5) { return true }
            last = next
        }
        return false
    }
}
