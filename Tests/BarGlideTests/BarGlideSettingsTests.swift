import BarGlideCore
import Foundation
import XCTest

final class BarGlideSettingsTests: XCTestCase {
    func testSettingsStorePersistsAndClampsValues() throws {
        let suiteName = "com.emcooo.barglide.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults, storageKey: "test_settings")

        // Default load when empty reflects clean collapsed Apple menu bar UX (zero passive icons when collapsed)
        let initial = store.load()
        XCTAssertTrue(initial.attachToNativeOverflow)
        XCTAssertFalse(initial.alwaysShowInFreeLeftSpace)
        XCTAssertTrue(initial.enableMenuBarScrollTrigger)
        XCTAssertTrue(initial.enableClickAndDragPanning)
        XCTAssertEqual(initial.barPlacement, .leftOfNotch)
        XCTAssertEqual(initial.filterMode, .hiddenAndOverflowOnly)
        XCTAssertFalse(initial.autoCloseAfterClick)
        XCTAssertFalse(initial.showScrollIndicator)
        XCTAssertFalse(initial.showMenuBarStatusIcon)

        var modified = initial
        modified.attachToNativeOverflow = false
        modified.alwaysShowInFreeLeftSpace = true
        modified.enableClickAndDragPanning = false
        modified.barPlacement = .belowMenuBar
        modified.filterMode = .allItems
        modified.invertMouseWheelDirection = true
        modified.autoCloseAfterClick = true
        modified.showScrollIndicator = true
        modified.showMenuBarStatusIcon = true
        modified.scrollSensitivity = 9.9
        modified.maxBarWidthRatio = 0.05
        modified.togglePinned(MenuBarItemID(rawValue: "com.example.app::id:main"))

        store.save(modified)

        let reloaded = store.load()
        XCTAssertFalse(reloaded.attachToNativeOverflow)
        XCTAssertTrue(reloaded.alwaysShowInFreeLeftSpace)
        XCTAssertFalse(reloaded.enableClickAndDragPanning)
        XCTAssertEqual(reloaded.barPlacement, .belowMenuBar)
        XCTAssertEqual(reloaded.filterMode, .allItems)
        XCTAssertTrue(reloaded.invertMouseWheelDirection)
        XCTAssertTrue(reloaded.autoCloseAfterClick)
        XCTAssertTrue(reloaded.showScrollIndicator)
        XCTAssertTrue(reloaded.showMenuBarStatusIcon)
        XCTAssertEqual(reloaded.scrollSensitivity, 2.5, accuracy: 0.001)
        XCTAssertEqual(reloaded.maxBarWidthRatio, 0.35, accuracy: 0.001)
        XCTAssertTrue(reloaded.pinnedIDSet.contains(MenuBarItemID(rawValue: "com.example.app::id:main")))

        // Backwards-compatible decoding when older JSON lacks newer keys
        let legacyJSON = Data(#"{"attachToNativeOverflow":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(BarGlideSettings.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.alwaysShowInFreeLeftSpace)
        XCTAssertFalse(decodedLegacy.autoCloseAfterClick)
    }
}
