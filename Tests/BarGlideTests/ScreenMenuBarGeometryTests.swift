import BarGlideCore
import CoreGraphics
import XCTest

final class ScreenMenuBarGeometryTests: XCTestCase {
    func testNotchedMacBookGeometryDetectsNotchAndClassifiesItems() {
        // 16-inch MacBook Pro: 1728x1117, menu bar height 37pt, notch 771...957
        let metrics = ScreenMetrics(
            displayID: 1,
            localizedName: "Integriertes Liquid Retina XDR Display",
            appKitFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            appKitVisibleFrame: CGRect(x: 0, y: 70, width: 1728, height: 1010),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 1080, width: 771, height: 37),
            auxiliaryTopRightArea: CGRect(x: 957, y: 1080, width: 771, height: 37),
            safeAreaTopInset: 37,
            backingScaleFactor: 2.0
        )
        let converter = ScreenCoordinateConverter(primaryDisplayHeight: 1117)
        let geometry = ScreenMenuBarGeometry(metrics: metrics, converter: converter)

        XCTAssertTrue(geometry.hasNotch)
        XCTAssertFalse(geometry.isMenuBarAutoHidden)
        XCTAssertEqual(geometry.menuBarHeight, 37, accuracy: 0.001)
        XCTAssertEqual(geometry.cgLeftOfNotchRect, CGRect(x: 0, y: 0, width: 771, height: 37))
        XCTAssertEqual(geometry.cgNotchRect, CGRect(x: 771, y: 0, width: 186, height: 37))
        XCTAssertEqual(geometry.cgRightOfNotchRect, CGRect(x: 957, y: 0, width: 771, height: 37))

        // Icon right of notch
        XCTAssertEqual(
            geometry.classifyPlacement(forCGFrame: CGRect(x: 1500, y: 6, width: 26, height: 24)),
            .visibleRightOfNotch
        )
        // Icon expanded left of notch
        XCTAssertEqual(
            geometry.classifyPlacement(forCGFrame: CGRect(x: 620, y: 6, width: 26, height: 24)),
            .leftOfNotch
        )
        // Icon parked off-row by macOS 27 overflow
        XCTAssertEqual(
            geometry.classifyPlacement(forCGFrame: CGRect(x: 400, y: 1116, width: 26, height: 24)),
            .overflowed
        )
        // Icon with zero frame (collapsed)
        XCTAssertEqual(
            geometry.classifyPlacement(forCGFrame: .zero),
            .overflowed
        )
    }

    func testExternalMonitorWithoutNotchComputesRightStripAndAutoHideTrigger() {
        let metrics = ScreenMetrics(
            displayID: 2,
            localizedName: "Studio Display",
            appKitFrame: CGRect(x: 1728, y: 0, width: 2560, height: 1440),
            appKitVisibleFrame: CGRect(x: 1728, y: 0, width: 2560, height: 1440),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            safeAreaTopInset: 0,
            backingScaleFactor: 2.0
        )
        let converter = ScreenCoordinateConverter(primaryDisplayHeight: 1117)
        let geometry = ScreenMenuBarGeometry(metrics: metrics, converter: converter)

        XCTAssertFalse(geometry.hasNotch)
        XCTAssertTrue(geometry.isMenuBarAutoHidden)
        XCTAssertNil(geometry.cgNotchRect)
        XCTAssertNil(geometry.cgLeftOfNotchRect)
        XCTAssertEqual(geometry.menuBarHeight, ScreenMenuBarGeometry.defaultFallbackMenuBarHeight)

        // Trigger zone shrinks to narrow top strip when menu bar is auto-hidden
        XCTAssertEqual(geometry.cgScrollTriggerRect.height, ScreenMenuBarGeometry.autoHiddenTriggerHeight)
        XCTAssertTrue(geometry.containsScrollTrigger(cgPoint: CGPoint(x: 2000, y: geometry.cgScreenFrame.minY + 4)))
        XCTAssertFalse(geometry.containsScrollTrigger(cgPoint: CGPoint(x: 2000, y: geometry.cgScreenFrame.minY + 18)))
    }
}
