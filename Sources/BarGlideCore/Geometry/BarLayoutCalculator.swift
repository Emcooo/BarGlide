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
        tileWidth: 30,
        tileHeight: 26,
        tileSpacing: 2,
        horizontalPadding: 8,
        verticalPadding: 4,
        screenEdgeMargin: 12,
        verticalGapBelowMenuBar: 6,
        emptyStateWidth: 280,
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
    /// Effective placement actually used.
    public let effectivePlacement: BarPlacement
    /// Whether the panel sits flush inside the macOS menu bar row (no border, no shadow, seamless backdrop).
    public let isInlineInMenuBar: Bool
    /// Total scrollable content width inside the bar viewport.
    public let contentWidth: CGFloat
    /// Maximum horizontal scroll offset (`max(0, contentWidth - viewportWidth)`).
    public let maxScrollOffset: CGFloat

    public init(
        appKitFrame: CGRect,
        effectivePlacement: BarPlacement,
        isInlineInMenuBar: Bool,
        contentWidth: CGFloat,
        maxScrollOffset: CGFloat
    ) {
        self.appKitFrame = appKitFrame
        self.effectivePlacement = effectivePlacement
        self.isInlineInMenuBar = isInlineInMenuBar
        self.contentWidth = contentWidth
        self.maxScrollOffset = maxScrollOffset
    }

    public var isScrollable: Bool {
        maxScrollOffset > 0.5
    }
}

/// Pure layout calculator for positioning `GlideBarPanel` flush inside the left-of-notch
/// macOS menu bar (default) or optionally below the menu bar.
public enum BarLayoutCalculator {
    /// Calculates the passive inline strip occupying ONLY the unused menu bar space between the
    /// active app's last menu item (`fullMenusReservedWidth`) and the left edge of the notch.
    ///
    /// Returns `nil` when `itemCount == 0` or when fewer than `minimumPassiveWidth` points remain
    /// free, guaranteeing BarGlide never overlaps active app menus in passive mode.
    public static func calculatePassiveInline(
        itemCount: Int,
        geometry: ScreenMenuBarGeometry,
        fullMenusReservedWidth: CGFloat,
        contentWidthOverride: CGFloat? = nil,
        minimumPassiveWidth: CGFloat = 44,
        metrics: BarLayoutMetrics = .default
    ) -> BarPanelLayout? {
        guard itemCount > 0 else { return nil }
        let contentWidth = contentWidthOverride ?? metrics.contentWidth(forItemCount: itemCount)
        let reserved = max(0, fullMenusReservedWidth)

        if let leftArea = geometry.appKitLeftOfNotchRect, leftArea.width >= minimumPassiveWidth {
            let availableWidth = leftArea.width - reserved
            guard availableWidth >= minimumPassiveWidth else { return nil }
            let stripWidth = min(availableWidth, max(minimumPassiveWidth, contentWidth)).rounded()
            let frame = CGRect(
                x: (leftArea.maxX - stripWidth).rounded(),
                y: leftArea.minY.rounded(),
                width: stripWidth,
                height: leftArea.height.rounded()
            )
            let maxScroll = max(0, contentWidth - frame.width)
            return BarPanelLayout(
                appKitFrame: frame,
                effectivePlacement: .leftOfNotch,
                isInlineInMenuBar: true,
                contentWidth: contentWidth,
                maxScrollOffset: maxScroll
            )
        }

        // External display without a notch: sit in the unused middle space right before the status icons.
        let screen = geometry.appKitScreenFrame
        let inlineHeight = geometry.menuBarHeight
        let availableLeftLimit = max(0, (screen.width - geometry.appKitRightOfNotchRect.width).rounded())
        let availableWidth = availableLeftLimit - reserved
        guard availableWidth >= minimumPassiveWidth else { return nil }

        let stripWidth = min(availableWidth, max(minimumPassiveWidth, contentWidth)).rounded()
        let frame = CGRect(
            x: (screen.minX + availableLeftLimit - stripWidth).rounded(),
            y: (screen.maxY - inlineHeight).rounded(),
            width: stripWidth,
            height: inlineHeight.rounded()
        )
        let maxScroll = max(0, contentWidth - frame.width)
        return BarPanelLayout(
            appKitFrame: frame,
            effectivePlacement: .leftOfNotch,
            isInlineInMenuBar: true,
            contentWidth: contentWidth,
            maxScrollOffset: maxScroll
        )
    }

    public static func calculate(
        itemCount: Int,
        geometry: ScreenMenuBarGeometry,
        placement: BarPlacement,
        anchorAppKitX: CGFloat? = nil,
        maxWidthRatio: Double = 0.82,
        leadingReservedWidth: CGFloat = 0,
        contentWidthOverride: CGFloat? = nil,
        metrics: BarLayoutMetrics = .default
    ) -> BarPanelLayout {
        let contentWidth = contentWidthOverride ?? metrics.contentWidth(forItemCount: itemCount)

        if placement == .leftOfNotch {
            // On a notched MacBook, sit flush inside `auxiliaryTopLeftArea` to the RIGHT of ` AppName`
            // so the Apple logo and active app title stay 100% native and untouched.
            if let leftArea = geometry.appKitLeftOfNotchRect, leftArea.width >= 120 {
                let maxReservable = max(0, leftArea.width - 140)
                let reserved = min(max(0, leadingReservedWidth), maxReservable)
                let frame = CGRect(
                    x: (leftArea.minX + reserved).rounded(),
                    y: leftArea.minY.rounded(),
                    width: max(120, (leftArea.width - reserved).rounded()),
                    height: leftArea.height.rounded()
                )
                let maxScroll = max(0, contentWidth - frame.width)
                return BarPanelLayout(
                    appKitFrame: frame,
                    effectivePlacement: .leftOfNotch,
                    isInlineInMenuBar: true,
                    contentWidth: contentWidth,
                    maxScrollOffset: maxScroll
                )
            }

            // On external displays without a notch, stay flush inline in the top menu bar row
            // to the right of the app title and up to the right status area.
            let screen = geometry.appKitScreenFrame
            let inlineHeight = geometry.menuBarHeight
            let availableLeftWidth = max(metrics.minimumBarWidth, (screen.width - geometry.appKitRightOfNotchRect.width).rounded())
            let maxReservable = max(0, availableLeftWidth - 140)
            let reserved = min(max(0, leadingReservedWidth), maxReservable)
            let frame = CGRect(
                x: (screen.minX + reserved).rounded(),
                y: (screen.maxY - inlineHeight).rounded(),
                width: max(metrics.minimumBarWidth, (availableLeftWidth - reserved).rounded()),
                height: inlineHeight.rounded()
            )
            let maxScroll = max(0, contentWidth - frame.width)
            return BarPanelLayout(
                appKitFrame: frame,
                effectivePlacement: .leftOfNotch,
                isInlineInMenuBar: true,
                contentWidth: contentWidth,
                maxScrollOffset: maxScroll
            )
        }

        // Optional floating mode below the menu bar.
        let screen = geometry.appKitScreenFrame
        let clampedRatio = CGFloat(BarGlideSettings.clampedWidthRatio(maxWidthRatio))
        let maxAvailableWidth = max(
            metrics.minimumBarWidth,
            min(screen.width - metrics.screenEdgeMargin * 2, screen.width * clampedRatio)
        )
        let desiredWidth = max(metrics.minimumBarWidth, contentWidth)
        let width = min(desiredWidth, maxAvailableWidth)
        let height = metrics.defaultPanelHeight

        let preferredCenterX: CGFloat
        if let anchor = anchorAppKitX {
            preferredCenterX = anchor
        } else if geometry.hasNotch {
            preferredCenterX = geometry.appKitRightOfNotchRect.minX
        } else {
            preferredCenterX = screen.midX
        }

        let minX = screen.minX + metrics.screenEdgeMargin
        let maxX = screen.maxX - metrics.screenEdgeMargin - width
        let unclampedX = preferredCenterX - width * 0.5
        let originX = max(minX, min(unclampedX, maxX))

        let menuBarBottomY = screen.maxY - geometry.menuBarHeight
        let originY = max(
            screen.minY + metrics.screenEdgeMargin,
            menuBarBottomY - metrics.verticalGapBelowMenuBar - height
        )

        let frame = CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: width.rounded(),
            height: height.rounded()
        )
        let maxScroll = max(0, contentWidth - frame.width)

        return BarPanelLayout(
            appKitFrame: frame,
            effectivePlacement: .belowMenuBar,
            isInlineInMenuBar: false,
            contentWidth: contentWidth,
            maxScrollOffset: maxScroll
        )
    }
}
