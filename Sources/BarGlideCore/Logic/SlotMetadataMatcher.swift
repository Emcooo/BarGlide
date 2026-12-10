import CoreGraphics
import Foundation

/// Lightweight target descriptor representing a `MenuBarAgent` slot on the managed display.
public struct SlotTargetDescriptor: Equatable, Sendable {
    public let slotIndex: Int
    public let ownerPID: Int32
    public let slotWidth: CGFloat
    public let hasDetailedMetadata: Bool

    public init(
        slotIndex: Int,
        ownerPID: Int32,
        slotWidth: CGFloat,
        hasDetailedMetadata: Bool
    ) {
        self.slotIndex = slotIndex
        self.ownerPID = ownerPID
        self.slotWidth = slotWidth
        self.hasDetailedMetadata = hasDetailedMetadata
    }
}

/// Donor status-item metadata collected from an active sibling `MenuBarAgent` window
/// or a process's own `AXExtrasMenuBar` hierarchy.
public struct SlotDonorMetadata: Equatable, Sendable {
    public let ownerPID: Int32
    public let slotWidth: CGFloat
    public let axIdentifier: String?
    public let title: String?
    public let axDescription: String?
    public let valueString: String?

    public init(
        ownerPID: Int32,
        slotWidth: CGFloat,
        axIdentifier: String?,
        title: String?,
        axDescription: String?,
        valueString: String?
    ) {
        self.ownerPID = ownerPID
        self.slotWidth = slotWidth
        self.axIdentifier = axIdentifier
        self.title = title
        self.axDescription = axDescription
        self.valueString = valueString
    }
}

/// Matches inactive-display `[AXApplication]` slots (which only expose `ownerPID` and slot frame)
/// against ordered per-PID donor metadata from an active display or `AXExtrasMenuBar`.
public enum SlotMetadataMatcher {
    /// Returns a map of `slotIndex -> SlotDonorMetadata` for target slots lacking detailed metadata.
    public static func match(
        targets: [SlotTargetDescriptor],
        donors: [SlotDonorMetadata],
        widthTolerance: CGFloat = 4.0
    ) -> [Int: SlotDonorMetadata] {
        var targetsByPID: [Int32: [SlotTargetDescriptor]] = [:]
        var pidOrder: [Int32] = []
        for target in targets where target.ownerPID > 0 {
            if targetsByPID[target.ownerPID] == nil {
                pidOrder.append(target.ownerPID)
            }
            targetsByPID[target.ownerPID, default: []].append(target)
        }

        var donorsByPID: [Int32: [SlotDonorMetadata]] = [:]
        for donor in donors where donor.ownerPID > 0 {
            donorsByPID[donor.ownerPID, default: []].append(donor)
        }

        var matched: [Int: SlotDonorMetadata] = [:]

        for pid in pidOrder {
            guard let pidTargets = targetsByPID[pid],
                  pidTargets.contains(where: { !$0.hasDetailedMetadata }),
                  let pidDonors = donorsByPID[pid],
                  !pidDonors.isEmpty else {
                continue
            }

            if pidTargets.count == pidDonors.count {
                for index in pidTargets.indices where !pidTargets[index].hasDetailedMetadata {
                    matched[pidTargets[index].slotIndex] = pidDonors[index]
                }
                continue
            }

            var usedDonorIndices: Set<Int> = []
            // Reserve matching donors for any already-detailed targets so unenriched siblings do not collide.
            for target in pidTargets where target.hasDetailedMetadata {
                if let widthMatch = pidDonors.indices.first(where: { idx in
                    !usedDonorIndices.contains(idx) && abs(pidDonors[idx].slotWidth - target.slotWidth) <= widthTolerance
                }) {
                    usedDonorIndices.insert(widthMatch)
                }
            }

            for target in pidTargets where !target.hasDetailedMetadata {
                let candidateIndex = pidDonors.indices.first(where: { idx in
                    !usedDonorIndices.contains(idx) && abs(pidDonors[idx].slotWidth - target.slotWidth) <= widthTolerance
                }) ?? pidDonors.indices.first(where: { !usedDonorIndices.contains($0) })

                if let candidateIndex {
                    usedDonorIndices.insert(candidateIndex)
                    matched[target.slotIndex] = pidDonors[candidateIndex]
                }
            }
        }

        return matched
    }
}

/// Identifies active third-party status items present on a wider sibling `MenuBarAgent` window
/// that macOS 27 culled from a narrower notched display's `MenuBarAgent` window.
public enum CulledItemMatcher {
    /// Returns the non-system third-party items from `siblingItems` (expected sorted left-to-right)
    /// that are missing from `targetItems`, preserving exact left-to-right sibling order.
    public static func findCulledItems(
        targetItems: [DiscoveredMenuBarItem],
        siblingItems: [DiscoveredMenuBarItem]
    ) -> [DiscoveredMenuBarItem] {
        let thirdPartySiblings = siblingItems.filter { $0.ownerPID > 0 && !$0.isSystemItem }
        guard !thirdPartySiblings.isEmpty else { return [] }

        var targetByPID: [Int32: [DiscoveredMenuBarItem]] = [:]
        for item in targetItems where item.ownerPID > 0 && !item.isSystemItem {
            targetByPID[item.ownerPID, default: []].append(item)
        }

        var siblingIndicesByPID: [Int32: [Int]] = [:]
        for (idx, item) in thirdPartySiblings.enumerated() {
            siblingIndicesByPID[item.ownerPID, default: []].append(idx)
        }

        var culledIndices: Set<Int> = []

        for (pid, siblingIndices) in siblingIndicesByPID {
            let targetForPID = targetByPID[pid] ?? []
            if targetForPID.isEmpty {
                for idx in siblingIndices {
                    culledIndices.insert(idx)
                }
                continue
            }

            let excessCount = siblingIndices.count - targetForPID.count
            guard excessCount > 0 else { continue }

            var remainingTargetIDs: [String] = targetForPID.compactMap { item in
                guard let id = item.axIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                    return nil
                }
                return id
            }

            var unmatchedSiblingIndices: [Int] = []
            for idx in siblingIndices {
                if let sibID = thirdPartySiblings[idx].axIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sibID.isEmpty,
                   let matchPos = remainingTargetIDs.firstIndex(of: sibID) {
                    remainingTargetIDs.remove(at: matchPos)
                } else {
                    unmatchedSiblingIndices.append(idx)
                }
            }

            // macOS 27 culls overflow from the left while preserving rightmost items on narrow displays,
            // so take the leftmost `excessCount` unmatched sibling items.
            for idx in unmatchedSiblingIndices.prefix(excessCount) {
                culledIndices.insert(idx)
            }
        }

        return thirdPartySiblings.enumerated().compactMap { idx, item in
            culledIndices.contains(idx) ? item : nil
        }
    }
}
