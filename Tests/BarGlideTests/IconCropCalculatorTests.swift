import BarGlideCore
import CoreGraphics
import XCTest

final class IconCropCalculatorTests: XCTestCase {
    func testRetina2xCropMapsGlobalCGFrameToPixelRect() {
        let windowFrame = CGRect(x: 0, y: 0, width: 1512, height: 37)
        let imagePixels = CGSize(width: 3024, height: 74)
        let itemFrame = CGRect(x: 1200, y: 5, width: 26, height: 27)

        let result = IconCropCalculator.cropRect(
            itemCGFrame: itemFrame,
            windowCGFrame: windowFrame,
            imagePixelSize: imagePixels
        )

        XCTAssertEqual(result?.pixelRect, CGRect(x: 2400, y: 10, width: 52, height: 54))
        XCTAssertEqual(result?.logicalPointSize, CGSize(width: 26, height: 27))
    }

    func testExternal1xDisplayWithOffsetOriginCropsAccurately() {
        let windowFrame = CGRect(x: 1512, y: -98, width: 1920, height: 24)
        let imagePixels = CGSize(width: 1920, height: 24)
        let itemFrame = CGRect(x: 3200, y: -96, width: 24, height: 20)

        let result = IconCropCalculator.cropRect(
            itemCGFrame: itemFrame,
            windowCGFrame: windowFrame,
            imagePixelSize: imagePixels
        )

        XCTAssertEqual(result?.pixelRect, CGRect(x: 1688, y: 2, width: 24, height: 20))
        XCTAssertEqual(result?.logicalPointSize, CGSize(width: 24, height: 20))
    }

    func testOffRowOrEmptyItemReturnsNil() {
        let windowFrame = CGRect(x: 0, y: 0, width: 1512, height: 37)
        let imagePixels = CGSize(width: 3024, height: 74)

        XCTAssertNil(
            IconCropCalculator.cropRect(
                itemCGFrame: CGRect(x: 200, y: 1116, width: 24, height: 24),
                windowCGFrame: windowFrame,
                imagePixelSize: imagePixels
            )
        )
        XCTAssertNil(
            IconCropCalculator.cropRect(
                itemCGFrame: .zero,
                windowCGFrame: windowFrame,
                imagePixelSize: imagePixels
            )
        )
    }
}
