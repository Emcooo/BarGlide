import BarGlideCore
import CoreGraphics
import Foundation
import XCTest

final class MenuBarIconPixelExtractorTests: XCTestCase {
    private func makeRGBAImage(
        width: Int,
        height: Int,
        pixelProvider: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let (r, g, b, a) = pixelProvider(x, y)
                bytes[idx] = r
                bytes[idx + 1] = g
                bytes[idx + 2] = b
                bytes[idx + 3] = a
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func readPixel(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try XCTUnwrap(
            CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Note: CGContext has bottom-left origin; match top-left pixelProvider row order:
        let idx = (y * width + x) * 4
        return (bytes[idx], bytes[idx + 1], bytes[idx + 2], bytes[idx + 3])
    }

    func testExtractsTransparentGlyphFromOpaqueBlackStatusLayerCapture() throws {
        // Simulates macOS compositor returning opaque black (0,0,0,255) around a white glyph (255,255,255,255)
        let raw = try makeRGBAImage(width: 16, height: 16) { x, y in
            if x >= 5 && x <= 10 && y >= 5 && y <= 10 {
                return (255, 255, 255, 255)
            }
            return (0, 0, 0, 255)
        }

        let extracted = try XCTUnwrap(MenuBarIconPixelExtractor.extractFromStatusLayerImage(raw))
        let bgPixel = try readPixel(extracted, x: 1, y: 1)
        let fgPixel = try readPixel(extracted, x: 7, y: 7)

        XCTAssertEqual(bgPixel.3, 0)
        XCTAssertEqual(fgPixel.0, 255)
        XCTAssertEqual(fgPixel.3, 255)
    }

    func testExtractsWhiteIconOverDarkWallpaperByDifferenceMatting() throws {
        let bg = try makeRGBAImage(width: 16, height: 16) { x, _ in
            // Textured dark blue-orange wallpaper
            return (UInt8(20 + x * 2), 30, 50, 255)
        }
        let fg = try makeRGBAImage(width: 16, height: 16) { x, y in
            if x >= 4 && x <= 11 && y >= 4 && y <= 11 {
                return (250, 250, 250, 255)
            }
            return (UInt8(20 + x * 2), 30, 50, 255)
        }

        let extracted = try XCTUnwrap(
            MenuBarIconPixelExtractor.extractByWallpaperDifference(
                foreground: fg,
                background: bg,
                isDarkWallpaper: true
            )
        )

        let bgPixel = try readPixel(extracted, x: 1, y: 1)
        let fgPixel = try readPixel(extracted, x: 7, y: 7)

        XCTAssertEqual(bgPixel.3, 0)
        XCTAssertGreaterThanOrEqual(fgPixel.3, 240)
        XCTAssertGreaterThanOrEqual(fgPixel.0, 235)
    }

    func testExtractsDarkIconOverLightWallpaperByDifferenceMatting() throws {
        let bg = try makeRGBAImage(width: 16, height: 16) { _, _ in (235, 238, 242, 255) }
        let fg = try makeRGBAImage(width: 16, height: 16) { x, y in
            if x >= 5 && x <= 10 && y >= 5 && y <= 10 {
                return (15, 15, 15, 255)
            }
            return (235, 238, 242, 255)
        }

        let extracted = try XCTUnwrap(
            MenuBarIconPixelExtractor.extractByWallpaperDifference(
                foreground: fg,
                background: bg,
                isDarkWallpaper: false
            )
        )

        let bgPixel = try readPixel(extracted, x: 1, y: 1)
        let fgPixel = try readPixel(extracted, x: 7, y: 7)

        XCTAssertEqual(bgPixel.3, 0)
        XCTAssertGreaterThanOrEqual(fgPixel.3, 220)
        XCTAssertLessThanOrEqual(fgPixel.0, 30)
    }

    func testUnchangedWallpaperReturnsNil() throws {
        let bg = try makeRGBAImage(width: 12, height: 12) { _, _ in (40, 60, 80, 255) }
        let extracted = MenuBarIconPixelExtractor.extractByWallpaperDifference(
            foreground: bg,
            background: bg,
            isDarkWallpaper: true
        )
        XCTAssertNil(extracted)
    }
}
