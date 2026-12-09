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
        XCTAssertTrue(layout.isScrollable)
        XCTAssertGreaterThan(layout.maxScrollOffset, 0)
        XCTAssertGreaterThanOrEqual(layout.appKitFrame.minX, geometry.appKitScreenFrame.minX + 12)
        XCTAssertLessThanOrEqual(layout.appKitFrame.maxX, geometry.appKitScreenFrame.maxX - 12)
        // Positioned neatly below menu bar (982 - 37 = 945)
        XCTAssertLessThan(layout.appKitFrame.maxY, 945)
    }

    func testLeftOfNotchFitsInsideAuxiliaryTopLeftAreaOnNotchedMacBook() throws {
        let geometry = notchedGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 25,
            geometry: geometry,
            placement: .leftOfNotch
        )

        XCTAssertEqual(layout.effectivePlacement, .leftOfNotch)
        XCTAssertTrue(layout.isScrollable)
        let leftArea = try XCTUnwrap(geometry.appKitLeftOfNotchRect)
        XCTAssertGreaterThanOrEqual(layout.appKitFrame.minX, leftArea.minX)
        XCTAssertLessThanOrEqual(layout.appKitFrame.maxX, leftArea.maxX)
        XCTAssertGreaterThanOrEqual(layout.appKitFrame.minY, leftArea.minY)
        XCTAssertLessThanOrEqual(layout.appKitFrame.maxY, leftArea.maxY)
    }

    func testLeftOfNotchFallsBackToBelowMenuBarOnExternalDisplay() {
        let geometry = externalGeometry()
        let layout = BarLayoutCalculator.calculate(
            itemCount: 10,
            geometry: geometry,
            placement: .leftOfNotch
        )

        XCTAssertEqual(layout.effectivePlacement, .belowMenuBar)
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

        XCTAssertFalse(layout.isScrollable)
        XCTAssertEqual(layout.maxScrollOffset, 0)
        XCTAssertEqual(layout.appKitFrame.width, BarLayoutMetrics.default.emptyStateWidth)
    }
}
