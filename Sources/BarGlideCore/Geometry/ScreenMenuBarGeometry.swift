import CoreGraphics
import Foundation

/// Pure value-type mirror of `NSScreen` metrics so notch and multi-display
/// geometry calculations can be unit-tested without an active WindowServer.
public struct ScreenMetrics: Equatable, Sendable {
    public let displayID: UInt32
    public let localizedName: String
    /// Full display frame in AppKit global coordinates.
    public let appKitFrame: CGRect
    /// Visible display frame (excluding menu bar and Dock) in AppKit global coordinates.
    public let appKitVisibleFrame: CGRect
    /// `NSScreen.auxiliaryTopLeftArea` in AppKit global coordinates, if the display has a notch.
    public let auxiliaryTopLeftArea: CGRect?
    /// `NSScreen.auxiliaryTopRightArea` in AppKit global coordinates, if the display has a notch.
    public let auxiliaryTopRightArea: CGRect?
    /// `NSScreen.safeAreaInsets.top` in points.
    public let safeAreaTopInset: CGFloat
    /// Retina backing scale factor (e.g., `2.0` for MacBook Pro, `1.0` for non-Retina external display).
    public let backingScaleFactor: CGFloat

    public init(
        displayID: UInt32,
        localizedName: String,
        appKitFrame: CGRect,
        appKitVisibleFrame: CGRect,
        auxiliaryTopLeftArea: CGRect?,
        auxiliaryTopRightArea: CGRect?,
        safeAreaTopInset: CGFloat,
        backingScaleFactor: CGFloat
    ) {
        self.displayID = displayID
        self.localizedName = localizedName
        self.appKitFrame = appKitFrame
        self.appKitVisibleFrame = appKitVisibleFrame
        self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
        self.auxiliaryTopRightArea = auxiliaryTopRightArea
        self.safeAreaTopInset = safeAreaTopInset
        self.backingScaleFactor = max(1.0, backingScaleFactor)
    }
}

/// Precomputed menu bar, notch, and scroll-trigger geometry for a single display.
public struct ScreenMenuBarGeometry: Equatable, Sendable {
    public static let defaultFallbackMenuBarHeight: CGFloat = 24
    public static let autoHiddenTriggerHeight: CGFloat = 8

    public let displayID: UInt32
    public let localizedName: String
    public let backingScaleFactor: CGFloat
    public let hasNotch: Bool
    /// Indicates that the menu bar is currently auto-hidden or obscured (e.g., full-screen app).
    public let isMenuBarAutoHidden: Bool
    public let menuBarHeight: CGFloat

    /// Full screen frame in AppKit coordinates.
    public let appKitScreenFrame: CGRect
    /// Full screen frame in CoreGraphics coordinates.
    public let cgScreenFrame: CGRect

    /// Full top menu bar strip in CoreGraphics coordinates.
    public let cgMenuBarRect: CGRect
    /// Active scroll trigger zone at the top of the screen in CoreGraphics coordinates.
    public let cgScrollTriggerRect: CGRect

    /// Area to the left of the notch (in CG and AppKit coords), `nil` on displays without a notch.
    public let cgLeftOfNotchRect: CGRect?
    public let appKitLeftOfNotchRect: CGRect?

    /// Notch housing rectangle (in CG coordinates), `nil` on displays without a notch.
    public let cgNotchRect: CGRect?

    /// Primary status-item strip (right of the notch on notched MacBooks, or right half of the menu bar on external displays) in CG coordinates.
    public let cgRightOfNotchRect: CGRect
    public let appKitRightOfNotchRect: CGRect

    public init(metrics: ScreenMetrics, converter: ScreenCoordinateConverter) {
        self.displayID = metrics.displayID
        self.localizedName = metrics.localizedName
        self.backingScaleFactor = metrics.backingScaleFactor
        self.appKitScreenFrame = metrics.appKitFrame
        self.cgScreenFrame = converter.appKitToCG(rect: metrics.appKitFrame)

        let validAuxLeft = metrics.auxiliaryTopLeftArea.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        let validAuxRight = metrics.auxiliaryTopRightArea.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        let detectedNotch = (validAuxLeft != nil && validAuxRight != nil) || metrics.safeAreaTopInset > 0
        self.hasNotch = detectedNotch

        let topVisibleInset = max(0, metrics.appKitFrame.maxY - metrics.appKitVisibleFrame.maxY)
        let auxHeight = max(validAuxLeft?.height ?? 0, validAuxRight?.height ?? 0)
        let effectiveBarHeight: CGFloat
        if detectedNotch {
            let rawNotchHeight = max(auxHeight, max(metrics.safeAreaTopInset, topVisibleInset))
            // On macOS 27 Retina MacBooks with 32pt safeAreaTopInset, Window Server's "Menubar" layer is 33pt tall.
            effectiveBarHeight = (rawNotchHeight >= 31 && rawNotchHeight < 33) ? 33 : rawNotchHeight
        } else if topVisibleInset >= 18 {
            effectiveBarHeight = topVisibleInset
        } else {
            effectiveBarHeight = Self.defaultFallbackMenuBarHeight
        }
        self.menuBarHeight = effectiveBarHeight

        // On non-notched displays, if visibleFrame reaches the top edge, the menu bar is auto-hidden or a full-screen app covers it.
        // On notched displays, full-screen apps can still sit below safeAreaTopInset, so auto-hide is detected when topVisibleInset < 1.
        self.isMenuBarAutoHidden = !detectedNotch && topVisibleInset < 1

        let appKitMenuBarRect = CGRect(
            x: metrics.appKitFrame.minX,
            y: metrics.appKitFrame.maxY - effectiveBarHeight,
            width: metrics.appKitFrame.width,
            height: effectiveBarHeight
        )
        let cgBarRect = converter.appKitToCG(rect: appKitMenuBarRect)
        self.cgMenuBarRect = cgBarRect

        if let leftArea = validAuxLeft, let rightArea = validAuxRight {
            let alignedLeft = CGRect(
                x: leftArea.minX,
                y: appKitMenuBarRect.minY,
                width: leftArea.width,
                height: effectiveBarHeight
            )
            let alignedRight = CGRect(
                x: rightArea.minX,
                y: appKitMenuBarRect.minY,
                width: rightArea.width,
                height: effectiveBarHeight
            )
            self.appKitLeftOfNotchRect = alignedLeft
            self.appKitRightOfNotchRect = alignedRight

            let cgLeft = converter.appKitToCG(rect: alignedLeft)
            let cgRight = converter.appKitToCG(rect: alignedRight)
            self.cgLeftOfNotchRect = cgLeft
            self.cgRightOfNotchRect = cgRight

            let notchX = cgLeft.maxX
            let notchWidth = max(0, cgRight.minX - cgLeft.maxX)
            self.cgNotchRect = notchWidth > 0
                ? CGRect(x: notchX, y: cgBarRect.minY, width: notchWidth, height: effectiveBarHeight)
                : nil
        } else {
            self.appKitLeftOfNotchRect = nil
            self.cgLeftOfNotchRect = nil
            self.cgNotchRect = nil

            // External display without a notch: status items live on the right half of the menu bar.
            let rightHalfWidth = metrics.appKitFrame.width * 0.5
            let appKitRight = CGRect(
                x: metrics.appKitFrame.maxX - rightHalfWidth,
                y: appKitMenuBarRect.minY,
                width: rightHalfWidth,
                height: effectiveBarHeight
            )
            self.appKitRightOfNotchRect = appKitRight
            self.cgRightOfNotchRect = converter.appKitToCG(rect: appKitRight)
        }

        // Scroll trigger zone:
        // When the menu bar is visible, accept scroll gestures across the menu bar row.
        // When auto-hidden (e.g. full-screen app), restrict to a narrow top edge strip so we never hijack in-app scrolling.
        if isMenuBarAutoHidden {
            self.cgScrollTriggerRect = CGRect(
                x: cgBarRect.minX,
                y: cgBarRect.minY,
                width: cgBarRect.width,
                height: Self.autoHiddenTriggerHeight
            )
        } else {
            self.cgScrollTriggerRect = cgBarRect
        }
    }

    /// Returns whether a global CoreGraphics point lies within the active menu bar scroll trigger area.
    public func containsScrollTrigger(cgPoint: CGPoint) -> Bool {
        cgScrollTriggerRect.contains(cgPoint)
    }

    /// Determines whether an item's global CoreGraphics frame sits on the active menu bar row for this display.
    public func isOnMenuBarRow(cgFrame: CGRect) -> Bool {
        guard cgFrame.width >= 2, cgFrame.height >= 2 else { return false }
        let horizontalOverlap = cgFrame.maxX > cgScreenFrame.minX && cgFrame.minX < cgScreenFrame.maxX
        let verticalTolerance: CGFloat = 12
        let onTopRow = cgFrame.minY >= (cgScreenFrame.minY - verticalTolerance)
            && cgFrame.maxY <= (cgMenuBarRect.maxY + verticalTolerance)
        return horizontalOverlap && onTopRow
    }

    /// Classifies an item's geometric placement relative to the right-of-notch strip.
    public func classifyPlacement(forCGFrame cgFrame: CGRect) -> MenuBarItemPlacement {
        guard isOnMenuBarRow(cgFrame: cgFrame) else {
            return .overflowed
        }

        if hasNotch {
            // Item is considered visible right of the notch if its horizontal center sits inside auxiliaryTopRightArea.
            if cgFrame.midX >= cgRightOfNotchRect.minX - 1 {
                return .visibleRightOfNotch
            }
            return .leftOfNotch
        } else {
            // On displays without a notch, all on-row items in the status bar area are visible.
            return .visibleRightOfNotch
        }
    }
}
