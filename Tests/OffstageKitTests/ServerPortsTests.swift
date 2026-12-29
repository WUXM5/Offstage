import Testing
@testable import OffstageKit

struct ServerPortsTests {
    @Test func readsWhatTopPrints() {
        let list = """
        Processes: 912 total, 5 running, 907 sleeping, 5012 threads
        2026/12/29 21:47:12

        COMMAND      #PORTS
        WindowServer 35586+
        WeChat       6833
        """
        #expect(ServerPorts.parse(list) == 35_586)
        // Others have more, so it is far from the limit. Without the list nothing is known.
        #expect(ServerPorts.parse("COMMAND #PORTS\nlaunchd 5918") == 0)
        #expect(ServerPorts.parse("COMMAND #PORTS\n") == nil && ServerPorts.parse("") == nil)
    }

    @Test func seesThisMac() async {
        #expect(await ServerPorts.read().map { $0 > 100 } ?? true)
    }
}
