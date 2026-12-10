import BarGlideCore
import CoreGraphics
import XCTest

final class ScreenCoordinateConverterTests: XCTestCase {
    func testPrimaryScreenTopMenuBarConvertsToCGOriginZero() {
        // 14-inch MacBook Pro primary display: 1512x982
        let converter = ScreenCoordinateConverter(primaryDisplayHeight: 982)
        let appKitMenuBar = CGRect(x: 0, y: 945, width: 1512, height: 37)

        let cgMenuBar = converter.appKitToCG(rect: appKitMenuBar)
        XCTAssertEqual(cgMenuBar.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(cgMenuBar.origin.y, 0, accuracy: 0.001)
        XCTAssertEqual(cgMenuBar.width, 1512, accuracy: 0.001)
        XCTAssertEqual(cgMenuBar.height, 37, accuracy: 0.001)

        let roundTrip = converter.cgToAppKit(rect: cgMenuBar)
        XCTAssertEqual(roundTrip, appKitMenuBar)
    }

    func testExternalDisplayAbovePrimaryProducesNegativeCGY() {
        // Primary display height = 982; external 4K scaled display (2560x1440) stacked directly above it.
        // In AppKit, external display spans y = 982 ... 2422.
        let converter = ScreenCoordinateConverter(primaryDisplayHeight: 982)
        let externalTopBarAppKit = CGRect(x: 0, y: 2398, width: 2560, height: 24)

        let cgBar = converter.appKitToCG(rect: externalTopBarAppKit)
        XCTAssertEqual(cgBar.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(cgBar.origin.y, -1440, accuracy: 0.001)
        XCTAssertEqual(cgBar.height, 24, accuracy: 0.001)

        let roundTrip = converter.cgToAppKit(rect: cgBar)
        XCTAssertEqual(roundTrip, externalTopBarAppKit)
    }

    func testExternalDisplayToTheLeftPreservesNegativeX() {
        let converter = ScreenCoordinateConverter(primaryDisplayHeight: 1117)
        let pointAppKit = CGPoint(x: -420, y: 1100)

        let cgPoint = converter.appKitToCG(point: pointAppKit)
        XCTAssertEqual(cgPoint.x, -420, accuracy: 0.001)
        XCTAssertEqual(cgPoint.y, 17, accuracy: 0.001)
        XCTAssertEqual(converter.cgToAppKit(point: cgPoint), pointAppKit)
    }
}
