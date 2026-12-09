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
        overflowIndicator: OverflowIndicatorInfo?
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

        // 3. If the item has a live on-row frame, send a clean cursor-restoring synthetic click.
        let freshFrame = freshScan.rawItems.first(where: { $0.id == classifiedItem.id })?.cgFrame ?? classifiedItem.item.cgFrame
        if isClickableOnScreenFrame(freshFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(at: center, button: .left) {
                return .openedViaSyntheticClick
            }
        }

        // 4. Last resort for overflow-collapsed items whose AXPress failed:
        //    if the native `«` button is visible and collapsed, toggle it once, re-query the item's live frame, and click it.
        if let overflow = freshScan.overflowIndicator ?? overflowIndicator,
           !overflow.isExpanded,
           isClickableOnScreenFrame(overflow.cgFrame) {
            let overflowCenter = CGPoint(x: overflow.cgFrame.midX, y: overflow.cgFrame.midY)
            if await postRestoringClick(at: overflowCenter, button: .left) {
                try? await Task.sleep(for: .milliseconds(140))
                let expandedScan = await axService.scan()
                if let expandedHandle = expandedScan.elementHandles[classifiedItem.id] {
                    if performAXAction(expandedHandle.raw, action: AXConst.pressAction as CFString) {
                        return .openedViaAXPress
                    }
                    if performAXAction(expandedHandle.raw, action: AXConst.showMenuAction as CFString) {
                        return .openedViaAXShowMenu
                    }
                }
                if let expandedItem = expandedScan.rawItems.first(where: { $0.id == classifiedItem.id }),
                   isClickableOnScreenFrame(expandedItem.cgFrame) {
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
        cachedHandle: UncheckedAXElement?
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
        if isClickableOnScreenFrame(freshFrame) {
            let center = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            if await postRestoringClick(at: center, button: .right) {
                return .openedViaSyntheticClick
            }
        }

        return await triggerPrimaryAction(
            for: classifiedItem,
            cachedHandle: cachedHandle,
            overflowIndicator: freshScan.overflowIndicator
        )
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
