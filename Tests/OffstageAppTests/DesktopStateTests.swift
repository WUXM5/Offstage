import Combine
import Foundation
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

    /// Each update draws the icon again in the menu bar of every display.
    @Test func theMenuBarIconFollowsOnlyWhatItShows() async {
        let model = AppModel(), scenes = AppScenes(model)
        var updates = 0
        let observation = scenes.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        func settle() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

        model.toast = "Saved"
        model.busy = true
        await settle()
        #expect(updates == 0)
        model.showDemo = true
        await settle()
        #expect(scenes.icon.running && scenes.icon.tasks == 1)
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
