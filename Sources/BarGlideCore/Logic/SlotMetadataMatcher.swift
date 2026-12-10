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
