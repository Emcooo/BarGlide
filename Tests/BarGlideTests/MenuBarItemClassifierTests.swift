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

    func testCollapsesRepeatedSameAppDuplicatesAndRejectsGiantFrames() {
        let geometry = notchedGeometry()

        // Simulate OneDrive leaking multiple duplicate entries across MenuBarAgent & AXExtrasMenuBar
        var rawItems: [DiscoveredMenuBarItem] = []
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: "Item-0", title: "OneDrive"),
                ownerPID: 700,
                bundleIdentifier: "com.microsoft.OneDrive",
                ownerName: "OneDrive",
                title: "OneDrive",
                axDescription: "OneDrive",
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 340, y: 6, width: 26, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: true,
                discoverySource: .extrasMenuBar
            )
        )
        for idx in 1...8 {
            rawItems.append(
                DiscoveredMenuBarItem(
                    id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: nil, title: "OneDrive", occurrenceIndex: idx),
                    ownerPID: 700,
                    bundleIdentifier: "com.microsoft.OneDrive",
                    ownerName: "OneDrive",
                    title: "OneDrive",
                    axDescription: "OneDrive",
                    axIdentifier: nil,
                    cgFrame: idx % 2 == 0 ? .zero : CGRect(x: 341, y: 6, width: 26, height: 24),
                    isSystemItem: false,
                    supportsPress: true,
                    supportsShowMenu: false,
                    discoverySource: .menuBarAgent
                )
            )
        }

        // Giant app-window toolbar control accidentally leaked -> must be filtered out
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: "main-window", title: "OneDrive Window"),
                ownerPID: 700,
                bundleIdentifier: "com.microsoft.OneDrive",
                ownerName: "OneDrive",
                title: "OneDrive Window",
                axDescription: "OneDrive Window",
                axIdentifier: "main-window",
                cgFrame: CGRect(x: 100, y: 120, width: 420, height: 280),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent
            )
        )

        // Two genuinely separate side-by-side status icons from the same app (e.g. Stats CPU + RAM) -> BOTH preserved
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "eu.exelban.Stats", ownerName: "Stats", axIdentifier: "CPU", title: "Stats"),
                ownerPID: 800,
                bundleIdentifier: "eu.exelban.Stats",
                ownerName: "Stats",
                title: "Stats",
                axDescription: "Stats",
                axIdentifier: "CPU",
                cgFrame: CGRect(x: 420, y: 6, width: 32, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .extrasMenuBar
            )
        )
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "eu.exelban.Stats", ownerName: "Stats", axIdentifier: "RAM", title: "Stats"),
                ownerPID: 800,
                bundleIdentifier: "eu.exelban.Stats",
                ownerName: "Stats",
                title: "Stats",
                axDescription: "Stats",
                axIdentifier: "RAM",
                cgFrame: CGRect(x: 460, y: 6, width: 32, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .extrasMenuBar
            )
        )

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: rawItems,
            geometry: geometry,
            overflowIndicator: nil,
            pinnedIDs: [],
            preferredPositions: [:]
        )

        let oneDriveItems = snapshot.allItems.filter { $0.item.bundleIdentifier == "com.microsoft.OneDrive" }
        let statsItems = snapshot.allItems.filter { $0.item.bundleIdentifier == "eu.exelban.Stats" }
        XCTAssertEqual(oneDriveItems.count, 1)
        XCTAssertEqual(oneDriveItems.first?.placement, .leftOfNotch)
        XCTAssertEqual(statsItems.count, 2)
    }

    func testOverflowIndicatorInferExpandedHandlesEnglishAndGermanPhrases() {
        XCTAssertFalse(OverflowIndicatorInfo.inferExpanded(fromDescription: "Show Hidden Menu Bar Items"))
        XCTAssertTrue(OverflowIndicatorInfo.inferExpanded(fromDescription: "Hide Hidden Menu Bar Items"))
        XCTAssertFalse(OverflowIndicatorInfo.inferExpanded(fromDescription: "Ausgeblendete Menüleistenobjekte einblenden"))
        XCTAssertTrue(OverflowIndicatorInfo.inferExpanded(fromDescription: "Ausgeblendete Menüleistenobjekte ausblenden"))
        XCTAssertTrue(OverflowIndicatorInfo.inferExpanded(fromDescription: "Menüleistenobjekte verbergen"))
    }

    func testPreservesMultipleSeparateOneDriveAccountsSideBySide() {
        let geometry = notchedGeometry()
        let rawItems: [DiscoveredMenuBarItem] = [
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: "Item-0", title: "OneDrive", occurrenceIndex: 0),
                ownerPID: 701,
                bundleIdentifier: "com.microsoft.OneDrive",
                ownerName: "OneDrive",
                title: "OneDrive",
                axDescription: "OneDrive",
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 240, y: 6, width: 28, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: true,
                discoverySource: .extrasMenuBar
            ),
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: "Item-0", title: "OneDrive", occurrenceIndex: 1),
                ownerPID: 702,
                bundleIdentifier: "com.microsoft.OneDrive",
                ownerName: "OneDrive",
                title: "OneDrive",
                axDescription: "OneDrive",
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 274, y: 6, width: 28, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: true,
                discoverySource: .extrasMenuBar
            ),
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.microsoft.OneDrive", ownerName: "OneDrive", axIdentifier: "Item-0", title: "OneDrive", occurrenceIndex: 2),
                ownerPID: 703,
                bundleIdentifier: "com.microsoft.OneDrive",
                ownerName: "OneDrive",
                title: "OneDrive",
                axDescription: "OneDrive",
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 308, y: 6, width: 28, height: 24),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: true,
                discoverySource: .extrasMenuBar
            )
        ]

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: rawItems,
            geometry: geometry,
            overflowIndicator: nil,
            pinnedIDs: [],
            preferredPositions: [:]
        )

        XCTAssertEqual(snapshot.scrollableItems.count, 3)
    }

    func testOverflowIndicatorRecognizesCollapsedAndExpandedMacOS27Identifiers() {
        XCTAssertTrue(OverflowIndicatorInfo.isOverflowIdentifier("menu-bar-overflow-indicator"))
        XCTAssertTrue(OverflowIndicatorInfo.isOverflowIdentifier("menu-bar-overflow-indicator-expanded"))
        XCTAssertFalse(OverflowIndicatorInfo.isOverflowIdentifier("com.apple.menuextra.clock"))

        XCTAssertFalse(
            OverflowIndicatorInfo.inferExpanded(
                identifier: "menu-bar-overflow-indicator",
                description: "Ausgeblendete Menüleistenobjekte einblenden"
            )
        )
        XCTAssertTrue(
            OverflowIndicatorInfo.inferExpanded(
                identifier: "menu-bar-overflow-indicator-expanded",
                description: nil
            )
        )
    }

    func testClassifiesMacOS27CollapsedOverflowStackRightOfNotchWithoutDroppingItems() {
        let geometry = notchedGeometry()
        let overflowInfo = OverflowIndicatorInfo(
            cgFrame: CGRect(x: 987.5, y: 1.0, width: 18.0, height: 30.0),
            axDescription: "Ausgeblendete Menüleistenobjekte einblenden",
            isExpanded: false
        )

        // 13 collapsed items parked by MenuBarAgent's AssignCollapsedOverflowFramesPass at maxX = 1004.5
        // (including 3 separate OneDrive PIDs and narrow iStat slots) + expanded indicator item to exclude.
        let collapsedSpecs: [(slot: Int, pid: Int32, bundle: String, name: String, width: CGFloat)] = [
            (0, 77614, "com.google.drivefs", "Google Drive", 32),
            (1, 1575, "com.microsoft.OneDrive", "OneDrive", 36),
            (2, 1570, "com.microsoft.OneDrive", "OneDrive", 36),
            (3, 1043, "com.microsoft.OneDrive", "OneDrive", 36),
            (4, 780, "com.knollsoft.Rectangle", "Rectangle", 38),
            (5, 796, "com.mrrockysl.muro", "Muro", 38),
            (6, 812, "app.updatest.Updatest", "Updatest", 50),
            (7, 13062, "io.tailscale.ipn.macos", "Tailscale", 38),
            (8, 801, "com.bbilous.Mouse-Jiggler-Pro", "Mouse Jiggler", 38),
            (9, 955, "com.apple.TextInputMenuAgent", "TextInputMenuAgent", 44),
            (10, 929, "com.bjango.istatmenus.status", "iStat Menus Menubar", 29),
            (11, 785, "com.steipete.codexbar", "CodexBar", 62),
            (12, 929, "com.bjango.istatmenus.status", "iStat Menus Menubar", 17)
        ]

        var rawItems: [DiscoveredMenuBarItem] = collapsedSpecs.map { spec in
            DiscoveredMenuBarItem(
                id: MenuBarItemID(
                    bundleIdentifier: spec.bundle,
                    ownerName: spec.name,
                    axIdentifier: "slot-\(spec.slot)",
                    title: spec.name,
                    occurrenceIndex: spec.slot
                ),
                ownerPID: spec.pid,
                bundleIdentifier: spec.bundle,
                ownerName: spec.name,
                title: spec.name,
                axDescription: spec.name,
                axIdentifier: "slot-\(spec.slot)",
                cgFrame: CGRect(x: 1004.5 - spec.width, y: 0, width: spec.width, height: 33),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: spec.slot
            )
        }

        // Live Activity pill sits cleanly to the LEFT of `<` (923.5..972.5) and IS visible right of the notch.
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.apple.MenuBarAgent", ownerName: "System", axIdentifier: "live-activity-pill-ax", title: nil),
                ownerPID: 661,
                bundleIdentifier: "com.apple.MenuBarAgent",
                ownerName: "System",
                title: nil,
                axDescription: "Umgehen von Schutzfunktionen",
                axIdentifier: "live-activity-pill-ax",
                cgFrame: CGRect(x: 923.5, y: 4.5, width: 49, height: 24),
                isSystemItem: true,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 13
            )
        )

        // Visible items cleanly to the RIGHT of `<` (1012.5..1492).
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "org.p0deje.Maccy", ownerName: "Maccy", axIdentifier: nil, title: nil),
                ownerPID: 793,
                bundleIdentifier: "org.p0deje.Maccy",
                ownerName: "Maccy",
                title: nil,
                axDescription: "Maccy",
                axIdentifier: nil,
                cgFrame: CGRect(x: 1060.5, y: 0, width: 32, height: 33),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 20
            )
        )
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.apple.MenuBarAgent", ownerName: "Uhr", axIdentifier: "com.apple.menuextra.clock", title: nil),
                ownerPID: 661,
                bundleIdentifier: "com.apple.MenuBarAgent",
                ownerName: "Uhr",
                title: nil,
                axDescription: "Uhr",
                axIdentifier: "com.apple.menuextra.clock",
                cgFrame: CGRect(x: 1435.5, y: 0, width: 56.5, height: 33),
                isSystemItem: true,
                supportsPress: true,
                supportsShowMenu: true,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 17
            )
        )

        // Expanded overflow button item must also be excluded if accidentally emitted.
        rawItems.append(
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.apple.MenuBarAgent", ownerName: "System", axIdentifier: OverflowIndicatorInfo.expandedIdentifier, title: nil),
                ownerPID: 661,
                bundleIdentifier: "com.apple.MenuBarAgent",
                ownerName: "System",
                title: nil,
                axDescription: "Ausgeblendete Menüleistenobjekte ausblenden",
                axIdentifier: OverflowIndicatorInfo.expandedIdentifier,
                cgFrame: CGRect(x: 987.5, y: 1, width: 18, height: 30),
                isSystemItem: true,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 24
            )
        )

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: rawItems,
            geometry: geometry,
            overflowIndicator: overflowInfo,
            pinnedIDs: [],
            preferredPositions: [:]
        )

        XCTAssertEqual(snapshot.scrollableItems.count, 13)
        XCTAssertTrue(snapshot.scrollableItems.allSatisfy { $0.placement == .overflowed && !$0.isCapturableOnBar })
        XCTAssertEqual(snapshot.scrollableItems.filter { $0.item.bundleIdentifier == "com.microsoft.OneDrive" }.count, 3)

        XCTAssertEqual(snapshot.visibleRightOfNotchItems.count, 3)
        XCTAssertTrue(snapshot.visibleRightOfNotchItems.contains { $0.item.axIdentifier == "live-activity-pill-ax" })
        XCTAssertTrue(snapshot.visibleRightOfNotchItems.contains { $0.item.ownerName == "Maccy" })
        XCTAssertTrue(snapshot.visibleRightOfNotchItems.contains { $0.item.axIdentifier == "com.apple.menuextra.clock" })
    }

    func testClassifiesSecondaryNotchedDisplayAtNonZeroCGYCorrectly() {
        // Primary display is 3440x1440; notched MacBook secondary display sits at AppKit (3440, -165, 1512, 982)
        // -> CG Y = 1440 - (-165 + 982) = 623.0!
        let metrics = ScreenMetrics(
            displayID: 2,
            localizedName: "Built-in Retina Display",
            appKitFrame: CGRect(x: 3440, y: -165, width: 1512, height: 982),
            appKitVisibleFrame: CGRect(x: 3440, y: -165, width: 1512, height: 950),
            auxiliaryTopLeftArea: CGRect(x: 3440, y: 785, width: 663.5, height: 32),
            auxiliaryTopRightArea: CGRect(x: 4288.5, y: 785, width: 663.5, height: 32),
            safeAreaTopInset: 32,
            backingScaleFactor: 2.0
        )
        let geometry = ScreenMenuBarGeometry(
            metrics: metrics,
            converter: ScreenCoordinateConverter(primaryDisplayHeight: 1440)
        )
        XCTAssertEqual(geometry.cgMenuBarRect.minY, 623, accuracy: 0.5)
        XCTAssertEqual(geometry.menuBarHeight, 33, accuracy: 0.5)

        let overflow = OverflowIndicatorInfo(
            cgFrame: CGRect(x: 4465.5, y: 624, width: 18, height: 30),
            axDescription: "Ausgeblendete Menüleistenobjekte einblenden",
            isExpanded: false
        )

        let collapsedItem = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "com.knollsoft.Rectangle", ownerName: "Rectangle", axIdentifier: nil, title: nil, occurrenceIndex: 0),
            ownerPID: 780,
            bundleIdentifier: "com.knollsoft.Rectangle",
            ownerName: "Rectangle",
            title: nil,
            axDescription: "Rectangle",
            axIdentifier: nil,
            cgFrame: CGRect(x: 4444.5, y: 623, width: 38, height: 33),
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .menuBarAgent,
            agentSlotIndex: 3
        )
        let visibleItem = DiscoveredMenuBarItem(
            id: MenuBarItemID(bundleIdentifier: "org.p0deje.Maccy", ownerName: "Maccy", axIdentifier: nil, title: nil, occurrenceIndex: 0),
            ownerPID: 793,
            bundleIdentifier: "org.p0deje.Maccy",
            ownerName: "Maccy",
            title: nil,
            axDescription: "Maccy",
            axIdentifier: nil,
            cgFrame: CGRect(x: 4490.5, y: 623, width: 32, height: 33),
            isSystemItem: false,
            supportsPress: true,
            supportsShowMenu: false,
            discoverySource: .menuBarAgent,
            agentSlotIndex: 20
        )

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: [collapsedItem, visibleItem],
            geometry: geometry,
            overflowIndicator: overflow,
            pinnedIDs: [],
            preferredPositions: [:]
        )

        XCTAssertEqual(snapshot.scrollableItems.map(\.item.ownerName), ["Rectangle"])
        XCTAssertEqual(snapshot.visibleRightOfNotchItems.map(\.item.ownerName), ["Maccy"])
    }

    func testAgentSlotIndexPreservesNativeLeftToRightOrderOverPartialPreferredPositions() {
        let geometry = notchedGeometry()
        let overflow = OverflowIndicatorInfo(
            cgFrame: CGRect(x: 987.5, y: 1.0, width: 18.0, height: 30.0),
            axDescription: "Ausgeblendete Menüleistenobjekte einblenden",
            isExpanded: false
        )

        let rawItems: [DiscoveredMenuBarItem] = [
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.example.first", ownerName: "First", axIdentifier: "Item-0", title: "First"),
                ownerPID: 101,
                bundleIdentifier: "com.example.first",
                ownerName: "First",
                title: "First",
                axDescription: nil,
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 966.5, y: 0, width: 38, height: 33),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 0
            ),
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.example.unranked", ownerName: "UnrankedMiddle", axIdentifier: nil, title: nil),
                ownerPID: 102,
                bundleIdentifier: "com.example.unranked",
                ownerName: "UnrankedMiddle",
                title: nil,
                axDescription: nil,
                axIdentifier: nil,
                cgFrame: CGRect(x: 966.5, y: 0, width: 38, height: 33),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 1
            ),
            DiscoveredMenuBarItem(
                id: MenuBarItemID(bundleIdentifier: "com.example.last", ownerName: "LastNearNotch", axIdentifier: "Item-0", title: "LastNearNotch"),
                ownerPID: 103,
                bundleIdentifier: "com.example.last",
                ownerName: "LastNearNotch",
                title: "LastNearNotch",
                axDescription: nil,
                axIdentifier: "Item-0",
                cgFrame: CGRect(x: 965.5, y: 0, width: 39, height: 33),
                isSystemItem: false,
                supportsPress: true,
                supportsShowMenu: false,
                discoverySource: .menuBarAgent,
                agentSlotIndex: 2
            )
        ]

        let preferredPositions: [String: Double] = [
            "status:com.example.first::Item-0": 800,
            "status:com.example.last::Item-0": 457
        ]

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: rawItems,
            geometry: geometry,
            overflowIndicator: overflow,
            pinnedIDs: [],
            preferredPositions: preferredPositions
        )

        XCTAssertEqual(
            snapshot.scrollableItems.map(\.item.ownerName),
            ["First", "UnrankedMiddle", "LastNearNotch"]
        )
    }
}
