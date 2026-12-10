import BarGlideCore
import CoreGraphics
import XCTest

final class BarLayoutCalculatorTests: XCTestCase {
    private func notchedGeometry() -> ScreenMenuBarGeometry {
        let metrics = ScreenMetrics(
            displayID: 1,
            localizedName: "Built-in",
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

    private func externalGeometry() -> ScreenMenuBarGeometry {
        let metrics = ScreenMetrics(
            displayID: 2,
            localizedName: "External",
            appKitFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1056),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            safeAreaTopInset: 0,
            backingScaleFactor: 1.0
        )
        return ScreenMenuBarGeometry(
            metrics: metrics,
            converter: ScreenCoordinateConverter(primaryDisplayHeight: 982)
        )
    }

    func testBelowMenuBarClampsToScreenEdgesAndEnablesScrollingForManyIcons() {
        let geometry = notchedGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 45,
            geometry: geometry,
            placement: .belowMenuBar,
            anchorAppKitX: 1500,
            maxWidthRatio: 0.80
        )

        XCTAssertEqual(layout.effectivePlacement, .belowMenuBar)
        XCTAssertFalse(layout.isInlineInMenuBar)
        XCTAssertTrue(layout.isScrollable)
        XCTAssertGreaterThan(layout.maxScrollOffset, 0)
        XCTAssertGreaterThanOrEqual(layout.appKitFrame.minX, geometry.appKitScreenFrame.minX + 12)
        XCTAssertLessThanOrEqual(layout.appKitFrame.maxX, geometry.appKitScreenFrame.maxX - 12)
        // Positioned neatly below menu bar (982 - 37 = 945)
        XCTAssertLessThan(layout.appKitFrame.maxY, 945)
    }

    func testLeftOfNotchFillsAuxiliaryTopLeftAreaFlushInlineOnNotchedMacBook() throws {
        let geometry = notchedGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 25,
            geometry: geometry,
            placement: .leftOfNotch
        )

        XCTAssertEqual(layout.effectivePlacement, .leftOfNotch)
        XCTAssertTrue(layout.isInlineInMenuBar)
        XCTAssertTrue(layout.isScrollable)
        let leftArea = try XCTUnwrap(geometry.appKitLeftOfNotchRect)
        XCTAssertEqual(layout.appKitFrame.minX, leftArea.minX.rounded(), accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.maxX, leftArea.maxX.rounded(), accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.minY, leftArea.minY.rounded(), accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.maxY, leftArea.maxY.rounded(), accuracy: 0.5)
    }

    func testLeftOfNotchStaysInlineInTopMenuBarOnExternalDisplay() {
        let geometry = externalGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 10,
            geometry: geometry,
            placement: .leftOfNotch
        )

        XCTAssertEqual(layout.effectivePlacement, .leftOfNotch)
        XCTAssertTrue(layout.isInlineInMenuBar)
        XCTAssertEqual(layout.appKitFrame.maxY, geometry.appKitScreenFrame.maxY, accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.height, geometry.menuBarHeight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(layout.appKitFrame.minX, geometry.appKitScreenFrame.minX)
        XCTAssertLessThanOrEqual(layout.appKitFrame.maxX, geometry.appKitScreenFrame.maxX)
    }

    func testEmptyStateProducesNonScrollableCompactWidth() {
        let geometry = notchedGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 0,
            geometry: geometry,
            placement: .belowMenuBar
        )

        XCTAssertFalse(layout.isInlineInMenuBar)
        XCTAssertFalse(layout.isScrollable)
        XCTAssertEqual(layout.maxScrollOffset, 0)
        XCTAssertEqual(layout.appKitFrame.width, BarLayoutMetrics.default.emptyStateWidth)
    }

    func testLeftOfNotchReservesLeadingAppTitleWidthWithoutCoveringAppleMenu() throws {
        let geometry = notchedGeometry()
        let leftArea = try XCTUnwrap(geometry.appKitLeftOfNotchRect)
        let layout = BarLayoutCalculator.calculate(
            itemCount: 15,
            geometry: geometry,
            placement: .leftOfNotch,
            leadingReservedWidth: 192
        )

        XCTAssertEqual(layout.effectivePlacement, .leftOfNotch)
        XCTAssertTrue(layout.isInlineInMenuBar)
        XCTAssertEqual(layout.appKitFrame.minX, leftArea.minX + 192, accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.maxX, leftArea.maxX, accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.height, leftArea.height, accuracy: 0.5)
    }

    func testPassiveInlineReturnsNilWhenAppMenusLeaveInsufficientSpaceBeforeNotch() {
        let geometry = notchedGeometry()
        // Safari menus reach x=653, leaving only 10pt before notch at 663 -> must NOT overlap app menus!
        let layout = BarLayoutCalculator.calculatePassiveInline(
            itemCount: 12,
            geometry: geometry,
            fullMenusReservedWidth: 653
        )
        XCTAssertNil(layout)
    }

    func testPassiveInlineRightAlignsFlushToNotchWhenFreeSpaceExists() throws {
        let geometry = notchedGeometry()
        let leftArea = try XCTUnwrap(geometry.appKitLeftOfNotchRect)
        // Finder/Claude menus end at 420 -> 243pt free before notch at 663.
        let layout = try XCTUnwrap(
            BarLayoutCalculator.calculatePassiveInline(
                itemCount: 12,
                geometry: geometry,
                fullMenusReservedWidth: 420,
                contentWidthOverride: 480
            )
        )

        XCTAssertEqual(layout.effectivePlacement, .leftOfNotch)
        XCTAssertTrue(layout.isInlineInMenuBar)
        XCTAssertTrue(layout.isScrollable)
        XCTAssertEqual(layout.appKitFrame.minX, leftArea.minX + 420, accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.maxX, leftArea.maxX, accuracy: 0.5)
        XCTAssertEqual(layout.appKitFrame.width, 243, accuracy: 0.5)

        // When fewer icons need less than available width, strip shrinks and stays flush right next to notch.
        let compactLayout = try XCTUnwrap(
            BarLayoutCalculator.calculatePassiveInline(
                itemCount: 3,
                geometry: geometry,
                fullMenusReservedWidth: 420,
                contentWidthOverride: 110
            )
        )
        XCTAssertEqual(compactLayout.appKitFrame.width, 110, accuracy: 0.5)
        XCTAssertEqual(compactLayout.appKitFrame.maxX, leftArea.maxX, accuracy: 0.5)
        XCTAssertFalse(compactLayout.isScrollable)
    }
}
