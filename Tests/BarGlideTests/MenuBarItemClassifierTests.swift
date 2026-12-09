import BarGlideCore
import CoreGraphics
import XCTest

final class MenuBarItemClassifierTests: XCTestCase {
    private func notchedGeometry() -> ScreenMenuBarGeometry {
        let metrics = ScreenMetrics(
            displayID: 1,
            localizedName: "MacBook Pro",
            appKitFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            appKitVisibleFrame: CGRect(x: 0, y: 60, width: 1512, height: 885),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 663, height: 37),
            auxiliaryTopRightArea: CGRect(x: 849, y: 945, width: 663, height: 37),
            safeAreaTopInset: 37,
            backingScaleFactor: 2.0
        )
        return ScreenMenuBarGeometry(
            metrics: metrics,
            converter: ScreenCoordinateConverter(primaryDisplayHeight: 982)
        )
    }

    func testExcludesSelfAndOverflowIndicatorAndDeduplicatesMergedSources() {
        let geometry = notchedGeometry()

        let selfItem = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.emcooo.barglide", ownerName: "BarGlide", axIdentifier: "toggle", title: nil),
            ownerPID: 999,
            bundleIdentifier: "com.emcooo.barglide",
            ownerName: "BarGlide",
            title: nil,
            axDescription: nil,
            axIdentifier: "toggle",
            cgFrame: CGRect(x: 900, y: 6, width: 24, height: 24),
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .menuBarAgent
        )

        let overflowButton = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.apple.MenuBarAgent", ownerName: "System", axIdentifier: OverflowIndicatorInfo.knownIdentifier, title: nil),
            ownerPID: 100,
            bundleIdentifier: "com.apple.MenuBarAgent",
            ownerName: "System",
            title: nil,
            axDescription: "Show Hidden Menu Bar Items",
            axIdentifier: OverflowIndicatorInfo.knownIdentifier,
            cgFrame: CGRect(x: 860, y: 6, width: 18, height: 24),
            isSystemItem: true,
            supportsPress: false,
            supportsShowMenu: false,
            discoverySource: .menuBarAgent
        )

        // Same physical icon seen via MenuBarAgent wrapper AND owning app's AXExtrasMenuBar
        let agentWrapper = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.apple.MenuBarAgent", ownerName: "System", axIdentifier: nil, title: nil, occurrenceIndex: 0),
            ownerPID: 100,
            bundleIdentifier: "com.apple.MenuBarAgent",
            ownerName: "System",
            title: nil,
            axDescription: nil,
            axIdentifier: nil,
            cgFrame: CGRect(x: 1120, y: 6, width: 26, height: 24),
            isSystemItem: false,
            supportsPress: false,
            supportsShowMenu: false,
            discoverySource: .menuBarAgent
        )
        let extrasRealApp = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.raycast.macos", ownerName: "Raycast", axIdentifier: "raycast.status", title: "Raycast"),
            ownerPID: 420,
            bundleIdentifier: "com.raycast.macos",
            ownerName: "Raycast",
            title: "Raycast",
            axDescription: "Raycast",
            axIdentifier: "raycast.status",
            cgFrame: CGRect(x: 1121, y: 6, width: 26, height: 24),
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: true,
            discoverySource: .extrasMenuBar
        )

        // Two overflowed items ordered via TrailingItemPreferredPositions
        let overflowAlpha = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.example.alpha", ownerName: "Alpha", axIdentifier: "Item-0", title: "Alpha"),
            ownerPID: 501,
            bundleIdentifier: "com.example.alpha",
            ownerName: "Alpha",
            title: "Alpha",
            axDescription: nil,
            axIdentifier: "Item-0",
            cgFrame: .zero,
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .extrasMenuBar
        )
        let overflowBeta = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.example.beta", ownerName: "Beta", axIdentifier: "Item-0", title: "Beta"),
            ownerPID: 502,
            bundleIdentifier: "com.example.beta",
            ownerName: "Beta",
            title: "Beta",
            axDescription: nil,
            axIdentifier: "Item-0",
            cgFrame: CGRect(x: 300, y: 1100, width: 24, height: 24),
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .extrasMenuBar
        )

        let preferredPositions: [String: Double] = [
            "status:com.example.beta::Item-0": 520,
            "status:com.example.alpha::Item-0": 210
        ]

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: [selfItem, overflowButton, agentWrapper, extrasRealApp, overflowAlpha, overflowBeta],
            geometry: geometry,
            overflowIndicator: OverflowIndicatorInfo(cgFrame: CGRect(x: 860, y: 6, width: 18, height: 24), axDescription: "Show Hidden Menu Bar Items", isExpanded: false),
            pinnedIDs: [extrasRealApp.id],
            preferredPositions: preferredPositions,
            excludedBundleIdentifier: "com.emcooo.barglide",
            excludedPID: 999
        )

        XCTAssertEqual(snapshot.allItems.count, 3)
        XCTAssertEqual(snapshot.visibleRightOfNotchItems.count, 1)
        XCTAssertEqual(snapshot.visibleRightOfNotchItems.first?.item.ownerName, "Raycast")
        XCTAssertEqual(snapshot.visibleRightOfNotchItems.first?.isPinnedRightOfNotch, true)
        XCTAssertEqual(snapshot.visibleRightOfNotchItems.first?.item.discoverySource, .merged)

        // Overflowed items sorted by preferred position rank (higher rank first -> Beta before Alpha)
        XCTAssertEqual(snapshot.scrollableItems.map(\.item.ownerName), ["Beta", "Alpha"])
        XCTAssertEqual(snapshot.itemsForBar(filterMode: .hiddenAndOverflowOnly).count, 2)
        XCTAssertEqual(snapshot.itemsForBar(filterMode: .allItems).count, 3)
    }

    func testEmptyInputProducesValidEmptySnapshot() {
        let snapshot = MenuBarItemClassifier.classify(
            rawItems: [],
            geometry: notchedGeometry(),
            overflowIndicator: nil,
            pinnedIDs: [],
            preferredPositions: [:]
        )
        XCTAssertTrue(snapshot.allItems.isEmpty)
        XCTAssertTrue(snapshot.visibleRightOfNotchItems.isEmpty)
        XCTAssertTrue(snapshot.scrollableItems.isEmpty)
    }
}
