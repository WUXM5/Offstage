import Testing
@testable import OffstageKit

struct DisplayLoadTests {
    @Test func readsWhatPsPrints() {
        let list = """
          408  57.1 12496:12.02 WindowServer
          219  61.5   1:09.21 colorsync.displa
          242   0.0   0:01.48 colorsyncd
        """
        let (reading, server) = DisplayLoad.parse(list)
        #expect(server == 408 && reading.color == 61.5 && abs(reading.used - 69.21) < 0.001 && reading.busy && !reading.critical)
        #expect(DisplayLoad.parse("").reading == DisplayLoad.Reading() && DisplayLoad.parse("").server == nil)
    }

    @Test func seesThisMac() async {
        let load = await DisplayLoad.read()
        #expect(load.threads > 5 && load.used >= 0)
    }
}
