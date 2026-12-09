import BarGlideCore
import Foundation
import XCTest

final class BarGlideSettingsTests: XCTestCase {
    func testSettingsStorePersistsAndClampsValues() throws {
        let suiteName = "com.emcooo.barglide.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults, storageKey: "test_settings")

        // Default load when empty
        let initial = store.load()
        XCTAssertTrue(initial.enableMenuBarScrollTrigger)
        XCTAssertEqual(initial.barPlacement, .belowMenuBar)
        XCTAssertEqual(initial.filterMode, .hiddenAndOverflowOnly)

        var modified = initial
        modified.barPlacement = .leftOfNotch
        modified.filterMode = .allItems
        modified.invertMouseWheelDirection = true
        modified.scrollSensitivity = 9.9
        modified.maxBarWidthRatio = 0.05
        modified.togglePinned(MenuBarItemID(rawValue: "com.example.app::id:main"))

        store.save(modified)

        let reloaded = store.load()
        XCTAssertEqual(reloaded.barPlacement, .leftOfNotch)
        XCTAssertEqual(reloaded.filterMode, .allItems)
        XCTAssertTrue(reloaded.invertMouseWheelDirection)
        XCTAssertEqual(reloaded.scrollSensitivity, 2.5, accuracy: 0.001)
        XCTAssertEqual(reloaded.maxBarWidthRatio, 0.35, accuracy: 0.001)
        XCTAssertTrue(reloaded.pinnedIDSet.contains(MenuBarItemID(rawValue: "com.example.app::id:main")))
    }
}
