import CoreGraphics
import Foundation

/// Layout constants and computed window geometry for `GlideBarPanel`.
public struct BarLayoutMetrics: Equatable, Sendable {
    public let tileWidth: CGFloat
    public let tileHeight: CGFloat
    public let tileSpacing: CGFloat
    public let horizontalPadding: CGFloat
    public let verticalPadding: CGFloat
    public let screenEdgeMargin: CGFloat
    public let verticalGapBelowMenuBar: CGFloat
    public let emptyStateWidth: CGFloat
    public let minimumBarWidth: CGFloat

    public static let `default` = BarLayoutMetrics(
        tileWidth: 34,
        tileHeight: 30,
        tileSpacing: 4,
        horizontalPadding: 10,
        verticalPadding: 5,
        screenEdgeMargin: 12,
        verticalGapBelowMenuBar: 6,
        emptyStateWidth: 320,
        minimumBarWidth: 112
    )

    public init(
        tileWidth: CGFloat,
        tileHeight: CGFloat,
        tileSpacing: CGFloat,
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        screenEdgeMargin: CGFloat,
        verticalGapBelowMenuBar: CGFloat,
        emptyStateWidth: CGFloat,
        minimumBarWidth: CGFloat
    ) {
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.tileSpacing = tileSpacing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.screenEdgeMargin = screenEdgeMargin
        self.verticalGapBelowMenuBar = verticalGapBelowMenuBar
        self.emptyStateWidth = emptyStateWidth
        self.minimumBarWidth = minimumBarWidth
    }

    public var defaultPanelHeight: CGFloat {
        tileHeight + verticalPadding * 2
    }

    /// Total scrollable content width for `itemCount` tiles.
    public func contentWidth(forItemCount itemCount: Int) -> CGFloat {
        guard itemCount > 0 else { return emptyStateWidth }
        let tilesTotal = CGFloat(itemCount) * tileWidth
        let gapsTotal = CGFloat(max(0, itemCount - 1)) * tileSpacing
        return tilesTotal + gapsTotal + horizontalPadding * 2
    }
}

/// Result of laying out `GlideBarPanel` on a target display.
public struct BarPanelLayout: Equatable, Sendable {
    /// Window frame in AppKit global coordinates.
    public let appKitFrame: CGRect
    /// Effective placement actually used (e.g., `.leftOfNotch` falls back to `.belowMenuBar` on external displays).
    public let effectivePlacement: BarPlacement
    /// Total scrollable content width inside the bar viewport.
    public let contentWidth: CGFloat
    /// Maximum horizontal scroll offset (`max(0, contentWidth - viewportWidth)`).
    public let maxScrollOffset: CGFloat

    public init(
        appKitFrame: CGRect,
        effectivePlacement: BarPlacement,
        contentWidth: CGFloat,
        maxScrollOffset: CGFloat
    ) {
        self.appKitFrame = appKitFrame
        self.effectivePlacement = effectivePlacement
        self.contentWidth = contentWidth
        self.maxScrollOffset = maxScrollOffset
    }

    public var isScrollable: Bool {
        maxScrollOffset > 0.5
    }
}

/// Pure layout calculator for positioning `GlideBarPanel` on notched MacBooks and external displays.
public enum BarLayoutCalculator {
    /// Calculates the AppKit window frame and scroll bounds for the bar.
    ///
    /// - Parameters:
    ///   - itemCount: Number of icons to display (`0` triggers the empty-state width).
    ///   - geometry: Active display's menu bar and notch geometry.
    ///   - placement: Requested placement mode.
    ///   - anchorAppKitX: Optional preferred X center in AppKit coordinates (for example, BarGlide's status item center or mouse X).
    ///   - maxWidthRatio: Maximum fraction of display width for `.belowMenuBar` mode.
    ///   - metrics: Tile and spacing metrics.
    public static func calculate(
        itemCount: Int,
        geometry: ScreenMenuBarGeometry,
        placement: BarPlacement,
        anchorAppKitX: CGFloat? = nil,
        maxWidthRatio: Double = 0.82,
        metrics: BarLayoutMetrics = .default
    ) -> BarPanelLayout {
        let contentWidth = metrics.contentWidth(forItemCount: itemCount)

        if placement == .leftOfNotch, let leftArea = geometry.appKitLeftOfNotchRect, leftArea.width >= 120 {
            let maxInlineWidth = max(100, leftArea.width - 12)
            let desiredWidth = max(metrics.minimumBarWidth, contentWidth)
            let width = min(desiredWidth, maxInlineWidth)
            let height = max(24, min(leftArea.height - 4, metrics.defaultPanelHeight))

            // Align flush to the right edge of the left-of-notch area (closest to the notch / chevron)
            let originX = max(leftArea.minX + 6, leftArea.maxX - width - 6)
            let originY = leftArea.minY + ((leftArea.height - height) * 0.5).rounded()
            let frame = CGRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(), height: height.rounded())
            let maxScroll = max(0, contentWidth - frame.width)

            return BarPanelLayout(
                appKitFrame: frame,
                effectivePlacement: .leftOfNotch,
                contentWidth: contentWidth,
                maxScrollOffset: maxScroll
            )
        }

        // Default or fallback: floating glass capsule cleanly below the menu bar.
        let screen = geometry.appKitScreenFrame
        let clampedRatio = CGFloat(BarGlideSettings.clampedWidthRatio(maxWidthRatio))
        let maxAvailableWidth = max(metrics.minimumBarWidth, min(screen.width - metrics.screenEdgeMargin * 2, screen.width * clampedRatio))
        let desiredWidth = max(metrics.minimumBarWidth, contentWidth)
        let width = min(desiredWidth, maxAvailableWidth)
        let height = metrics.defaultPanelHeight

        let preferredCenterX: CGFloat
        if let anchor = anchorAppKitX {
            preferredCenterX = anchor
        } else if geometry.hasNotch {
            // Anchor subtly near the left edge of the right-of-notch strip (where overflow / chevron sits).
            preferredCenterX = geometry.appKitRightOfNotchRect.minX
        } else {
            preferredCenterX = screen.midX
        }

        let minX = screen.minX + metrics.screenEdgeMargin
        let maxX = screen.maxX - metrics.screenEdgeMargin - width
        let unclampedX = preferredCenterX - width * 0.5
        let originX = max(minX, min(unclampedX, maxX))

        let menuBarBottomY = screen.maxY - geometry.menuBarHeight
        let originY = max(screen.minY + metrics.screenEdgeMargin, menuBarBottomY - metrics.verticalGapBelowMenuBar - height)

        let frame = CGRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(), height: height.rounded())
        let maxScroll = max(0, contentWidth - frame.width)

        return BarPanelLayout(
            appKitFrame: frame,
            effectivePlacement: .belowMenuBar,
            contentWidth: contentWidth,
            maxScrollOffset: maxScroll
        )
    }
}
