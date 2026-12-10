import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog

/// Result of attempting to open a menu bar item from BarGlide's scrollable strip.
enum MenuBarActionOutcome: Equatable, Sendable {
    case openedViaAXPress
    case openedViaAXShowMenu
    case openedViaSyntheticClick
    case failedMissingPermission
    case failedUnavailable
}

/// Triggers native menus of status items clicked inside BarGlide.
/// Prefers non-intrusive Accessibility (`AXPress` / `AXShowMenu`), re-resolves stale
/// macOS 27 `AXUIElement` handles on demand, and falls back safely to a bounded
/// cursor-restoring click when an item requires on-screen hit testing.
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
        targetDisplayCGFrame: CGRect? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        let isSystemItem = classifiedItem.item.isSystemItem

        // 1. Try cached AX handle first (lowest latency) ONLY when it is a materialized direct control
        //    (`AXButton` / `AXMenuBarItem` or system item). Inactive secondary-display outer `AXGroup`
        //    wrappers around `[AXApplication]` must not short-circuit as a silent no-op while collapsed.
        if let cachedHandle, isDirectStatusControl(cachedHandle.raw, isSystemItem: isSystemItem) {
            if performAXAction(cachedHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }

        // 1b. Try MenuBarAgent's outer slot AXGroup handle for system items before doing a full rescan.
        if isSystemItem, let slotFallbackHandle {
            if performAXAction(slotFallbackHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(slotFallbackHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }

        // 2. Refresh AX handles strictly on `targetDisplayCGFrame` so multi-monitor setups never target the wrong screen.
        let freshScan = await axService.scan(targetDisplayCGFrame: targetDisplayCGFrame)
        let freshMatch = resolveMatchedItem(in: freshScan, for: classifiedItem)
        let freshHandle = freshMatch.flatMap { freshScan.elementHandles[$0.id] }
        let freshFallback = freshMatch.flatMap { freshScan.slotFallbackHandles[$0.id] }

        if let freshHandle, isDirectStatusControl(freshHandle.raw, isSystemItem: isSystemItem) {
            if performAXAction(freshHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }
        if isSystemItem, let freshFallback {
            if performAXAction(freshFallback.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
        }

        let donorFrame = freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame
        let isCulledFromTargetDisplay = (donorFrame != nil) || ((classifiedItem.item.agentSlotIndex ?? 0) < 0)

        // 2b. For items culled from this narrow display by MenuBarAgent (supplemented from a wider sibling display):
        //     try the app's own `AXExtrasMenuBar`, then click its live on-row frame on the sibling display
        //     (skipping pointless `«` expansion on the narrow display where MenuBarAgent omitted it).
        if isCulledFromTargetDisplay {
            let pidOccurrence = occurrenceIndexWithinPID(for: classifiedItem.item, in: freshScan.rawItems)
            if let appExtrasHandle = await axService.findAppExtrasActionableElement(
                ownerPID: classifiedItem.item.ownerPID,
                axIdentifier: classifiedItem.item.axIdentifier,
                occurrenceInPID: pidOccurrence
            ) {
                if performAXAction(appExtrasHandle.raw, action: AXConst.pressAction as CFString) {
                    return .openedViaAXPress
                }
                if performAXAction(appExtrasHandle.raw, action: AXConst.showMenuAction as CFString) {
                    return .openedViaAXShowMenu
                }
            }
            if let donorFrame, donorFrame.width >= 4, donorFrame.height >= 4, donorFrame.height <= 64 {
                let center = CGPoint(x: donorFrame.midX, y: donorFrame.midY)
                if await postRestoringClick(at: center, button: .left) {
                    return .openedViaSyntheticClick
                }
            }
            if let outerHandle = freshHandle ?? cachedHandle ?? slotFallbackHandle {
                if performAXAction(outerHandle.raw, action: AXConst.pressAction as CFString) {
                    return .openedViaAXPress
                }
                if performAXAction(outerHandle.raw, action: AXConst.showMenuAction as CFString) {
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
            if await postRestoringClick(at: center, button: .left) {
                return .openedViaSyntheticClick
            }
        }

        // 4. For overflow-collapsed items whose direct AXPress was unavailable (including inactive secondary displays):
        //    expand the native `«` indicator directly via AXPress (zero cursor jump!), then press or click on-row.
        if let overflow = freshOverflow, !overflow.isExpanded {
            let liveOverflowElement = freshScan.overflowElement ?? overflowElement
            let expandedNative: Bool
            if let liveOverflowElement, performAXAction(liveOverflowElement.raw, action: AXConst.pressAction as CFString) {
                expandedNative = true
            } else if isClickableOnScreenFrame(overflow.cgFrame, displayCGFrame: targetDisplayCGFrame) {
                let overflowCenter = CGPoint(x: overflow.cgFrame.midX, y: overflow.cgFrame.midY)
                expandedNative = await postRestoringClick(at: overflowCenter, button: .left)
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
                    if performAXAction(expandedHandle.raw, action: AXConst.pressAction as CFString) {
                        return .openedViaAXPress
                    }
                    if performAXAction(expandedHandle.raw, action: AXConst.showMenuAction as CFString) {
                        return .openedViaAXShowMenu
                    }
                }
                if let expandedItem = expandedMatch,
                   isClickableOnScreenFrame(expandedItem.cgFrame, displayCGFrame: targetDisplayCGFrame),
                   expandedItem.cgFrame.minX < (overflow.cgFrame.minX - 24) {
                    let center = CGPoint(x: expandedItem.cgFrame.midX, y: expandedItem.cgFrame.midY)
                    if await postRestoringClick(at: center, button: .left) {
                        return .openedViaSyntheticClick
                    }
                }
                if let expandedHandle, performAXAction(expandedHandle.raw, action: AXConst.pressAction as CFString) {
                    return .openedViaAXPress
                }
                if let expandedFallback, performAXAction(expandedFallback.raw, action: AXConst.pressAction as CFString) {
                    return .openedViaAXPress
                }
            }
        }

        // 5. Deep fallback for deeply-clipped items or unmaterialized secondary-display slots:
        //    try outer AXGroup AXPress and the owning application's own `AXExtrasMenuBar` control.
        let pidOccurrence = occurrenceIndexWithinPID(for: classifiedItem.item, in: freshScan.rawItems)
        if let appExtrasHandle = await axService.findAppExtrasActionableElement(
            ownerPID: classifiedItem.item.ownerPID,
            axIdentifier: classifiedItem.item.axIdentifier,
            occurrenceInPID: pidOccurrence
        ) {
            if performAXAction(appExtrasHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(appExtrasHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }

        if let outerHandle = freshHandle ?? cachedHandle ?? slotFallbackHandle {
            if performAXAction(outerHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(outerHandle.raw, action: AXConst.showMenuAction as CFString) {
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
        targetDisplayCGFrame: CGRect? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        if let cachedHandle, performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
            return .openedViaAXShowMenu
        }

        let freshScan = await axService.scan(targetDisplayCGFrame: targetDisplayCGFrame)
        let freshMatch = resolveMatchedItem(in: freshScan, for: classifiedItem)
        let freshHandle = freshMatch.flatMap { freshScan.elementHandles[$0.id] }
        if let freshHandle,
           isDirectStatusControl(freshHandle.raw, isSystemItem: classifiedItem.item.isSystemItem),
           performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
            return .openedViaAXShowMenu
        }

        let donorFrame = freshMatch?.donorOnScreenCGFrame ?? classifiedItem.item.donorOnScreenCGFrame
        if let donorFrame, donorFrame.width >= 4, donorFrame.height >= 4, donorFrame.height <= 64 {
            let center = CGPoint(x: donorFrame.midX, y: donorFrame.midY)
            if await postRestoringClick(at: center, button: .right) {
                return .openedViaSyntheticClick
            }
        }

        let freshFrame = freshMatch?.cgFrame ?? classifiedItem.item.cgFrame
        if classifiedItem.placement != .overflowed && isClickableOnScreenFrame(freshFrame, displayCGFrame: targetDisplayCGFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(at: center, button: .right) {
                return .openedViaSyntheticClick
            }
        }

        return await triggerPrimaryAction(
            for: classifiedItem,
            cachedHandle: cachedHandle,
            slotFallbackHandle: slotFallbackHandle,
            overflowIndicator: freshScan.overflowIndicator,
            overflowElement: freshScan.overflowElement ?? overflowElement,
            targetDisplayCGFrame: targetDisplayCGFrame
        )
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

    // MARK: - Helpers

    private func isDirectStatusControl(_ element: AXUIElement, isSystemItem: Bool) -> Bool {
        if isSystemItem {
            return true
        }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, AXConst.role as CFString, &roleRef) == .success,
              let role = roleRef as? String else {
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
        AXUIElementSetMessagingTimeout(element, 0.25)
        let status = AXUIElementPerformAction(element, action)
        return status == .success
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

    private func postRestoringClick(at cgPoint: CGPoint, button: CGMouseButton) async -> Bool {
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

        return true
    }
}
