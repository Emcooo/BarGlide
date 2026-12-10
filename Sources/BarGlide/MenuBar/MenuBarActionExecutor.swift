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

    /// Triggers the primary menu/action of a status item.
    func triggerPrimaryAction(
        for classifiedItem: ClassifiedMenuBarItem,
        cachedHandle: UncheckedAXElement?,
        slotFallbackHandle: UncheckedAXElement? = nil,
        overflowIndicator: OverflowIndicatorInfo?,
        overflowElement: UncheckedAXElement? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        // 1. Try cached AX handle first (lowest latency).
        if let cachedHandle {
            if performAXAction(cachedHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }

        // 1b. Try MenuBarAgent's outer slot AXGroup handle before doing a full rescan.
        if let slotFallbackHandle {
            if performAXAction(slotFallbackHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(slotFallbackHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }

        // 2. Refresh AX handles (macOS 27 MenuBarAgent elements can become stale after reflows).
        let freshScan = await axService.scan()
        if let freshHandle = freshScan.elementHandles[classifiedItem.id] {
            if performAXAction(freshHandle.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
            if performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
                return .openedViaAXShowMenu
            }
        }
        if let freshFallback = freshScan.slotFallbackHandles[classifiedItem.id] {
            if performAXAction(freshFallback.raw, action: AXConst.pressAction as CFString) {
                return .openedViaAXPress
            }
        }

        // 3. Only send a cursor-restoring synthetic click when the item is genuinely visible on-row
        //    (NEVER click a collapsed parked frame sitting behind `<`!).
        let freshOverflow = freshScan.overflowIndicator ?? overflowIndicator
        let freshFrame = freshScan.rawItems.first(where: { $0.id == classifiedItem.id })?.cgFrame ?? classifiedItem.item.cgFrame
        let isParkedBehindOverflow = (freshOverflow?.isExpanded == false)
            && (freshOverflow.map { freshFrame.maxX > $0.cgFrame.minX + 2 && freshFrame.minX < $0.cgFrame.maxX + 3 } ?? false)

        if classifiedItem.placement != .overflowed && !isParkedBehindOverflow && isClickableOnScreenFrame(freshFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(at: center, button: .left) {
                return .openedViaSyntheticClick
            }
        }

        // 4. Last resort for overflow-collapsed items whose direct AXPress failed:
        //    expand the native `«` indicator directly via AXPress (zero cursor jump!), then press the item.
        if let overflow = freshOverflow, !overflow.isExpanded {
            let liveOverflowElement = freshScan.overflowElement ?? overflowElement
            let expandedNative: Bool
            if let liveOverflowElement, performAXAction(liveOverflowElement.raw, action: AXConst.pressAction as CFString) {
                expandedNative = true
            } else if isClickableOnScreenFrame(overflow.cgFrame) {
                let overflowCenter = CGPoint(x: overflow.cgFrame.midX, y: overflow.cgFrame.midY)
                expandedNative = await postRestoringClick(at: overflowCenter, button: .left)
            } else {
                expandedNative = false
            }

            if expandedNative {
                try? await Task.sleep(for: .milliseconds(150))
                let expandedScan = await axService.scan()
                if let expandedHandle = expandedScan.elementHandles[classifiedItem.id] {
                    if performAXAction(expandedHandle.raw, action: AXConst.pressAction as CFString) {
                        return .openedViaAXPress
                    }
                    if performAXAction(expandedHandle.raw, action: AXConst.showMenuAction as CFString) {
                        return .openedViaAXShowMenu
                    }
                }
                if let expandedFallback = expandedScan.slotFallbackHandles[classifiedItem.id],
                   performAXAction(expandedFallback.raw, action: AXConst.pressAction as CFString) {
                    return .openedViaAXPress
                }
                if let expandedItem = expandedScan.rawItems.first(where: { $0.id == classifiedItem.id }),
                   isClickableOnScreenFrame(expandedItem.cgFrame),
                   expandedItem.cgFrame.minX < (overflow.cgFrame.minX - 40) {
                    let center = CGPoint(x: expandedItem.cgFrame.midX, y: expandedItem.cgFrame.midY)
                    if await postRestoringClick(at: center, button: .left) {
                        return .openedViaSyntheticClick
                    }
                }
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
        overflowElement: UncheckedAXElement? = nil
    ) async -> MenuBarActionOutcome {
        guard AXIsProcessTrusted() else {
            return .failedMissingPermission
        }

        if let cachedHandle, performAXAction(cachedHandle.raw, action: AXConst.showMenuAction as CFString) {
            return .openedViaAXShowMenu
        }

        let freshScan = await axService.scan()
        if let freshHandle = freshScan.elementHandles[classifiedItem.id],
           performAXAction(freshHandle.raw, action: AXConst.showMenuAction as CFString) {
            return .openedViaAXShowMenu
        }

        let freshFrame = freshScan.rawItems.first(where: { $0.id == classifiedItem.id })?.cgFrame ?? classifiedItem.item.cgFrame
        if classifiedItem.placement != .overflowed && isClickableOnScreenFrame(freshFrame) {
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
            overflowElement: freshScan.overflowElement ?? overflowElement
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

    private func performAXAction(_ element: AXUIElement, action: CFString) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.25)
        let status = AXUIElementPerformAction(element, action)
        return status == .success
    }

    private func isClickableOnScreenFrame(_ frame: CGRect) -> Bool {
        frame.width >= 4 && frame.height >= 4 && frame.minY >= -2 && frame.minY <= 80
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
