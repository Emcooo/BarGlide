import CoreGraphics
import Foundation

/// Deduplicates, filters, classifies, and orders raw accessibility items from
/// `com.apple.MenuBarAgent` and per-app `AXExtrasMenuBar` scans.
public enum MenuBarItemClassifier {
    /// Maximum plausible icon width/height on a macOS menu bar row.
    /// Rejects stray app-window controls accidentally reported with giant frames.
    public static let maxPlausibleIconWidth: CGFloat = 300
    public static let maxPlausibleIconHeight: CGFloat = 64

    /// Classifies raw discovered status items into a complete display snapshot.
    public static func classify(
        rawItems: [DiscoveredMenuBarItem],
        geometry: ScreenMenuBarGeometry,
        overflowIndicator: OverflowIndicatorInfo?,
        pinnedIDs: Set<MenuBarItemID>,
        preferredPositions: [String: Double],
        excludedBundleIdentifier: String? = "com.emcooo.barglide",
        excludedPID: Int32? = nil,
        now: Date = Date()
    ) -> DisplayMenuBarSnapshot {
        // 1. Filter out BarGlide's own items, the native overflow indicator, and implausible non-menubar frames.
        let filtered = rawItems.filter { item in
            if let excludedPID, item.ownerPID == excludedPID {
                return false
            }
            if let excludedBundle = excludedBundleIdentifier,
               let bundleID = item.bundleIdentifier,
               bundleID == excludedBundle {
                return false
            }
            if item.axIdentifier == OverflowIndicatorInfo.knownIdentifier {
                return false
            }
            if item.cgFrame != .zero {
                if item.cgFrame.height > maxPlausibleIconHeight || item.cgFrame.width > maxPlausibleIconWidth {
                    return false
                }
            }
            return true
        }

        // 2. Deduplicate overlapping or repeated entries from MenuBarAgent and AXExtrasMenuBar.
        let deduplicated = deduplicate(filtered)

        // 3. Classify placement and preferred position rank.
        let classified = deduplicated.map { item -> ClassifiedMenuBarItem in
            let placement = geometry.classifyPlacement(forCGFrame: item.cgFrame)
            let isPinned = pinnedIDs.contains(item.id)
            let rank = TrailingItemPositionsParser.rank(for: item, in: preferredPositions)
            return ClassifiedMenuBarItem(
                item: item,
                placement: placement,
                isPinnedRightOfNotch: isPinned,
                preferredOrderRank: rank
            )
        }

        // 4. Sort deterministically.
        let sortedAll = sortItems(classified)
        let visibleRight = sortedAll.filter { $0.placement == .visibleRightOfNotch }
        let scrollable = sortedAll.filter { classifiedItem in
            switch classifiedItem.placement {
            case .overflowed, .leftOfNotch:
                return true
            case .visibleRightOfNotch:
                return false
            }
        }

        return DisplayMenuBarSnapshot(
            displayID: geometry.displayID,
            geometry: geometry,
            allItems: sortedAll,
            visibleRightOfNotchItems: visibleRight,
            scrollableItems: scrollable,
            overflowIndicator: overflowIndicator,
            capturedAt: now
        )
    }

    /// Merges duplicates where `MenuBarAgent` and/or an app's `AXExtrasMenuBar` report the same status item.
    public static func deduplicate(_ items: [DiscoveredMenuBarItem]) -> [DiscoveredMenuBarItem] {
        var result: [DiscoveredMenuBarItem] = []

        for candidate in items {
            if let existingIndex = result.firstIndex(where: { matchesSameItem($0, candidate) }) {
                result[existingIndex] = merge(result[existingIndex], candidate)
            } else {
                result.append(candidate)
            }
        }
        return result
    }

    private static func matchesSameItem(_ lhs: DiscoveredMenuBarItem, _ rhs: DiscoveredMenuBarItem) -> Bool {
        if lhs.id == rhs.id {
            return true
        }

        let sameOwner: Bool = {
            if lhs.ownerPID > 0, lhs.ownerPID == rhs.ownerPID {
                return true
            }
            if let lb = lhs.bundleIdentifier, let rb = rhs.bundleIdentifier, !lb.isEmpty, lb == rb {
                return true
            }
            return false
        }()

        // 1. Frame-based match: two entries at the exact same menu bar slot are always the same physical icon.
        let bothHaveValidFrame = lhs.cgFrame.width >= 2 && rhs.cgFrame.width >= 2
        if bothHaveValidFrame {
            let xDiff = abs(lhs.cgFrame.minX - rhs.cgFrame.minX)
            let yDiff = abs(lhs.cgFrame.minY - rhs.cgFrame.minY)
            let widthDiff = abs(lhs.cgFrame.width - rhs.cgFrame.width)

            if xDiff <= 6 && yDiff <= 6 && widthDiff <= 8 {
                let involvesAgentWrapper = lhs.bundleIdentifier == "com.apple.MenuBarAgent"
                    || rhs.bundleIdentifier == "com.apple.MenuBarAgent"
                if sameOwner || involvesAgentWrapper || lhs.discoverySource != rhs.discoverySource {
                    return true
                }
            }
        }

        // 2. Semantic identity match for the same owning app (catches duplicates when one source reports
        //    an off-row/zero frame or different synthetic occurrence suffix).
        if sameOwner {
            let lhsAXID = normalized(lhs.axIdentifier)
            let rhsAXID = normalized(rhs.axIdentifier)
            if let lhsAXID, let rhsAXID, lhsAXID == rhsAXID {
                return true
            }

            let lhsLabel = normalized(lhs.axDescription) ?? normalized(lhs.title)
            let rhsLabel = normalized(rhs.axDescription) ?? normalized(rhs.title)
            if let lhsLabel, let rhsLabel, lhsLabel == rhsLabel {
                // If both have distinct non-overlapping on-row frames, they are genuinely separate icons
                // from the same app (e.g. two Stats monitors). Otherwise collapse duplicates.
                if isOnMenuBarRowFrame(lhs.cgFrame) && isOnMenuBarRowFrame(rhs.cgFrame)
                    && abs(lhs.cgFrame.minX - rhs.cgFrame.minX) > 12 {
                    return false
                }
                return true
            }

            // If one entry came from MenuBarAgent and the other from AXExtrasMenuBar for the same app
            // and at least one lacks an on-row frame or distinct identifier, merge them instead of doubling.
            if lhs.discoverySource != rhs.discoverySource
                && (!(isOnMenuBarRowFrame(lhs.cgFrame) && isOnMenuBarRowFrame(rhs.cgFrame)) || lhsAXID == nil || rhsAXID == nil) {
                return true
            }

            // If both entries are off-row/zero-frame for the same app with no distinguishing identifiers, collapse them.
            if !isOnMenuBarRowFrame(lhs.cgFrame) && !isOnMenuBarRowFrame(rhs.cgFrame)
                && lhsAXID == nil && rhsAXID == nil && lhsLabel == nil && rhsLabel == nil {
                return true
            }
        }

        return false
    }

    private static func isOnMenuBarRowFrame(_ frame: CGRect) -> Bool {
        frame.width >= 2 && frame.height >= 2 && frame.minY >= -12 && frame.maxY <= 80
    }

    private static func merge(_ lhs: DiscoveredMenuBarItem, _ rhs: DiscoveredMenuBarItem) -> DiscoveredMenuBarItem {
        let lhsIsWrapper = lhs.bundleIdentifier == "com.apple.MenuBarAgent" && !lhs.isSystemItem
        let rhsIsWrapper = rhs.bundleIdentifier == "com.apple.MenuBarAgent" && !rhs.isSystemItem

        let primary: DiscoveredMenuBarItem
        let secondary: DiscoveredMenuBarItem
        if lhsIsWrapper && !rhsIsWrapper {
            primary = rhs
            secondary = lhs
        } else if rhsIsWrapper && !lhsIsWrapper {
            primary = lhs
            secondary = rhs
        } else if lhs.discoverySource == .extrasMenuBar && rhs.discoverySource == .menuBarAgent {
            primary = lhs
            secondary = rhs
        } else {
            primary = lhs
            secondary = rhs
        }

        let mergedFrame: CGRect = {
            if isOnMenuBarRowFrame(primary.cgFrame) {
                return primary.cgFrame
            }
            if isOnMenuBarRowFrame(secondary.cgFrame) {
                return secondary.cgFrame
            }
            if primary.cgFrame.width >= 2 && primary.cgFrame.height >= 2 {
                return primary.cgFrame
            }
            return secondary.cgFrame
        }()

        let mergedID = primary.axIdentifier != nil ? primary.id : (secondary.axIdentifier != nil ? secondary.id : primary.id)
        let mergedBundle = primary.bundleIdentifier ?? secondary.bundleIdentifier
        let mergedOwnerName = primary.ownerName.isEmpty ? secondary.ownerName : primary.ownerName
        let mergedTitle = normalized(primary.title) ?? normalized(secondary.title)
        let mergedDescription = normalized(primary.axDescription) ?? normalized(secondary.axDescription)
        let mergedAXIdentifier = normalized(primary.axIdentifier) ?? normalized(secondary.axIdentifier)

        return DiscoveredMenuBarItem(
            id: mergedID,
            ownerPID: primary.ownerPID > 0 ? primary.ownerPID : secondary.ownerPID,
            bundleIdentifier: mergedBundle,
            ownerName: mergedOwnerName,
            title: mergedTitle,
            axDescription: mergedDescription,
            axIdentifier: mergedAXIdentifier,
            cgFrame: mergedFrame,
            isSystemItem: primary.isSystemItem && secondary.isSystemItem,
            supportsPress: primary.supportsPress || secondary.supportsPress,
            supportsShowMenu: primary.supportsShowMenu || secondary.supportsShowMenu,
            discoverySource: .merged
        )
    }

    private static func sortItems(_ items: [ClassifiedMenuBarItem]) -> [ClassifiedMenuBarItem] {
        items.sorted { lhs, rhs in
            let lhsOnRow = lhs.placement != .overflowed
            let rhsOnRow = rhs.placement != .overflowed

            if lhsOnRow && rhsOnRow {
                if abs(lhs.item.cgFrame.minX - rhs.item.cgFrame.minX) > 0.5 {
                    return lhs.item.cgFrame.minX < rhs.item.cgFrame.minX
                }
            } else if lhsOnRow != rhsOnRow {
                return !lhsOnRow
            }

            if let lRank = lhs.preferredOrderRank, let rRank = rhs.preferredOrderRank, abs(lRank - rRank) > 0.001 {
                return lRank > rRank
            }
            if lhs.preferredOrderRank != nil && rhs.preferredOrderRank == nil {
                return true
            }
            if lhs.preferredOrderRank == nil && rhs.preferredOrderRank != nil {
                return false
            }

            let nameOrder = lhs.item.displayName.localizedCaseInsensitiveCompare(rhs.item.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.id.rawValue < rhs.id.rawValue
        }
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
