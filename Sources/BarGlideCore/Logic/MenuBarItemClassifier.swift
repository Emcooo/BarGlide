import CoreGraphics
import Foundation

/// Deduplicates, filters, classifies, and orders raw accessibility items from
/// `com.apple.MenuBarAgent` and per-app `AXExtrasMenuBar` scans.
public enum MenuBarItemClassifier {
    /// Classifies raw discovered status items into a complete display snapshot.
    ///
    /// - Parameters:
    ///   - rawItems: Combined items from `MenuBarAgent` and per-app `AXExtrasMenuBar`.
    ///   - geometry: Active display geometry (notch & menu bar boundaries).
    ///   - overflowIndicator: Detected native macOS 27 `menu-bar-overflow-indicator`, if present.
    ///   - pinnedIDs: User-selected priority item IDs kept right of the notch.
    ///   - preferredPositions: Parsed `TrailingItemPreferredPositions` map (key -> numeric rank).
    ///   - excludedBundleIdentifier: BarGlide's own bundle ID to exclude from the list.
    ///   - excludedPID: BarGlide's own PID to exclude from the list.
    ///   - now: Timestamp for snapshot creation.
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
        // 1. Filter out BarGlide's own items and the native overflow indicator.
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
            return true
        }

        // 2. Deduplicate overlapping entries from MenuBarAgent and AXExtrasMenuBar.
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

        // 4. Sort deterministically:
        //    - On-row items ordered left-to-right by X position
        //    - Off-row / overflowed items ordered by TrailingItemPreferredPositions rank, then display name
        let sortedAll = sortItems(classified)

        let visibleRight = sortedAll.filter { $0.placement == .visibleRightOfNotch }

        // Scrollable list contains items that are overflowed or left of the notch.
        // User-pinned items that are already visible right of the notch stay out of the hidden strip.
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

    /// Merges duplicates where both `MenuBarAgent` and an app's `AXExtrasMenuBar` report the same status item.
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

        // Frame-based match for same owning process / bundle when one source has a generic identifier
        // (common when MenuBarAgent wraps an app item alongside the app's AXExtrasMenuBar entry).
        let sameOwner: Bool = {
            if lhs.ownerPID > 0, lhs.ownerPID == rhs.ownerPID {
                return true
            }
            if let lb = lhs.bundleIdentifier, let rb = rhs.bundleIdentifier, !lb.isEmpty, lb == rb {
                return true
            }
            return false
        }()

        let bothHaveValidFrame = lhs.cgFrame.width >= 2 && rhs.cgFrame.width >= 2
        if bothHaveValidFrame {
            let xDiff = abs(lhs.cgFrame.minX - rhs.cgFrame.minX)
            let yDiff = abs(lhs.cgFrame.minY - rhs.cgFrame.minY)
            let widthDiff = abs(lhs.cgFrame.width - rhs.cgFrame.width)

            if xDiff <= 4 && yDiff <= 4 && widthDiff <= 6 {
                // If one entry was attributed to MenuBarAgent (wrapper) and the other to the real app,
                // treat them as the same physical icon so the real app metadata wins.
                let involvesAgentWrapper = lhs.bundleIdentifier == "com.apple.MenuBarAgent"
                    || rhs.bundleIdentifier == "com.apple.MenuBarAgent"
                if sameOwner || involvesAgentWrapper {
                    return true
                }
            }
        }

        return false
    }

    private static func merge(_ lhs: DiscoveredMenuBarItem, _ rhs: DiscoveredMenuBarItem) -> DiscoveredMenuBarItem {
        // Prefer real app attribution over MenuBarAgent wrapper, and prefer valid frames + actionable capabilities.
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
            if primary.cgFrame.width >= 2 && primary.cgFrame.height >= 2 {
                return primary.cgFrame
            }
            return secondary.cgFrame
        }()

        let mergedID = primary.axIdentifier != nil ? primary.id : (secondary.axIdentifier != nil ? secondary.id : primary.id)
        let mergedBundle = primary.bundleIdentifier ?? secondary.bundleIdentifier
        let mergedOwnerName = primary.ownerName.isEmpty ? secondary.ownerName : primary.ownerName
        let mergedTitle = nonEmpty(primary.title) ?? nonEmpty(secondary.title)
        let mergedDescription = nonEmpty(primary.axDescription) ?? nonEmpty(secondary.axDescription)
        let mergedAXIdentifier = nonEmpty(primary.axIdentifier) ?? nonEmpty(secondary.axIdentifier)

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
            // On-row items sort spatially left-to-right; off-row items follow preferred position rank then name.
            let lhsOnRow = lhs.placement != .overflowed
            let rhsOnRow = rhs.placement != .overflowed

            if lhsOnRow && rhsOnRow {
                if abs(lhs.item.cgFrame.minX - rhs.item.cgFrame.minX) > 0.5 {
                    return lhs.item.cgFrame.minX < rhs.item.cgFrame.minX
                }
            } else if lhsOnRow != rhsOnRow {
                // Place overflowed items on the left in natural order before right-of-notch items
                return !lhsOnRow
            }

            if let lRank = lhs.preferredOrderRank, let rRank = rhs.preferredOrderRank, abs(lRank - rRank) > 0.001 {
                // Higher preferred position values sit further left in Apple's trailing bar preference model.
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

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
