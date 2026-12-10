import CoreGraphics
import Foundation

/// Where BarGlide's horizontal scrollable icon strip appears on screen.
public enum BarPlacement: String, Codable, CaseIterable, Hashable, Sendable {
    /// Flush inline inside the macOS menu bar on the left side of the notch (`auxiliaryTopLeftArea`),
    /// seamlessly replacing the clipped overflow strip without creating a second bar below.
    case leftOfNotch
    /// Optional floating glass capsule positioned directly below the macOS menu bar.
    case belowMenuBar

    public var localizedTitle: String {
        switch self {
        case .leftOfNotch:
            return "Inline in der Menüleiste (links neben der Notch)"
        case .belowMenuBar:
            return "Unter der Menüleiste (schwebend)"
        }
    }
}

/// Which items are displayed inside BarGlide's scrollable strip.
public enum BarFilterMode: String, Codable, CaseIterable, Hashable, Sendable {
    /// Only show items that are overflowed or positioned left of the notch.
    case hiddenAndOverflowOnly
    /// Show all discovered menu bar items in the scrollable strip.
    case allItems

    public var localizedTitle: String {
        switch self {
        case .hiddenAndOverflowOnly:
            return "Nur ausgeblendete & linke Icons"
        case .allItems:
            return "Alle Menüleisten-Icons"
        }
    }
}

/// Persistent user configuration for BarGlide.
public struct BarGlideSettings: Codable, Equatable, Sendable {
    /// Automatically enhances Apple's native macOS 27 overflow (`«`) in place on the left of the notch.
    public var attachToNativeOverflow: Bool
    /// Continuously displays overflow icons inside the unused menu bar space to the left of the notch
    /// (without overlapping the active app's menus) and expands full-width on scroll or `<` click.
    public var alwaysShowInFreeLeftSpace: Bool
    /// Enables opening and gliding the strip by scrolling directly in the top menu bar zone.
    public var enableMenuBarScrollTrigger: Bool
    /// Enables click-and-drag horizontal panning directly on the icons in the top bar.
    public var enableClickAndDragPanning: Bool
    /// Placement of the scrollable strip (`leftOfNotch` inline by default).
    public var barPlacement: BarPlacement
    /// Filter determining whether only hidden/overflow items or all status items appear.
    public var filterMode: BarFilterMode
    /// Maps vertical mouse wheel movement (up/down) to horizontal scrolling (left/right).
    public var mapVerticalWheelToHorizontal: Bool
    /// Inverts horizontal scroll direction for discrete mouse wheel ticks.
    public var invertMouseWheelDirection: Bool
    /// Sensitivity multiplier for mouse wheel and trackpad scrolling (0.4 ... 2.5).
    public var scrollSensitivity: Double
    /// Automatically closes the scrollable strip after clicking an icon to open its menu.
    public var autoCloseAfterClick: Bool
    /// Shows app name tooltip on hover over an icon tile.
    public var showHoverTooltips: Bool
    /// Shows a subtle scrollbar indicator at the bottom edge (off by default per user preference).
    public var showScrollIndicator: Bool
    /// Optional BarGlide utility icon in the menu bar for quick Settings access (off by default so no extra icon clutters the bar).
    public var showMenuBarStatusIcon: Bool
    /// User-pinned item IDs (kept right of the notch as priority icons).
    public var pinnedItemIDs: [String]
    /// Preferred horizontal max width ratio when using `.belowMenuBar` floating mode.
    public var maxBarWidthRatio: Double

    public init(
        attachToNativeOverflow: Bool = true,
        alwaysShowInFreeLeftSpace: Bool = false,
        enableMenuBarScrollTrigger: Bool = true,
        enableClickAndDragPanning: Bool = true,
        barPlacement: BarPlacement = .leftOfNotch,
        filterMode: BarFilterMode = .hiddenAndOverflowOnly,
        mapVerticalWheelToHorizontal: Bool = true,
        invertMouseWheelDirection: Bool = false,
        scrollSensitivity: Double = 1.0,
        autoCloseAfterClick: Bool = false,
        showHoverTooltips: Bool = true,
        showScrollIndicator: Bool = false,
        showMenuBarStatusIcon: Bool = false,
        pinnedItemIDs: [String] = [],
        maxBarWidthRatio: Double = 0.82
    ) {
        self.attachToNativeOverflow = attachToNativeOverflow
        self.alwaysShowInFreeLeftSpace = alwaysShowInFreeLeftSpace
        self.enableMenuBarScrollTrigger = enableMenuBarScrollTrigger
        self.enableClickAndDragPanning = enableClickAndDragPanning
        self.barPlacement = barPlacement
        self.filterMode = filterMode
        self.mapVerticalWheelToHorizontal = mapVerticalWheelToHorizontal
        self.invertMouseWheelDirection = invertMouseWheelDirection
        self.scrollSensitivity = Self.clampedSensitivity(scrollSensitivity)
        self.autoCloseAfterClick = autoCloseAfterClick
        self.showHoverTooltips = showHoverTooltips
        self.showScrollIndicator = showScrollIndicator
        self.showMenuBarStatusIcon = showMenuBarStatusIcon
        self.pinnedItemIDs = pinnedItemIDs
        self.maxBarWidthRatio = Self.clampedWidthRatio(maxBarWidthRatio)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.attachToNativeOverflow = try container.decodeIfPresent(Bool.self, forKey: .attachToNativeOverflow) ?? true
        self.alwaysShowInFreeLeftSpace = try container.decodeIfPresent(Bool.self, forKey: .alwaysShowInFreeLeftSpace) ?? false
        self.enableMenuBarScrollTrigger = try container.decodeIfPresent(Bool.self, forKey: .enableMenuBarScrollTrigger) ?? true
        self.enableClickAndDragPanning = try container.decodeIfPresent(Bool.self, forKey: .enableClickAndDragPanning) ?? true
        self.barPlacement = try container.decodeIfPresent(BarPlacement.self, forKey: .barPlacement) ?? .leftOfNotch
        self.filterMode = try container.decodeIfPresent(BarFilterMode.self, forKey: .filterMode) ?? .hiddenAndOverflowOnly
        self.mapVerticalWheelToHorizontal = try container.decodeIfPresent(Bool.self, forKey: .mapVerticalWheelToHorizontal) ?? true
        self.invertMouseWheelDirection = try container.decodeIfPresent(Bool.self, forKey: .invertMouseWheelDirection) ?? false
        let rawSensitivity = try container.decodeIfPresent(Double.self, forKey: .scrollSensitivity) ?? 1.0
        self.scrollSensitivity = Self.clampedSensitivity(rawSensitivity)
        self.autoCloseAfterClick = try container.decodeIfPresent(Bool.self, forKey: .autoCloseAfterClick) ?? false
        self.showHoverTooltips = try container.decodeIfPresent(Bool.self, forKey: .showHoverTooltips) ?? true
        self.showScrollIndicator = try container.decodeIfPresent(Bool.self, forKey: .showScrollIndicator) ?? false
        self.showMenuBarStatusIcon = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarStatusIcon) ?? false
        self.pinnedItemIDs = try container.decodeIfPresent([String].self, forKey: .pinnedItemIDs) ?? []
        let rawRatio = try container.decodeIfPresent(Double.self, forKey: .maxBarWidthRatio) ?? 0.82
        self.maxBarWidthRatio = Self.clampedWidthRatio(rawRatio)
    }

    public static func clampedSensitivity(_ value: Double) -> Double {
        min(max(value, 0.4), 2.5)
    }

    public static func clampedWidthRatio(_ value: Double) -> Double {
        min(max(value, 0.35), 0.96)
    }

    public var pinnedIDSet: Set<MenuBarItemID> {
        Set(pinnedItemIDs.map(MenuBarItemID.init(rawValue:)))
    }

    public mutating func togglePinned(_ id: MenuBarItemID) {
        if let index = pinnedItemIDs.firstIndex(of: id.rawValue) {
            pinnedItemIDs.remove(at: index)
        } else {
            pinnedItemIDs.append(id.rawValue)
        }
    }
}

/// Persists `BarGlideSettings` into an injectable `UserDefaults` instance.
public final class SettingsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    // Bumped key so users upgrading receive clean collapsed-by-default Apple menu bar behavior
    // and keep the scrolled strip open when clicking icons.
    public static let defaultKey = "com.emcooo.barglide.settings.v4"

    public init(defaults: UserDefaults = .standard, storageKey: String = SettingsStore.defaultKey) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    public func load() -> BarGlideSettings {
        lock.lock()
        defer { lock.unlock() }

        guard let data = defaults.data(forKey: storageKey) else {
            return BarGlideSettings()
        }
        do {
            var decoded = try JSONDecoder().decode(BarGlideSettings.self, from: data)
            decoded.scrollSensitivity = BarGlideSettings.clampedSensitivity(decoded.scrollSensitivity)
            decoded.maxBarWidthRatio = BarGlideSettings.clampedWidthRatio(decoded.maxBarWidthRatio)
            return decoded
        } catch {
            return BarGlideSettings()
        }
    }

    public func save(_ settings: BarGlideSettings) {
        lock.lock()
        defer { lock.unlock() }

        var sanitized = settings
        sanitized.scrollSensitivity = BarGlideSettings.clampedSensitivity(settings.scrollSensitivity)
        sanitized.maxBarWidthRatio = BarGlideSettings.clampedWidthRatio(settings.maxBarWidthRatio)

        if let data = try? JSONEncoder().encode(sanitized) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
