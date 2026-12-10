import CoreGraphics
import Foundation

/// Computes exact pixel crop rectangles for individual status icons inside a
/// captured `com.apple.MenuBarAgent` window image.
public enum IconCropCalculator {
    /// Result containing the pixel crop rectangle inside the captured `CGImage`
    /// and the logical point size for crisp Retina `NSImage` construction.
    public struct CropResult: Equatable, Sendable {
        public let pixelRect: CGRect
        public let logicalPointSize: CGSize

        public init(pixelRect: CGRect, logicalPointSize: CGSize) {
            self.pixelRect = pixelRect
            self.logicalPointSize = logicalPointSize
        }
    }

    /// Maps an item's global CoreGraphics frame into pixel coordinates inside a captured window image.
    ///
    /// - Parameters:
    ///   - itemCGFrame: The status item's frame in global CG points (top-left origin).
    ///   - windowCGFrame: The captured `MenuBarAgent` window frame in global CG points.
    ///   - imagePixelSize: The actual pixel dimensions of the captured `CGImage`.
    /// - Returns: A valid integral pixel rectangle and logical point size, or `nil` if the item lies outside the captured window.
    public static func cropRect(
        itemCGFrame: CGRect,
        windowCGFrame: CGRect,
        imagePixelSize: CGSize
    ) -> CropResult? {
        guard windowCGFrame.width > 0,
              windowCGFrame.height > 0,
              imagePixelSize.width >= 2,
              imagePixelSize.height >= 2,
              itemCGFrame.width >= 2,
              itemCGFrame.height >= 2 else {
            return nil
        }

        let intersection = itemCGFrame.intersection(windowCGFrame)
        guard !intersection.isNull, intersection.width >= 2, intersection.height >= 2 else {
            return nil
        }

        let scaleX = imagePixelSize.width / windowCGFrame.width
        let scaleY = imagePixelSize.height / windowCGFrame.height

        let rawPixelRect = CGRect(
            x: (intersection.minX - windowCGFrame.minX) * scaleX,
            y: (intersection.minY - windowCGFrame.minY) * scaleY,
            width: intersection.width * scaleX,
            height: intersection.height * scaleY
        ).integral

        let imageBounds = CGRect(origin: .zero, size: imagePixelSize)
        let clamped = rawPixelRect.intersection(imageBounds)

        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
            return nil
        }

        let pointSize = CGSize(
            width: max(1, clamped.width / scaleX),
            height: max(1, clamped.height / scaleY)
        )
        return CropResult(pixelRect: clamped, logicalPointSize: pointSize)
    }
}
