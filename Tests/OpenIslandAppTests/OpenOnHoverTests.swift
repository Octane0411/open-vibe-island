import Foundation
import Testing
@testable import OpenIslandApp

@MainActor
struct OpenOnHoverTests {
    @Test func clickStillOpensWhenHoverIsDisabled() {
        let defaults = UserDefaults.standard
        let key = "app.openOnHover"
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        defaults.removeObject(forKey: key)

        let model = AppModel()
        #expect(model.openOnHover)
        model.openOnHover = false
        #expect(!AppModel().openOnHover)

        model.notchStatus = .closed
        OverlayPanelController.performHoverOpen(model)
        #expect(model.notchStatus == .closed)
        model.notchOpen(reason: .click)
        #expect(model.notchStatus == .opened)

        model.notchStatus = .closed
        model.openOnHover = true
        OverlayPanelController.performHoverOpen(model)
        #expect(model.notchStatus == .opened)
    }
}
