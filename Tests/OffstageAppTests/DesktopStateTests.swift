import Combine
import Testing
@testable import OffstageApp

@MainActor
struct DesktopStateTests {
    @Test func emptyLayoutDoesNotRedrawTheOverview() {
        let model = AppModel()
        let state = model.desktop
        var updates = 0
        let observation = state.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }

        for _ in 0..<10 { state.updateLayout() }
        #expect(updates == 0)
        state.focused = 42
        updates = 0
        for _ in 0..<10 { state.updateLayout() }
        #expect(state.focused == nil)
        #expect(updates == 1)
    }

    @Test func occlusionKeepsControlAndOnlyPublishesChanges() {
        let model = AppModel()
        let state = model.desktop
        state.select("screen")
        state.enter()
        var updates = 0
        let observation = state.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }

        state.setExposed(false)
        state.setExposed(false)
        #expect(!state.exposed)
        #expect(state.canControl("screen"))
        state.setExposed(true)
        state.setExposed(true)
        #expect(state.exposed)
        #expect(state.canControl("screen"))
        #expect(updates == 2)
        state.disappear()
        #expect(!state.canControl("screen"))
    }
}
