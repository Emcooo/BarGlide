import CoreGraphics
import Foundation

/// Where the floating horizontal scroll bar appears on screen.
public enum BarPlacement: String, Codable, CaseIterable, Hashable, Sendable {
    /// Directly below the macOS menu bar as a floating glass capsule (works on notched and external displays).
    case belowMenuBar
    /// Inline inside the top-left menu bar strip (`auxiliaryTopLeftArea`) on notched displays; falls back to `belowMenuBar` on external displays.
    case leftOfNotch

    public var localizedTitle: String {
        switch self {
        case .belowMenuBar:
            return "Unter der Menüleiste"
        case .leftOfNotch:
            return "Links neben der Notch"
        }
    }
}

/// Which items are displayed inside BarGlide's scrollable bar.
public enum BarFilterMode: String, Codable, CaseIterable, Hashable, Sendable {
    /// Only show items that are overflowed, left of the notch, or not pinned right of the notch.
    case hiddenAndOverflowOnly
    /// Show all discovered menu bar items in the scrollable bar.
    case allItems

    public var localizedTitle: String {
        switch self {
        case .hiddenAndOverflowOnly:
            return "Nur verborgene & übrige Icons"
        case .allItems:
            return "Alle Menüleisten-Icons"
        }
    }
}

/// Persistent user configuration for BarGlide.
public struct BarGlideSettings: Codable, Equatable, Sendable {
    /// Enables opening and gliding the bar by scrolling directly in the top menu bar zone.
    public var enableMenuBarScrollTrigger: Bool
    /// Placement of the scrollable bar relative to the menu bar and notch.
    public var barPlacement: BarPlacement
    /// Filter determining whether only hidden/overflow items or all status items appear in the strip.
    public var filterMode: BarFilterMode
    /// Maps vertical mouse wheel movement (up/down) to horizontal scrolling (left/right).
    public var mapVerticalWheelToHorizontal: Bool
    /// Inverts horizontal scroll direction for discrete mouse wheel ticks.
    public var invertMouseWheelDirection: Bool
    /// Sensitivity multiplier for mouse wheel and trackpad scrolling (0.5 ... 2.5).
    public var scrollSensitivity: Double
    /// Automatically closes the scrollable bar after clicking an icon to open its menu.
    public var autoCloseAfterClick: Bool
    /// Shows app name tooltip on hover over an icon tile.
    public var showHoverTooltips: Bool
    /// User-pinned item IDs (kept right of the notch as priority icons).
    public var pinnedItemIDs: [String]
    /// Preferred horizontal padding & max width cap for the floating strip.
    public var maxBarWidthRatio: Double

    public init(
        enableMenuBarScrollTrigger: Bool = true,
        barPlacement: BarPlacement = .belowMenuBar,
        filterMode: BarFilterMode = .hiddenAndOverflowOnly,
        mapVerticalWheelToHorizontal: Bool = true,
        invertMouseWheelDirection: Bool = false,
        scrollSensitivity: Double = 1.0,
        autoCloseAfterClick: Bool = true,
        showHoverTooltips: Bool = true,
        pinnedItemIDs: [String] = [],
        maxBarWidthRatio: Double = 0.82
    ) {
        self.enableMenuBarScrollTrigger = enableMenuBarScrollTrigger
        self.barPlacement = barPlacement
        self.filterMode = filterMode
        self.mapVerticalWheelToHorizontal = mapVerticalWheelToHorizontal
        self.invertMouseWheelDirection = invertMouseWheelDirection
        self.scrollSensitivity = Self.clampedSensitivity(scrollSensitivity)
        self.autoCloseAfterClick = autoCloseAfterClick
        self.showHoverTooltips = showHoverTooltips
        self.pinnedItemIDs = pinnedItemIDs
        self.maxBarWidthRatio = Self.clampedWidthRatio(maxBarWidthRatio)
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

    public static let defaultKey = "com.emcooo.barglide.settings.v1"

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
