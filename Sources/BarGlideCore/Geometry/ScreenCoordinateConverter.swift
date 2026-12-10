import CoreGraphics
import Foundation

/// Pure multi-display coordinate conversion between AppKit global coordinates
/// (origin at bottom-left of the primary display, +Y upward) and CoreGraphics /
/// Accessibility / ScreenCaptureKit global coordinates (origin at top-left of
/// the primary display, +Y downward).
public struct ScreenCoordinateConverter: Equatable, Sendable {
    /// Height in points of the primary display (the display whose AppKit `frame.origin == .zero`).
    public let primaryDisplayHeight: CGFloat

    public init(primaryDisplayHeight: CGFloat) {
        self.primaryDisplayHeight = primaryDisplayHeight
    }

    /// Converts a point from AppKit screen coordinates to CoreGraphics global coordinates.
    public func appKitToCG(point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a point from CoreGraphics global coordinates to AppKit screen coordinates.
    public func cgToAppKit(point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a rectangle from AppKit screen coordinates to CoreGraphics global coordinates.
    public func appKitToCG(rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Converts a rectangle from CoreGraphics global coordinates to AppKit screen coordinates.
    public func cgToAppKit(rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}
