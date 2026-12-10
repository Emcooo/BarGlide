import CoreGraphics
import Foundation

/// Pure CoreGraphics pixel extractor that isolates crisp transparent menu bar icon glyphs
/// from macOS 27 `ScreenCaptureKit` display-compositor captures.
///
/// Supports two paths:
/// 1. Direct status-layer capture (`extractFromStatusLayerImage`): preserves native alpha if present,
///    or converts opaque-black-backed light/colored glyphs into exact premultiplied transparent RGBA.
/// 2. Universal wallpaper-difference matting (`extractByWallpaperDifference`): separates any light,
///    dark, or colored icon from its exact underlying desktop wallpaper strip (`fg - bg`).
public enum MenuBarIconPixelExtractor {
    /// Extracts a transparent `CGImage` from a status-layer-only capture (wallpaper excluded).
    /// Returns `nil` if the image has no visible glyph pixels or cannot be cleanly separated without a background reference.
    public static func extractFromStatusLayerImage(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width >= 2, height >= 2 else { return nil }

        guard var pixels = renderRGBA8(image) else { return nil }
        let pixelCount = width * height

        var transparentCount = 0
        var visibleAlphaCount = 0
        var opaqueCount = 0
        var nearBlackCount = 0
        var brightPixelCount = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let r = pixels[idx]
            let g = pixels[idx + 1]
            let b = pixels[idx + 2]
            let a = pixels[idx + 3]

            if a < 16 { transparentCount += 1 }
            if a >= 40 { visibleAlphaCount += 1 }
            if a >= 240 { opaqueCount += 1 }
            let maxCh = max(r, max(g, b))
            if maxCh <= 12 { nearBlackCount += 1 }
            if maxCh >= 48 { brightPixelCount += 1 }
        }

        // Case 1: Compositor already provided native transparent alpha around the glyph.
        if transparentCount > max(4, pixelCount / 20) && visibleAlphaCount >= 4 {
            return image
        }

        // Case 2: Compositor drew light/colored icons onto an opaque black backdrop (desktop excluded).
        if opaqueCount > (pixelCount * 9) / 10 && nearBlackCount > pixelCount / 4 && brightPixelCount >= 4 {
            var nonZero = 0
            for idx in stride(from: 0, to: pixels.count, by: 4) {
                let r = pixels[idx]
                let g = pixels[idx + 1]
                let b = pixels[idx + 2]
                let maxCh = max(r, max(g, b))
                if maxCh <= 8 {
                    pixels[idx] = 0
                    pixels[idx + 1] = 0
                    pixels[idx + 2] = 0
                    pixels[idx + 3] = 0
                } else {
                    // In premultipliedLast RGBA, `(r, g, b, max(r,g,b))` reproduces exact anti-aliased
                    // white and colored glyphs composited over any wallpaper.
                    pixels[idx + 3] = maxCh
                    nonZero += 1
                }
            }
            guard nonZero >= 4 else { return nil }
            return makeImage(fromPremultipliedRGBA: pixels, width: width, height: height)
        }

        return nil
    }

    /// Extracts a transparent `CGImage` by comparing a composited menu bar crop (`foreground`)
    /// against the exact same crop captured without `MenuBarAgent` icons (`background`).
    public static func extractByWallpaperDifference(
        foreground: CGImage,
        background: CGImage,
        isDarkWallpaper: Bool
    ) -> CGImage? {
        let width = min(foreground.width, background.width)
        let height = min(foreground.height, background.height)
        guard width >= 2, height >= 2 else { return nil }

        guard let fg = renderRGBA8(foreground, targetWidth: width, targetHeight: height),
              let bg = renderRGBA8(background, targetWidth: width, targetHeight: height) else {
            return nil
        }

        var output = [UInt8](repeating: 0, count: width * height * 4)
        var visiblePixels = 0

        for idx in stride(from: 0, to: output.count, by: 4) {
            let cr = Double(fg[idx]) / 255.0
            let cg = Double(fg[idx + 1]) / 255.0
            let cb = Double(fg[idx + 2]) / 255.0

            let br = Double(bg[idx]) / 255.0
            let bgVal = Double(bg[idx + 1]) / 255.0
            let bb = Double(bg[idx + 2]) / 255.0

            let dr = cr - br
            let dg = cg - bgVal
            let db = cb - bb

            let posDiff = max(0.0, max(dr, max(dg, db)))
            let negDiff = max(0.0, max(-dr, max(-dg, -db)))
            let maxDiff = max(posDiff, negDiff)

            // Reject subtle compression/dither noise where wallpaper did not change.
            guard maxDiff >= 0.045 else {
                continue
            }

            let alpha: Double
            if posDiff > negDiff || (posDiff == negDiff && isDarkWallpaper) {
                let minBg = min(br, min(bgVal, bb))
                let denom = max(0.18, 1.0 - minBg)
                alpha = min(1.0, posDiff / denom)
            } else {
                let maxBg = max(br, max(bgVal, bb))
                let denom = max(0.18, maxBg)
                alpha = min(1.0, negDiff / denom)
            }

            guard alpha >= 0.05 else { continue }

            // Solve C = alpha * F + (1 - alpha) * B for straight foreground F, then premultiply by alpha.
            let invOneMinusA = 1.0 - alpha
            let fr = min(1.0, max(0.0, (cr - invOneMinusA * br) / alpha))
            let fgCh = min(1.0, max(0.0, (cg - invOneMinusA * bgVal) / alpha))
            let fb = min(1.0, max(0.0, (cb - invOneMinusA * bb) / alpha))

            output[idx] = UInt8(min(255.0, max(0.0, (fr * alpha * 255.0).rounded())))
            output[idx + 1] = UInt8(min(255.0, max(0.0, (fgCh * alpha * 255.0).rounded())))
            output[idx + 2] = UInt8(min(255.0, max(0.0, (fb * alpha * 255.0).rounded())))
            output[idx + 3] = UInt8(min(255.0, max(0.0, (alpha * 255.0).rounded())))
            visiblePixels += 1
        }

        guard visiblePixels >= 4 else { return nil }
        return makeImage(fromPremultipliedRGBA: output, width: width, height: height)
    }

    // MARK: - Helpers

    private static func renderRGBA8(
        _ image: CGImage,
        targetWidth: Int? = nil,
        targetHeight: Int? = nil
    ) -> [UInt8]? {
        let width = targetWidth ?? image.width
        let height = targetHeight ?? image.height
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private static func makeImage(fromPremultipliedRGBA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
