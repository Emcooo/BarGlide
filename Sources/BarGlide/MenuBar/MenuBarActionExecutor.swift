import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog

/// Snapshot of an `AXMenuItem` harvested from a menu opened on a sibling display
/// so BarGlide can present a native `NSMenu` directly underneath the clicked tile
/// on the MacBook display while keeping BarGlide open at its scrolled position.
struct MirroredMenuItem: Sendable {
    let title: String
    let isSeparator: Bool
    let isEnabled: Bool
    let isChecked: Bool
    let axElement: UncheckedAXElement?
    let indexPath: [Int]
    let children: [MirroredMenuItem]
}

/// Result of attempting to open a menu bar item from BarGlide's scrollable strip.
enum MenuBarActionOutcome: Sendable {
    case openedViaAXPress
    case openedViaAXShowMenu
    case openedViaSyntheticClick
    case openedMirroredMenu([MirroredMenuItem], donorCGFrame: CGRect?, reopenHandle: UncheckedAXElement?)
    case failedMissingPermission
    case failedUnavailable
}

/// Triggers native menus of status items clicked inside BarGlide.
/// Prefers non-intrusive Accessibility (`AXPress` / `AXShowMenu`), re-resolves stale
/// macOS 27 `AXUIElement` handles on demand, keeps BarGlide open by temporarily
/// toggling click-through for on-display synthetic clicks, relocates newly opened
/// popovers onto the target display directly beneath the clicked tile, and mirrors
/// off-screen `NSMenu`s natively beneath the clicked tile on the target display.
final class MenuBarActionExecutor: Sendable {
    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarActionExecutor")
    private let axService: MenuBarAXService

    init(axService: MenuBarAXService) {
        self.axService = axService
    }

    /// Triggers the primary menu/action of a status item on its target display.
    func triggerPrimaryAction(
        for classifiedItem: ClassifiedMenuBarItem,
        cachedHandle: UncheckedAXElement?,
        slotFallbackHandle: UncheckedAXElement? = nil,
        overflowIndicator: OverflowIndicatorInfo?,
        overflowElement: UncheckedAXElement? = nil,
        targetDisplayCGFrame: CGRect? = nil,
        anchorTileCGFrame: CGRect? = nil,
        setPanelClickThrough: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        let ownerPID = classifiedItem.item.ownerPID
        let isSystemItem = classifiedItem.item.isSystemItem
        let existingWindowIDs = snapshotOnScreenWindowIDs(for: ownerPID)

        // 1. Try cached AX handle first (lowest latency) ONLY when it is a materialized direct control
        //    (`AXButton` / `AXMenuBarItem` or system item).
        if let cachedHandle, isDirectStatusControl(cachedHandle.raw, isSystemItem: isSystemItem) {
            let pressStatus = performAXActionStatus(cachedHandle.raw, action: AXConst.pressAction as CFString)
            if pressStatus == .success || pressStatus == .cannotComplete {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: classifiedItem.item.donorOnScreenCGFrame,
                    triggeredElement: cachedHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                if pressStatus == .success {
                    return .openedViaAXPress
                }
            }
            if performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: classifiedItem.item.donorOnScreenCGFrame,
                    triggeredElement: cachedHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaAXShowMenu
            }
        }

        // 1b. Try MenuBarAgent's outer slot AXGroup handle for system items before doing a full rescan.
        if isSystemItem, let slotFallbackHandle {
            if performAXAction(slotFallbackHandle.raw, action: AXConst.pressAction as CFString) {
                _ = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: nil,
                    triggeredElement: slotFallbackHandle,
                    existingWindowIDs: existingWindowIDs
                )
                return .openedViaAXPress
            }
            if performAXAction(slotFallbackHandle.raw, action: AXConst.showMenuAction as CFString) {
                _ = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: nil,
                    triggeredElement: slotFallbackHandle,
                    existingWindowIDs: existingWindowIDs
                )
                return .openedViaAXShowMenu
            }
        }

        // 2. Refresh AX handles strictly on `targetDisplayCGFrame` so multi-monitor setups never target the wrong screen.
        let freshScan = await axService.scan(targetDisplayCGFrame: targetDisplayCGFrame)
        let freshMatch = resolveMatchedItem(in: freshScan, for: classifiedItem)
        let freshHandle = freshMatch.flatMap { freshScan.elementHandles[$0.id] }
        let freshFallback = freshMatch.flatMap { freshScan.slotFallbackHandles[$0.id] }

        if let freshHandle, isDirectStatusControl(freshHandle.raw, isSystemItem: isSystemItem) {
            let pressStatus = performAXActionStatus(freshHandle.raw, action: AXConst.pressAction as CFString)
            if pressStatus == .success || pressStatus == .cannotComplete {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame,
                    triggeredElement: freshHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                if pressStatus == .success {
                    return .openedViaAXPress
                }
            }
            if performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame,
                    triggeredElement: freshHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaAXShowMenu
            }
        }
        if isSystemItem, let freshFallback {
            if performAXAction(freshFallback.raw, action: AXConst.pressAction as CFString) {
                _ = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: nil,
                    triggeredElement: freshFallback,
                    existingWindowIDs: existingWindowIDs
                )
                return .openedViaAXPress
            }
        }

        let donorFrame = freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame
        let isCulledFromTargetDisplay = (donorFrame != nil) || ((classifiedItem.item.agentSlotIndex ?? 0) < 0)

        // 2b. For items culled from this narrow display by MenuBarAgent (supplemented from a wider sibling display):
        //     trigger via AX or sibling donor click, then immediately relocate any opened popover window onto
        //     `targetDisplayCGFrame` under `anchorTileCGFrame`, or mirror any off-screen `AXMenu` natively onto `targetDisplayCGFrame`.
        if isCulledFromTargetDisplay {
            let pidOccurrence = occurrenceIndexWithinPID(for: classifiedItem.item, in: freshScan.rawItems)
            if let appExtrasHandle = await axService.findAppExtrasActionableElement(
                ownerPID: ownerPID,
                axIdentifier: classifiedItem.item.axIdentifier,
                occurrenceInPID: pidOccurrence
            ) {
                let pressStatus = performAXActionStatus(appExtrasHandle.raw, action: AXConst.pressAction as CFString)
                if pressStatus == .success || pressStatus == .cannotComplete {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: donorFrame,
                        triggeredElement: appExtrasHandle,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    if pressStatus == .success {
                        return .openedViaAXPress
                    }
                }

                let showStatus = performAXActionStatus(appExtrasHandle.raw, action: AXConst.showMenuAction as CFString)
                if showStatus == .success || showStatus == .cannotComplete {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: donorFrame,
                        triggeredElement: appExtrasHandle,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    if showStatus == .success {
                        return .openedViaAXShowMenu
                    }
                }
            }

            if let donorFrame, donorFrame.width >= 4, donorFrame.height >= 4, donorFrame.height <= 64 {
                let center = CGPoint(x: donorFrame.midX, y: donorFrame.midY)
                if await postRestoringClick(
                    at: center,
                    button: .left,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    setPanelClickThrough: setPanelClickThrough
                ) {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: donorFrame,
                        triggeredElement: nil,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    return .openedViaSyntheticClick
                }
            }

            if let outerHandle = freshHandle ?? cachedHandle ?? slotFallbackHandle {
                if performAXAction(outerHandle.raw, action: AXConst.pressAction as CFString) {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: donorFrame,
                        triggeredElement: outerHandle,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    return .openedViaAXPress
                }
                if performAXAction(outerHandle.raw, action: AXConst.showMenuAction as CFString) {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: donorFrame,
                        triggeredElement: outerHandle,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    return .openedViaAXShowMenu
                }
            }

            logger.warning("Could not open culled menu bar item \(classifiedItem.item.displayName, privacy: .public)")
            return .failedUnavailable
        }

        // 3. Only send a cursor-restoring synthetic click when the item is genuinely visible on-row
        //    (NEVER click a collapsed parked frame sitting behind `<`!).
        let freshOverflow = freshScan.overflowIndicator ?? overflowIndicator
        let freshFrame = freshMatch?.cgFrame ?? classifiedItem.item.cgFrame
        let isParkedBehindOverflow = (freshOverflow?.isExpanded == false)
            && (freshOverflow.map { freshFrame.maxX > $0.cgFrame.minX + 2 && freshFrame.minX < $0.cgFrame.maxX + 3 } ?? false)

        if classifiedItem.placement != .overflowed && !isParkedBehindOverflow && isClickableOnScreenFrame(freshFrame, displayCGFrame: targetDisplayCGFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(
                at: center,
                button: .left,
                targetDisplayCGFrame: targetDisplayCGFrame,
                setPanelClickThrough: setPanelClickThrough
            ) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: nil,
                    triggeredElement: nil,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaSyntheticClick
            }
        }

        // 4. For overflow-collapsed items whose direct AXPress was unavailable (including inactive secondary displays):
        //    expand the native `«` indicator directly via AXPress (zero cursor jump!), then press or click on-row
        //    on `targetDisplayCGFrame` with BarGlide temporarily click-through so BarGlide remains visibly open.
        if let overflow = freshOverflow, !overflow.isExpanded {
            let liveOverflowElement = freshScan.overflowElement ?? overflowElement
            let expandedNative: Bool
            if let liveOverflowElement, performAXAction(liveOverflowElement.raw, action: AXConst.pressAction as CFString) {
                expandedNative = true
            } else if isClickableOnScreenFrame(overflow.cgFrame, displayCGFrame: targetDisplayCGFrame) {
                let overflowCenter = CGPoint(x: overflow.cgFrame.midX, y: overflow.cgFrame.midY)
                expandedNative = await postRestoringClick(
                    at: overflowCenter,
                    button: .left,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    setPanelClickThrough: setPanelClickThrough
                )
            } else {
                expandedNative = false
            }

            if expandedNative {
                try? await Task.sleep(for: .milliseconds(150))
                let expandedScan = await axService.scan(targetDisplayCGFrame: targetDisplayCGFrame)
                let expandedMatch = resolveMatchedItem(in: expandedScan, for: classifiedItem)
                let expandedHandle = expandedMatch.flatMap { expandedScan.elementHandles[$0.id] }
                let expandedFallback = expandedMatch.flatMap { expandedScan.slotFallbackHandles[$0.id] }

                if let expandedHandle, isDirectStatusControl(expandedHandle.raw, isSystemItem: isSystemItem) {
                    let pressStatus = performAXActionStatus(expandedHandle.raw, action: AXConst.pressAction as CFString)
                    if pressStatus == .success || pressStatus == .cannotComplete {
                        if let adapted = await postOpenAdaptToTargetDisplay(
                            ownerPID: ownerPID,
                            anchorTileCGFrame: anchorTileCGFrame,
                            targetDisplayCGFrame: targetDisplayCGFrame,
                            donorCGFrame: nil,
                            triggeredElement: expandedHandle,
                            existingWindowIDs: existingWindowIDs
                        ) {
                            return adapted
                        }
                        if pressStatus == .success {
                            return .openedViaAXPress
                        }
                    }
                    if performAXAction(expandedHandle.raw, action: AXConst.showMenuAction as CFString) {
                        if let adapted = await postOpenAdaptToTargetDisplay(
                            ownerPID: ownerPID,
                            anchorTileCGFrame: anchorTileCGFrame,
                            targetDisplayCGFrame: targetDisplayCGFrame,
                            donorCGFrame: nil,
                            triggeredElement: expandedHandle,
                            existingWindowIDs: existingWindowIDs
                        ) {
                            return adapted
                        }
                        return .openedViaAXShowMenu
                    }
                }
                if let expandedItem = expandedMatch,
                   isClickableOnScreenFrame(expandedItem.cgFrame, displayCGFrame: targetDisplayCGFrame),
                   expandedItem.cgFrame.minX < (overflow.cgFrame.minX - 24) {
                    let center = CGPoint(x: expandedItem.cgFrame.midX, y: expandedItem.cgFrame.midY)
                    if await postRestoringClick(
                        at: center,
                        button: .left,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        setPanelClickThrough: setPanelClickThrough
                    ) {
                        if let adapted = await postOpenAdaptToTargetDisplay(
                            ownerPID: ownerPID,
                            anchorTileCGFrame: anchorTileCGFrame,
                            targetDisplayCGFrame: targetDisplayCGFrame,
                            donorCGFrame: nil,
                            triggeredElement: nil,
                            existingWindowIDs: existingWindowIDs
                        ) {
                            return adapted
                        }
                        return .openedViaSyntheticClick
                    }
                }
                if let expandedHandle, performAXAction(expandedHandle.raw, action: AXConst.pressAction as CFString) {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: nil,
                        triggeredElement: expandedHandle,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    return .openedViaAXPress
                }
                if let expandedFallback, performAXAction(expandedFallback.raw, action: AXConst.pressAction as CFString) {
                    if let adapted = await postOpenAdaptToTargetDisplay(
                        ownerPID: ownerPID,
                        anchorTileCGFrame: anchorTileCGFrame,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        donorCGFrame: nil,
                        triggeredElement: expandedFallback,
                        existingWindowIDs: existingWindowIDs
                    ) {
                        return adapted
                    }
                    return .openedViaAXPress
                }
            }
        }

        // 5. Deep fallback for deeply-clipped items or unmaterialized secondary-display slots:
        //    try the owning application's own `AXExtrasMenuBar` control and adapt any off-screen menu/popover.
        let pidOccurrence = occurrenceIndexWithinPID(for: classifiedItem.item, in: freshScan.rawItems)
        if let appExtrasHandle = await axService.findAppExtrasActionableElement(
            ownerPID: ownerPID,
            axIdentifier: classifiedItem.item.axIdentifier,
            occurrenceInPID: pidOccurrence
        ) {
            let pressStatus = performAXActionStatus(appExtrasHandle.raw, action: AXConst.pressAction as CFString)
            if pressStatus == .success || pressStatus == .cannotComplete {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: donorFrame,
                    triggeredElement: appExtrasHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                if pressStatus == .success {
                    return .openedViaAXPress
                }
            }
            if performAXAction(appExtrasHandle.raw, action: AXConst.showMenuAction as CFString) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: donorFrame,
                    triggeredElement: appExtrasHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaAXShowMenu
            }
        }

        if let outerHandle = freshHandle ?? cachedHandle ?? slotFallbackHandle {
            if performAXAction(outerHandle.raw, action: AXConst.pressAction as CFString) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: donorFrame,
                    triggeredElement: outerHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaAXPress
            }
            if performAXAction(outerHandle.raw, action: AXConst.showMenuAction as CFString) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: donorFrame,
                    triggeredElement: outerHandle,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaAXShowMenu
            }
        }

        logger.warning("Could not open menu bar item \(classifiedItem.item.displayName, privacy: .public)")
        return .failedUnavailable
    }

    /// Triggers the secondary / context menu of a status item.
    func triggerSecondaryAction(
        for classifiedItem: ClassifiedMenuBarItem,
        cachedHandle: UncheckedAXElement?,
        slotFallbackHandle: UncheckedAXElement? = nil,
        overflowElement: UncheckedAXElement? = nil,
        targetDisplayCGFrame: CGRect? = nil,
        anchorTileCGFrame: CGRect? = nil,
        setPanelClickThrough: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        let ownerPID = classifiedItem.item.ownerPID
        let existingWindowIDs = snapshotOnScreenWindowIDs(for: ownerPID)

        if let cachedHandle, performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
            if let adapted = await postOpenAdaptToTargetDisplay(
                ownerPID: ownerPID,
                anchorTileCGFrame: anchorTileCGFrame,
                targetDisplayCGFrame: targetDisplayCGFrame,
                donorCGFrame: classifiedItem.item.donorOnScreenCGFrame,
                triggeredElement: cachedHandle,
                existingWindowIDs: existingWindowIDs
            ) {
                return adapted
            }
            return .openedViaAXShowMenu
        }

        let freshScan = await axService.scan(targetDisplayCGFrame: targetDisplayCGFrame)
        let freshMatch = resolveMatchedItem(in: freshScan, for: classifiedItem)
        let freshHandle = freshMatch.flatMap { freshScan.elementHandles[$0.id] }
        if let freshHandle,
           isDirectStatusControl(freshHandle.raw, isSystemItem: classifiedItem.item.isSystemItem),
           performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
            if let adapted = await postOpenAdaptToTargetDisplay(
                ownerPID: ownerPID,
                anchorTileCGFrame: anchorTileCGFrame,
                targetDisplayCGFrame: targetDisplayCGFrame,
                donorCGFrame: freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame,
                triggeredElement: freshHandle,
                existingWindowIDs: existingWindowIDs
            ) {
                return adapted
            }
            return .openedViaAXShowMenu
        }

        let donorFrame = freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame
        if let donorFrame, donorFrame.width >= 4, donorFrame.height >= 4, donorFrame.height <= 64 {
            let center = CGPoint(x: donorFrame.midX, y: donorFrame.midY)
            if await postRestoringClick(
                at: center,
                button: .right,
                targetDisplayCGFrame: targetDisplayCGFrame,
                setPanelClickThrough: setPanelClickThrough
            ) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: donorFrame,
                    triggeredElement: nil,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaSyntheticClick
            }
        }

        let freshFrame = freshMatch?.cgFrame ?? classifiedItem.item.cgFrame
        if classifiedItem.placement != .overflowed && isClickableOnScreenFrame(freshFrame, displayCGFrame: targetDisplayCGFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(
                at: center,
                button: .right,
                targetDisplayCGFrame: targetDisplayCGFrame,
                setPanelClickThrough: setPanelClickThrough
            ) {
                if let adapted = await postOpenAdaptToTargetDisplay(
                    ownerPID: ownerPID,
                    anchorTileCGFrame: anchorTileCGFrame,
                    targetDisplayCGFrame: targetDisplayCGFrame,
                    donorCGFrame: nil,
                    triggeredElement: nil,
                    existingWindowIDs: existingWindowIDs
                ) {
                    return adapted
                }
                return .openedViaSyntheticClick
            }
        }

        return await triggerPrimaryAction(
            for: classifiedItem,
            cachedHandle: cachedHandle,
            slotFallbackHandle: slotFallbackHandle,
            overflowIndicator: freshScan.overflowIndicator,
            overflowElement: freshScan.overflowElement ?? overflowElement,
            targetDisplayCGFrame: targetDisplayCGFrame,
            anchorTileCGFrame: anchorTileCGFrame,
            setPanelClickThrough: setPanelClickThrough
        )
    }

    /// Executes an item chosen by the user from a mirrored native `NSMenu` displayed on the MacBook screen.
    func triggerMirroredMenuItem(
        _ chosen: MirroredMenuItem,
        ownerPID: pid_t,
        axIdentifier: String?,
        donorCGFrame: CGRect?,
        reopenHandle: UncheckedAXElement?,
        targetDisplayCGFrame: CGRect?
    ) async {
        guard AXIsProcessTrusted() else { return }

        // Fast path: many apps retain live `AXMenuItem` target/action handles even after `AXCancel`.
        if let element = chosen.axElement,
           isMenuItemHandleAlive(element.raw),
           performAXAction(element.raw, action: AXConst.pressAction as CFString) {
            return
        }

        // Reliable path: briefly re-open the source menu, locate the live item by `indexPath` (or title), and press it.
        let existingWindowIDs = snapshotOnScreenWindowIDs(for: ownerPID)
        var triggeredElement: UncheckedAXElement? = reopenHandle
        var reopened = false

        if let reopenHandle {
            let status = performAXActionStatus(reopenHandle.raw, action: AXConst.pressAction as CFString)
            reopened = (status == .success || status == .cannotComplete)
        }

        if !reopened, let appExtrasHandle = await axService.findAppExtrasActionableElement(
            ownerPID: ownerPID,
            axIdentifier: axIdentifier,
            occurrenceInPID: 0
        ) {
            triggeredElement = appExtrasHandle
            let status = performAXActionStatus(appExtrasHandle.raw, action: AXConst.pressAction as CFString)
            reopened = (status == .success || status == .cannotComplete)
        }

        if !reopened, let donorCGFrame, donorCGFrame.width >= 4, donorCGFrame.height >= 4 {
            let center = CGPoint(x: donorCGFrame.midX, y: donorCGFrame.midY)
            reopened = await postRestoringClick(
                at: center,
                button: .left,
                targetDisplayCGFrame: nil,
                setPanelClickThrough: nil
            )
        }

        guard reopened else { return }
        try? await Task.sleep(for: .milliseconds(90))

        guard let liveMenu = findOpenAXMenu(
            ownerPID: ownerPID,
            donorCGFrame: donorCGFrame,
            triggeredElement: triggeredElement,
            targetDisplayCGFrame: targetDisplayCGFrame,
            anchorTileCGFrame: nil,
            existingWindowIDs: existingWindowIDs,
            requireMisplacedOrOffScreen: false
        ) else {
            return
        }

        if let targetItem = await resolveLiveMenuItem(in: liveMenu, indexPath: chosen.indexPath, expectedTitle: chosen.title) {
            _ = performAXAction(targetItem, action: AXConst.pressAction as CFString)
        } else {
            await cancelAXMenu(liveMenu)
        }
    }

    /// Toggles Apple's native macOS 27 overflow button (`«` / `»`) directly via Accessibility (`AXPress`).
    @discardableResult
    func pressOverflowIndicator(_ overflowElement: UncheckedAXElement?) -> Bool {
        guard AXIsProcessTrusted(), let overflowElement else { return false }
        return performAXAction(overflowElement.raw, action: AXConst.pressAction as CFString)
    }

    /// Brings the owning application of a status item to the foreground.
    @MainActor
    func activateOwningApp(for item: DiscoveredMenuBarItem) {
        guard item.ownerPID > 0,
              let app = NSRunningApplication(processIdentifier: item.ownerPID) else {
            return
        }
        app.activate()
    }

    // MARK: - Post-Open Display Relocation & Off-Screen Menu Mirroring

    /// Inspects what opened after triggering a status item:
    /// 1. If a movable popover/panel window opened off-screen or far from `anchorTileCGFrame`, relocates it directly
    ///    beneath `anchorTileCGFrame` on `targetDisplayCGFrame`.
    /// 2. If a native `AXMenu` opened outside `targetDisplayCGFrame` (e.g. on an external display), snapshots its items,
    ///    cancels the off-screen menu, and returns `.openedMirroredMenu` so BarGlide displays it natively on `targetDisplayCGFrame`.
    private func postOpenAdaptToTargetDisplay(
        ownerPID: pid_t,
        anchorTileCGFrame: CGRect?,
        targetDisplayCGFrame: CGRect?,
        donorCGFrame: CGRect?,
        triggeredElement: UncheckedAXElement?,
        existingWindowIDs: Set<CGWindowID>
    ) async -> MenuBarActionOutcome? {
        guard let anchorTileCGFrame, let targetDisplayCGFrame else {
            return nil
        }

        let probeDelaysMs: [Int] = [60, 90]
        for delayMs in probeDelaysMs {
            try? await Task.sleep(for: .milliseconds(delayMs))

            if relocateOpenedPopoverWindow(
                ownerPID: ownerPID,
                anchorTileCGFrame: anchorTileCGFrame,
                targetDisplayCGFrame: targetDisplayCGFrame,
                existingWindowIDs: existingWindowIDs
            ) {
                return .openedViaAXPress
            }

            if let misplacedMenu = findOpenAXMenu(
                ownerPID: ownerPID,
                donorCGFrame: donorCGFrame,
                triggeredElement: triggeredElement,
                targetDisplayCGFrame: targetDisplayCGFrame,
                anchorTileCGFrame: anchorTileCGFrame,
                existingWindowIDs: existingWindowIDs,
                requireMisplacedOrOffScreen: true
            ) {
                let items = snapshotMirroredMenuItems(from: misplacedMenu, depth: 0, parentPath: [])
                if items.contains(where: { !$0.isSeparator }) {
                    await cancelAXMenu(misplacedMenu)
                    return .openedMirroredMenu(items, donorCGFrame: donorCGFrame, reopenHandle: triggeredElement)
                }
            }
        }

        return nil
    }

    /// Relocates a newly opened or top-anchored status popover window directly underneath `anchorTileCGFrame` on `targetDisplayCGFrame`.
    @discardableResult
    private func relocateOpenedPopoverWindow(
        ownerPID: pid_t,
        anchorTileCGFrame: CGRect,
        targetDisplayCGFrame: CGRect,
        existingWindowIDs: Set<CGWindowID>
    ) -> Bool {
        guard ownerPID > 0 else { return false }

        let newCGWindows = newlyOpenedPopoverCGWindowBounds(for: ownerPID, excluding: existingWindowIDs)
        let appElement = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(appElement, 0.18)

        var candidateWindows: [AXUIElement] = []
        if let focused = copyElementAttribute(appElement, AXConst.focusedWindow) {
            candidateWindows.append(focused)
        }
        candidateWindows.append(contentsOf: copyElementArrayAttribute(appElement, AXConst.windows))
        // Some SwiftUI / AppKit status popovers expose an `AXPopover` directly under `AXChildren`.
        for child in copyElementArrayAttribute(appElement, AXConst.children) {
            let role = copyStringAttribute(child, AXConst.role)
            if role == AXConst.popoverRole {
                candidateWindows.append(child)
            }
        }

        var relocatedAny = false
        for window in candidateWindows {
            AXUIElementSetMessagingTimeout(window, 0.15)
            guard let frame = copyElementFrame(window),
                  frame.width >= 80, frame.width <= 960,
                  frame.height >= 40, frame.height <= 960 else {
                continue
            }

            let matchesNewCGWindow = newCGWindows.contains { cgBounds in
                abs(cgBounds.origin.x - frame.origin.x) <= 18
                    && abs(cgBounds.origin.y - frame.origin.y) <= 18
                    && abs(cgBounds.width - frame.width) <= 24
                    && abs(cgBounds.height - frame.height) <= 24
            }
            let role = copyStringAttribute(window, AXConst.role) ?? ""
            let subrole = copyStringAttribute(window, AXConst.subrole) ?? ""
            let isPopoverRole = (role == AXConst.popoverRole) || (subrole == AXConst.popoverRole) || (subrole == "AXSystemDialog")
            let isOutsideTargetDisplay = !targetDisplayCGFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
            let isTopAnchoredNearMenuBar = (frame.minY <= 120)
                || (frame.minY >= targetDisplayCGFrame.minY - 8 && frame.minY <= targetDisplayCGFrame.minY + 110)

            // Safety guard: never relocate a pre-existing normal document window.
            guard matchesNewCGWindow || (isPopoverRole && isTopAnchoredNearMenuBar) || (existingWindowIDs.isEmpty && isTopAnchoredNearMenuBar) else {
                continue
            }

            var isSettable: DarwinBoolean = false
            guard AXUIElementIsAttributeSettable(window, AXConst.position as CFString, &isSettable) == .success,
                  isSettable.boolValue else {
                continue
            }

            let minAllowedX = targetDisplayCGFrame.minX + 8
            let maxAllowedX = max(minAllowedX, targetDisplayCGFrame.maxX - frame.width - 8)
            let desiredX = min(max(anchorTileCGFrame.midX - frame.width * 0.5, minAllowedX), maxAllowedX).rounded()

            let minAllowedY = anchorTileCGFrame.maxY + 2
            let maxAllowedY = max(minAllowedY, targetDisplayCGFrame.maxY - frame.height - 8)
            let desiredY = min(max(anchorTileCGFrame.maxY + 4, minAllowedY), maxAllowedY).rounded()

            if !isOutsideTargetDisplay && abs(frame.minX - desiredX) <= 14 && abs(frame.minY - desiredY) <= 14 {
                return true
            }

            var targetOrigin = CGPoint(x: desiredX, y: desiredY)
            if let axPoint = AXValueCreate(.cgPoint, &targetOrigin),
               AXUIElementSetAttributeValue(window, AXConst.position as CFString, axPoint) == .success {
                relocatedAny = true
                break
            }
        }

        return relocatedAny
    }

    private func findOpenAXMenu(
        ownerPID: pid_t,
        donorCGFrame: CGRect?,
        triggeredElement: UncheckedAXElement?,
        targetDisplayCGFrame: CGRect?,
        anchorTileCGFrame: CGRect?,
        existingWindowIDs: Set<CGWindowID>,
        requireMisplacedOrOffScreen: Bool
    ) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.15)

        // 1. Point hit-test inside any newly appeared popup-menu window (layer >= 100) of `ownerPID`.
        //    Handles BOTH off-screen menus (on an external display) AND same-display menus anchored far
        //    away under Apple's collapsed `«` slot on the right of the notch.
        let newPopupWindows = newlyOpenedPopupMenuCGWindowBounds(for: ownerPID, excluding: existingWindowIDs)
        for popupRect in newPopupWindows {
            let probeY = max(popupRect.minY + 60, (targetDisplayCGFrame?.minY ?? 0) + 48)
            let probePoints: [CGPoint] = [
                CGPoint(x: popupRect.midX, y: min(popupRect.maxY - 12, probeY)),
                CGPoint(x: popupRect.midX, y: popupRect.midY)
            ]
            for point in probePoints {
                var hitRef: AXUIElement?
                if AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hitRef) == .success,
                   let hit = hitRef,
                   let menu = ancestorMenu(from: hit) {
                    if isAcceptableMenu(
                        menu,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        anchorTileCGFrame: anchorTileCGFrame,
                        requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                    ) {
                        return menu
                    }
                }
            }
        }

        // 2. Point hit-test directly beneath `donorCGFrame` (for sibling-display menus).
        if let donorCGFrame {
            let probePoints: [CGPoint] = [
                CGPoint(x: donorCGFrame.midX, y: donorCGFrame.maxY + 26),
                CGPoint(x: donorCGFrame.midX, y: donorCGFrame.maxY + 52),
                CGPoint(x: donorCGFrame.minX + 18, y: donorCGFrame.maxY + 26),
                CGPoint(x: max(12, donorCGFrame.maxX - 18), y: donorCGFrame.maxY + 26)
            ]
            for point in probePoints {
                var hitRef: AXUIElement?
                if AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hitRef) == .success,
                   let hit = hitRef,
                   let menu = ancestorMenu(from: hit) {
                    if isAcceptableMenu(
                        menu,
                        targetDisplayCGFrame: targetDisplayCGFrame,
                        anchorTileCGFrame: anchorTileCGFrame,
                        requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                    ) {
                        return menu
                    }
                }
            }
        }

        // 3. Direct children of the triggered status item element.
        if let triggeredElement {
            for child in copyElementArrayAttribute(triggeredElement.raw, AXConst.children) {
                if copyStringAttribute(child, AXConst.role) == AXConst.menuRole,
                   isAcceptableMenu(
                       child,
                       targetDisplayCGFrame: targetDisplayCGFrame,
                       anchorTileCGFrame: anchorTileCGFrame,
                       requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                   ) {
                    return child
                }
            }
        }

        // 4. Application's `AXChildren`, `AXFocusedUIElement`, and `AXExtrasMenuBar` subtrees.
        if ownerPID > 0 {
            let appElement = AXUIElementCreateApplication(ownerPID)
            AXUIElementSetMessagingTimeout(appElement, 0.18)

            if let focused = copyElementAttribute(appElement, AXConst.focusedUIElement),
               let menu = ancestorMenu(from: focused),
               isAcceptableMenu(
                   menu,
                   targetDisplayCGFrame: targetDisplayCGFrame,
                   anchorTileCGFrame: anchorTileCGFrame,
                   requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
               ) {
                return menu
            }

            for child in copyElementArrayAttribute(appElement, AXConst.children) {
                if copyStringAttribute(child, AXConst.role) == AXConst.menuRole,
                   isAcceptableMenu(
                       child,
                       targetDisplayCGFrame: targetDisplayCGFrame,
                       anchorTileCGFrame: anchorTileCGFrame,
                       requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                   ) {
                    return child
                }
            }

            if let extrasBar = copyElementAttribute(appElement, AXConst.extrasMenuBar) {
                for barChild in copyElementArrayAttribute(extrasBar, AXConst.children) {
                    if copyStringAttribute(barChild, AXConst.role) == AXConst.menuRole,
                       isAcceptableMenu(
                           barChild,
                           targetDisplayCGFrame: targetDisplayCGFrame,
                           anchorTileCGFrame: anchorTileCGFrame,
                           requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                       ) {
                        return barChild
                    }
                    for nested in copyElementArrayAttribute(barChild, AXConst.children) {
                        if copyStringAttribute(nested, AXConst.role) == AXConst.menuRole,
                           isAcceptableMenu(
                               nested,
                               targetDisplayCGFrame: targetDisplayCGFrame,
                               anchorTileCGFrame: anchorTileCGFrame,
                               requireMisplacedOrOffScreen: requireMisplacedOrOffScreen
                           ) {
                            return nested
                        }
                    }
                }
            }
        }

        return nil
    }

    private func ancestorMenu(from element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<7 {
            guard let node = current else { return nil }
            if copyStringAttribute(node, AXConst.role) == AXConst.menuRole {
                return node
            }
            current = copyElementAttribute(node, AXConst.parent)
        }
        return nil
    }

    private func isAcceptableMenu(
        _ menu: AXUIElement,
        targetDisplayCGFrame: CGRect?,
        anchorTileCGFrame: CGRect?,
        requireMisplacedOrOffScreen: Bool
    ) -> Bool {
        let children = copyElementArrayAttribute(menu, AXConst.children)
        guard !children.isEmpty else { return false }
        guard requireMisplacedOrOffScreen, let targetDisplayCGFrame else { return true }

        guard let frame = copyElementFrame(menu), frame.width > 4, frame.height > 4 else {
            return true
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let isOutsideTargetDisplay = !targetDisplayCGFrame.contains(center)
        if isOutsideTargetDisplay {
            return true
        }

        // Same-display menu (e.g. collapsed slot opened under `«` on the right of the notch):
        // mirror directly beneath the clicked tile only when it is far from the tile AND consists
        // exclusively of standard text/submenu items (never replace custom embedded NSView widgets).
        guard let anchorTileCGFrame else { return false }
        let isFarFromClickedTile = (frame.minX > anchorTileCGFrame.maxX + 90)
            || (frame.maxX < anchorTileCGFrame.minX - 90)
        guard isFarFromClickedTile else { return false }

        return isStandardTextMenu(children)
    }

    private func isStandardTextMenu(_ children: [AXUIElement]) -> Bool {
        var hasReadableItem = false
        for child in children {
            let role = copyStringAttribute(child, AXConst.role) ?? ""
            guard role == AXConst.menuItemRole else { return false }
            if let itemFrame = copyElementFrame(child), itemFrame.height > 44 {
                return false
            }
            if let title = copyStringAttribute(child, AXConst.title)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                hasReadableItem = true
            }
        }
        return hasReadableItem
    }

    private func newlyOpenedPopupMenuCGWindowBounds(
        for ownerPID: pid_t,
        excluding existingIDs: Set<CGWindowID>
    ) -> [CGRect] {
        guard ownerPID > 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var boundsList: [CGRect] = []
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid == ownerPID,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  !existingIDs.contains(wid) else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer >= 100 else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict),
               bounds.width >= 60, bounds.height >= 40 {
                boundsList.append(bounds)
            }
        }
        return boundsList
    }

    private func snapshotMirroredMenuItems(
        from menu: AXUIElement,
        depth: Int,
        parentPath: [Int]
    ) -> [MirroredMenuItem] {
        let rawChildren = copyElementArrayAttribute(menu, AXConst.children)
        var result: [MirroredMenuItem] = []
        result.reserveCapacity(rawChildren.count)

        for (index, child) in rawChildren.enumerated() {
            let role = copyStringAttribute(child, AXConst.role) ?? ""
            guard role == AXConst.menuItemRole else { continue }

            let currentPath = parentPath + [index]
            var title = (copyStringAttribute(child, AXConst.title) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isEnabled = copyBoolAttribute(child, AXConst.enabled) ?? true
            let markChar = (copyStringAttribute(child, AXConst.menuItemMarkChar) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isChecked = !markChar.isEmpty

            var submenuItems: [MirroredMenuItem] = []
            if depth < 2 {
                for grandChild in copyElementArrayAttribute(child, AXConst.children) {
                    if copyStringAttribute(grandChild, AXConst.role) == AXConst.menuRole {
                        submenuItems = snapshotMirroredMenuItems(from: grandChild, depth: depth + 1, parentPath: currentPath)
                        break
                    }
                }
            }

            if title.isEmpty && submenuItems.isEmpty {
                if !isEnabled {
                    // Collapse consecutive or leading separators.
                    if let last = result.last, !last.isSeparator {
                        result.append(MirroredMenuItem(
                            title: "",
                            isSeparator: true,
                            isEnabled: false,
                            isChecked: false,
                            axElement: nil,
                            indexPath: currentPath,
                            children: []
                        ))
                    }
                    continue
                }

                // Fallback for custom-view menu items whose label lives in `AXDescription` or child `AXStaticText`.
                if let desc = copyStringAttribute(child, AXConst.description)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !desc.isEmpty {
                    title = desc
                } else if let textFallback = firstStaticTextTitle(in: child) {
                    title = textFallback
                } else {
                    continue
                }
            }

            result.append(MirroredMenuItem(
                title: title,
                isSeparator: false,
                isEnabled: isEnabled,
                isChecked: isChecked,
                axElement: UncheckedAXElement(child),
                indexPath: currentPath,
                children: submenuItems
            ))
        }

        while result.last?.isSeparator == true {
            result.removeLast()
        }
        return result
    }

    private func firstStaticTextTitle(in element: AXUIElement) -> String? {
        for child in copyElementArrayAttribute(element, AXConst.children) {
            if let text = copyStringAttribute(child, AXConst.title)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
            if let value = copyStringAttribute(child, AXConst.value)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func cancelAXMenu(_ menu: AXUIElement) async {
        if performAXAction(menu, action: AXConst.cancelAction as CFString) {
            return
        }
        if let parent = copyElementAttribute(menu, AXConst.parent),
           performAXAction(parent, action: AXConst.cancelAction as CFString) {
            return
        }
        // Fallback: post synthetic Escape key press to dismiss the off-screen menu,
        // then allow macOS to consume it before presenting the mirrored `NSMenu`.
        if let source = CGEventSource(stateID: .hidSystemState),
           let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true),
           let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false) {
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(55))
        }
    }

    private func resolveLiveMenuItem(
        in rootMenu: AXUIElement,
        indexPath: [Int],
        expectedTitle: String
    ) async -> AXUIElement? {
        guard !indexPath.isEmpty else { return nil }
        var currentMenu = rootMenu

        for (step, rawIndex) in indexPath.enumerated() {
            let children = copyElementArrayAttribute(currentMenu, AXConst.children)
            let isLastStep = (step == indexPath.count - 1)

            let candidate: AXUIElement?
            if children.indices.contains(rawIndex),
               copyStringAttribute(children[rawIndex], AXConst.role) == AXConst.menuItemRole {
                candidate = children[rawIndex]
            } else if isLastStep {
                candidate = children.first { child in
                    copyStringAttribute(child, AXConst.role) == AXConst.menuItemRole
                        && (copyStringAttribute(child, AXConst.title)?.trimmingCharacters(in: .whitespacesAndNewlines) == expectedTitle)
                }
            } else {
                candidate = nil
            }

            guard let resolved = candidate else { return nil }
            if isLastStep {
                return resolved
            }

            // Descend into submenu: find child `AXMenu`, expanding via `AXPress` if needed.
            if let existingSubmenu = copyElementArrayAttribute(resolved, AXConst.children)
                .first(where: { copyStringAttribute($0, AXConst.role) == AXConst.menuRole }) {
                currentMenu = existingSubmenu
            } else {
                _ = performAXAction(resolved, action: AXConst.pressAction as CFString)
                try? await Task.sleep(for: .milliseconds(60))
                guard let openedSubmenu = copyElementArrayAttribute(resolved, AXConst.children)
                    .first(where: { copyStringAttribute($0, AXConst.role) == AXConst.menuRole }) else {
                    return nil
                }
                currentMenu = openedSubmenu
            }
        }
        return nil
    }

    private func isMenuItemHandleAlive(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.12)
        return copyStringAttribute(element, AXConst.role) == AXConst.menuItemRole
    }

    private func snapshotOnScreenWindowIDs(for ownerPID: pid_t) -> Set<CGWindowID> {
        guard ownerPID > 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var ids: Set<CGWindowID> = []
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid == ownerPID else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            if let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                ids.insert(wid)
            }
        }
        return ids
    }

    private func newlyOpenedPopoverCGWindowBounds(
        for ownerPID: pid_t,
        excluding existingIDs: Set<CGWindowID>
    ) -> [CGRect] {
        guard ownerPID > 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var boundsList: [CGRect] = []
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid == ownerPID,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  !existingIDs.contains(wid) else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict),
               bounds.width >= 80, bounds.width <= 960,
               bounds.height >= 40, bounds.height <= 960 {
                boundsList.append(bounds)
            }
        }
        return boundsList
    }

    // MARK: - AX Attribute Helpers

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let boolVal = value as? Bool { return boolVal }
        if let numVal = value as? NSNumber { return numVal.boolValue }
        return nil
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value,
              CFGetTypeID(cfValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(cfValue, to: AXUIElement.self)
    }

    private func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else {
            return []
        }
        return array
    }

    private func copyElementFrame(_ element: AXUIElement) -> CGRect? {
        var frameValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, AXConst.frame as CFString, &frameValue) == .success,
           let cfVal = frameValue,
           CFGetTypeID(cfVal) == AXValueGetTypeID() {
            let axVal = unsafeDowncast(cfVal, to: AXValue.self)
            var rect = CGRect.zero
            if AXValueGetType(axVal) == .cgRect, AXValueGetValue(axVal, .cgRect, &rect) {
                return rect
            }
        }

        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, AXConst.position as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, AXConst.size as CFString, &sizeValue) == .success,
              let posCF = posValue, let sizeCF = sizeValue,
              CFGetTypeID(posCF) == AXValueGetTypeID(),
              CFGetTypeID(sizeCF) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeDowncast(posCF, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeCF, to: AXValue.self)
        guard AXValueGetType(posAX) == .cgPoint, AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetType(sizeAX) == .cgSize, AXValueGetValue(sizeAX, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    // MARK: - Helpers

    private func isDirectStatusControl(_ element: AXUIElement, isSystemItem: Bool) -> Bool {
        if isSystemItem {
            return true
        }
        guard let role = copyStringAttribute(element, AXConst.role) else {
            return false
        }
        return role == AXConst.buttonRole || role == AXConst.menuBarItemRole
    }

    private func resolveMatchedItem(
        in scan: MenuBarAXScanResult,
        for classifiedItem: ClassifiedMenuBarItem
    ) -> DiscoveredMenuBarItem? {
        if let exact = scan.rawItems.first(where: { $0.id == classifiedItem.id }) {
            return exact
        }
        let targetPID = classifiedItem.item.ownerPID
        guard targetPID > 0 else { return nil }
        if let axID = classifiedItem.item.axIdentifier, !axID.isEmpty,
           let byPIDAndID = scan.rawItems.first(where: { $0.ownerPID == targetPID && $0.axIdentifier == axID }) {
            return byPIDAndID
        }
        let samePID = scan.rawItems.filter { $0.ownerPID == targetPID }
        if samePID.count == 1 {
            return samePID[0]
        }
        if let targetSlot = classifiedItem.item.agentSlotIndex,
           let bySlot = samePID.first(where: { $0.agentSlotIndex == targetSlot }) {
            return bySlot
        }
        return nil
    }

    private func occurrenceIndexWithinPID(
        for target: DiscoveredMenuBarItem,
        in items: [DiscoveredMenuBarItem]
    ) -> Int {
        guard target.ownerPID > 0 else { return 0 }
        let samePID = items
            .filter { $0.ownerPID == target.ownerPID }
            .sorted { lhs, rhs in
                let ls = lhs.agentSlotIndex ?? Int.max
                let rs = rhs.agentSlotIndex ?? Int.max
                if ls != rs { return ls < rs }
                return lhs.cgFrame.minX < rhs.cgFrame.minX
            }
        return samePID.firstIndex(where: { $0.id == target.id || ($0.agentSlotIndex != nil && $0.agentSlotIndex == target.agentSlotIndex) }) ?? 0
    }

    private func performAXAction(_ element: AXUIElement, action: CFString) -> Bool {
        performAXActionStatus(element, action: action) == .success
    }

    private func performAXActionStatus(_ element: AXUIElement, action: CFString) -> AXError {
        AXUIElementSetMessagingTimeout(element, 0.25)
        return AXUIElementPerformAction(element, action)
    }

    private func isClickableOnScreenFrame(_ frame: CGRect, displayCGFrame: CGRect?) -> Bool {
        guard frame.width >= 4, frame.height >= 4, frame.height <= 64 else {
            return false
        }
        if let displayCGFrame {
            return frame.maxX > displayCGFrame.minX
                && frame.minX < displayCGFrame.maxX
                && frame.minY >= displayCGFrame.minY - 6
                && frame.maxY <= displayCGFrame.minY + 80
        }
        return true
    }

    private func postRestoringClick(
        at cgPoint: CGPoint,
        button: CGMouseButton,
        targetDisplayCGFrame: CGRect?,
        setPanelClickThrough: (@MainActor @Sendable (Bool) -> Void)?
    ) async -> Bool {
        let savedLocation = CGEvent(source: nil)?.location
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }

        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        guard let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: cgPoint, mouseButton: button),
              let downEvent = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: cgPoint, mouseButton: button),
              let upEvent = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: cgPoint, mouseButton: button) else {
            return false
        }

        let needsClickThrough = (setPanelClickThrough != nil) && (targetDisplayCGFrame?.contains(cgPoint) ?? false)
        if needsClickThrough {
            await setPanelClickThrough?(true)
            try? await Task.sleep(for: .milliseconds(8))
        }

        moveEvent.post(tap: .cghidEventTap)
        downEvent.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(25))
        upEvent.post(tap: .cghidEventTap)

        if let savedLocation {
            try? await Task.sleep(for: .milliseconds(30))
            if let restoreEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: savedLocation, mouseButton: .left) {
                restoreEvent.post(tap: .cghidEventTap)
            }
        }

        if needsClickThrough {
            await setPanelClickThrough?(false)
        }

        return true
    }
}
