import CoreGraphics
import Foundation

/// Stable identity for a menu bar status item across scans and menu bar reflows.
public struct MenuBarItemID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(
        bundleIdentifier: String?,
        ownerName: String,
        axIdentifier: String?,
        title: String?,
        occurrenceIndex: Int = 0
    ) {
        let ownerKey = (bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? ownerName.trimmingCharacters(in: .whitespacesAndNewlines)

        let itemKey: String
        if let axID = axIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !axID.isEmpty {
            itemKey = "id:\(axID)"
        } else if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanTitle.isEmpty {
            itemKey = "title:\(cleanTitle)"
        } else {
            itemKey = "slot:\(occurrenceIndex)"
        }

        if occurrenceIndex > 0 {
            self.rawValue = "\(ownerKey)::\(itemKey)#\(occurrenceIndex)"
        } else {
            self.rawValue = "\(ownerKey)::\(itemKey)"
        }
    }

    public var description: String { rawValue }
}

/// Source from which a status item was discovered on macOS 27.
public enum MenuBarDiscoverySource: String, Codable, Hashable, Sendable {
    /// Discovered directly inside `com.apple.MenuBarAgent`'s accessibility hierarchy.
    case menuBarAgent
    /// Discovered via an application's `AXExtrasMenuBar` attribute.
    case extrasMenuBar
    /// Merged from both `MenuBarAgent` and `AXExtrasMenuBar`.
    case merged
}

/// Geometric placement of a status item relative to the notch and visible bar area.
public enum MenuBarItemPlacement: String, Codable, Hashable, Sendable {
    /// Visible in the primary right-of-notch strip (or right half on non-notched displays).
    case visibleRightOfNotch
    /// Visible on-row, but positioned inside or left of the notch (typically during native overflow expansion).
    case leftOfNotch
    /// Parked off-row or collapsed behind macOS 27's native overflow indicator (`«`).
    case overflowed
}

/// Raw accessibility record collected prior to classification and deduplication.
public struct DiscoveredMenuBarItem: Hashable, Sendable {
    public let id: MenuBarItemID
    public let ownerPID: Int32
    public let bundleIdentifier: String?
    public let ownerName: String
    public let title: String?
    public let axDescription: String?
    public let axIdentifier: String?
    /// Frame in global CoreGraphics coordinates (top-left origin of primary display), or `.zero` if off-row/unavailable.
    public let cgFrame: CGRect
    public let isSystemItem: Bool
    public let supportsPress: Bool
    public let supportsShowMenu: Bool
    public let discoverySource: MenuBarDiscoverySource
    /// Direct child slot index inside `com.apple.MenuBarAgent`'s menu bar `AXWindow`, when discovered there.
    public let agentSlotIndex: Int?
    /// When an item was culled from a narrow display's `MenuBarAgent` window and supplemented from a wider
    /// sibling display, stores its live on-screen CoreGraphics frame on that sibling display.
    public let donorOnScreenCGFrame: CGRect?

    public init(
        id: MenuBarItemID,
        ownerPID: Int32,
        bundleIdentifier: String?,
        ownerName: String,
        title: String?,
        axDescription: String?,
        axIdentifier: String?,
        cgFrame: CGRect,
        isSystemItem: Bool,
        supportsPress: Bool,
        supportsShowMenu: Bool,
        discoverySource: MenuBarDiscoverySource,
        agentSlotIndex: Int? = nil,
        donorOnScreenCGFrame: CGRect? = nil
    ) {
        self.id = id
        self.ownerPID = ownerPID
        self.bundleIdentifier = bundleIdentifier
        self.ownerName = ownerName
        self.title = title
        self.axDescription = axDescription
        self.axIdentifier = axIdentifier
        self.cgFrame = cgFrame
        self.isSystemItem = isSystemItem
        self.supportsPress = supportsPress
        self.supportsShowMenu = supportsShowMenu
        self.discoverySource = discoverySource
        self.agentSlotIndex = agentSlotIndex
        self.donorOnScreenCGFrame = donorOnScreenCGFrame
    }

    /// Human-readable label shown in hover tooltips and Settings.
    public var displayName: String {
        if let mapped = SystemItemSymbolMapper.localizedName(forIdentifier: axIdentifier) {
            return mapped
        }
        let candidates: [String?] = [axDescription, title, ownerName]
        for candidate in candidates {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty,
               !Self.isPlaceholderName(value) {
                return value
            }
        }
        return ownerName.isEmpty ? "Menüleisten-Icon" : ownerName
    }

    /// Preferred key matching `com.apple.MenuBarAgent` / `com.apple.MenuBar` `TrailingItemPreferredPositions`.
    public var preferredPositionKeys: [String] {
        var keys: [String] = []
        if let axID = axIdentifier, !axID.isEmpty {
            keys.append("module:\(axID)")
            if let bundleID = bundleIdentifier, !bundleID.isEmpty {
                keys.append("status:\(bundleID)::\(axID)")
            }
            if !ownerName.isEmpty {
                keys.append("status:\(ownerName)::\(axID)")
            }
        }
        if let bundleID = bundleIdentifier, !bundleID.isEmpty {
            keys.append("status:\(bundleID)::Item-0")
            keys.append(bundleID)
        }
        if !ownerName.isEmpty {
            keys.append("status:\(ownerName)::Item-0")
        }
        return keys
    }

    private static func isPlaceholderName(_ value: String) -> Bool {
        if value.hasPrefix("Item-") && Int(value.dropFirst(5)) != nil {
            return true
        }
        return UUID(uuidString: value) != nil
    }
}

/// Information about macOS 27's native `menu-bar-overflow-indicator` (`«` / `»`) button.
public struct OverflowIndicatorInfo: Hashable, Sendable {
    public static let collapsedIdentifier = "menu-bar-overflow-indicator"
    public static let expandedIdentifier = "menu-bar-overflow-indicator-expanded"
    public static let knownIdentifier = collapsedIdentifier

    public let cgFrame: CGRect
    public let axDescription: String?
    public let isExpanded: Bool

    public init(cgFrame: CGRect, axDescription: String?, isExpanded: Bool) {
        self.cgFrame = cgFrame
        self.axDescription = axDescription
        self.isExpanded = isExpanded
    }

    public static func isOverflowIdentifier(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier == collapsedIdentifier || identifier == expandedIdentifier
    }

    public static func inferExpanded(identifier: String?, description: String?) -> Bool {
        if identifier == expandedIdentifier {
            return true
        }
        return inferExpanded(fromDescription: description)
    }

    public static func inferExpanded(fromDescription description: String?) -> Bool {
        guard let lower = description?.lowercased() else { return false }
        if lower.contains("show") || lower.contains("einblenden") || lower.contains("anzeigen") {
            return false
        }
        return lower.contains("hide")
            || lower.contains("ausblenden")
            || lower.contains("verbergen")
            || lower.contains("schließen")
            || lower.contains("collapse")
            || lower.contains("einklappen")
            || lower.contains("»")
    }
}

/// Classified status item ready for rendering in BarGlide's scrollable bar or Settings.
public struct ClassifiedMenuBarItem: Hashable, Identifiable, Sendable {
    public let item: DiscoveredMenuBarItem
    public let placement: MenuBarItemPlacement
    public let isPinnedRightOfNotch: Bool
    public let preferredOrderRank: Double?

    public var id: MenuBarItemID { item.id }

    public init(
        item: DiscoveredMenuBarItem,
        placement: MenuBarItemPlacement,
        isPinnedRightOfNotch: Bool,
        preferredOrderRank: Double?
    ) {
        self.item = item
        self.placement = placement
        self.isPinnedRightOfNotch = isPinnedRightOfNotch
        self.preferredOrderRank = preferredOrderRank
    }

    /// Whether the item currently sits on-screen inside the menu bar strip and can be cropped from `MenuBarAgent`.
    public var isCapturableOnBar: Bool {
        placement != .overflowed && item.cgFrame.width >= 2 && item.cgFrame.height >= 2
    }
}

/// Complete classified snapshot for a specific display.
public struct DisplayMenuBarSnapshot: Equatable, Sendable {
    public let displayID: UInt32
    public let geometry: ScreenMenuBarGeometry
    public let allItems: [ClassifiedMenuBarItem]
    public let visibleRightOfNotchItems: [ClassifiedMenuBarItem]
    public let scrollableItems: [ClassifiedMenuBarItem]
    public let overflowIndicator: OverflowIndicatorInfo?
    public let capturedAt: Date

    public init(
        displayID: UInt32,
        geometry: ScreenMenuBarGeometry,
        allItems: [ClassifiedMenuBarItem],
        visibleRightOfNotchItems: [ClassifiedMenuBarItem],
        scrollableItems: [ClassifiedMenuBarItem],
        overflowIndicator: OverflowIndicatorInfo?,
        capturedAt: Date = Date()
    ) {
        self.displayID = displayID
        self.geometry = geometry
        self.allItems = allItems
        self.visibleRightOfNotchItems = visibleRightOfNotchItems
        self.scrollableItems = scrollableItems
        self.overflowIndicator = overflowIndicator
        self.capturedAt = capturedAt
    }

    /// Items shown inside the scrollable bar according to the selected filter mode.
    public func itemsForBar(filterMode: BarFilterMode) -> [ClassifiedMenuBarItem] {
        switch filterMode {
        case .hiddenAndOverflowOnly:
            return scrollableItems
        case .allItems:
            return allItems
        }
    }
}
