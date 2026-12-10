import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import OSLog

/// Canonical Accessibility attribute, role, and action identifiers as immutable Swift strings
/// (eliminates SDK macro variance and Swift 6 strict-concurrency issues with C globals).
enum AXConst {
    static let windows = "AXWindows"
    static let focusedWindow = "AXFocusedWindow"
    static let focusedUIElement = "AXFocusedUIElement"
    static let menuBar = "AXMenuBar"
    static let extrasMenuBar = "AXExtrasMenuBar"
    static let parent = "AXParent"
    static let children = "AXChildren"
    static let role = "AXRole"
    static let subrole = "AXSubrole"
    static let identifier = "AXIdentifier"
    static let title = "AXTitle"
    static let description = "AXDescription"
    static let value = "AXValue"
    static let enabled = "AXEnabled"
    static let menuItemMarkChar = "AXMenuItemMarkChar"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let frame = "AXFrame"

    static let groupRole = "AXGroup"
    static let hostingViewRole = "AXHostingView"
    static let applicationRole = "AXApplication"
    static let buttonRole = "AXButton"
    static let menuBarRole = "AXMenuBar"
    static let menuBarItemRole = "AXMenuBarItem"
    static let menuRole = "AXMenu"
    static let menuItemRole = "AXMenuItem"
    static let popoverRole = "AXPopover"
    static let unknownRole = "AXUnknown"
    static let staticTextRole = "AXStaticText"

    static let pressAction = "AXPress"
    static let showMenuAction = "AXShowMenu"
    static let cancelAction = "AXCancel"
}

/// Measured horizontal bounds (in global CoreGraphics X) of the active app's menu bar on the left of the notch.
struct FrontmostMenuBarBounds: Equatable, Sendable {
    /// Right edge of ONLY the Apple logo (``) plus small spacing (used in Expanded Mode, matching native macOS 27 `»`).
    let appleLogoEndCGX: CGFloat
    /// Right edge of ` + ActiveAppName` plus spacing.
    let compactTitleEndCGX: CGFloat
    /// Right edge of the active app's last menu item (`Ablage ... Hilfe`) plus spacing (used in optional Passive Mode).
    let fullMenusEndCGX: CGFloat
}

/// Sendable wrapper for CoreFoundation `AXUIElement` handles across structured concurrency boundaries.
struct UncheckedAXElement: @unchecked Sendable {
    let raw: AXUIElement

    init(_ raw: AXUIElement) {
        self.raw = raw
    }
}

/// Snapshot of a running application collected on `@MainActor` before parallel AX scanning.
private struct RunningAppDescriptor: Sendable {
    let pid: pid_t
    let bundleIdentifier: String?
    let localizedName: String
}

/// Complete live AX discovery result pairing pure `BarGlideCore` models with fresh `AXUIElement` handles.
struct MenuBarAXScanResult: Sendable {
    let rawItems: [DiscoveredMenuBarItem]
    let elementHandles: [MenuBarItemID: UncheckedAXElement]
    /// Secondary outer `AXGroup` slot handles from `MenuBarAgent` as a fallback when an inner `AXButton` refuses `AXPress`.
    let slotFallbackHandles: [MenuBarItemID: UncheckedAXElement]
    let overflowIndicator: OverflowIndicatorInfo?
    let overflowElement: UncheckedAXElement?
    let isSessionLocked: Bool
    let isMenuBarAgentRunning: Bool
}

/// Discovers macOS 27 status items via Accessibility (`AXUIElement`) from both:
/// 1. Running applications' `AXExtrasMenuBar` hierarchies (authoritative owner attribution for third-party apps)
/// 2. `com.apple.MenuBarAgent`'s menu bar window for the active display (Apple system extras, live frames, and native `menu-bar-overflow-indicator`)
///
/// Key safeguards against duplicate/leaked items:
/// - Never recurses into `AXApplication` elements (prevents harvesting regular app window buttons as menu bar icons).
/// - Never smears an `AXApplication` sibling's identity across wide multi-item container groups.
/// - Filters `MenuBarAgent` to the target display's menu bar window (`16...64pt` height) and rejects non-menubar frames.
final class MenuBarAXService: Sendable {
    static let menuBarAgentBundleID = "com.apple.MenuBarAgent"

    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "MenuBarAXService")
    private let perAppMessagingTimeoutSeconds: Float = 0.18
    private let maxConcurrentAppScans = 8

    /// Detects whether the macOS user session is locked or showing the screen saver.
    static func isSessionLocked() -> Bool {
        guard let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dictionary["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        if let lockedInt = dictionary["CGSSessionScreenIsLocked"] as? Int, lockedInt != 0 {
            return true
        }
        return false
    }

    /// Lightweight check of `MenuBarAgent`'s native `menu-bar-overflow-indicator` (`«` / `»`) state on a display.
    func probeOverflowIndicator(forDisplayCGFrame targetDisplayCGFrame: CGRect?) async -> OverflowIndicatorInfo? {
        await probeOverflowIndicatorWithElement(forDisplayCGFrame: targetDisplayCGFrame)?.info
    }

    /// Lightweight check returning both `OverflowIndicatorInfo` and its live `AXUIElement` handle for direct `AXPress`.
    func probeOverflowIndicatorWithElement(
        forDisplayCGFrame targetDisplayCGFrame: CGRect?
    ) async -> (info: OverflowIndicatorInfo, element: UncheckedAXElement)? {
        guard AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }

        let agentPID = await MainActor.run {
            NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == Self.menuBarAgentBundleID && !$0.isTerminated })?
                .processIdentifier
        }
        guard let agentPID, agentPID > 0 else { return nil }

        return await Task.detached(priority: .userInitiated) { [self] in
            self.findOverflowIndicatorAndElement(agentPID: agentPID, targetDisplayCGFrame: targetDisplayCGFrame)
        }.value
    }

    /// Measures BOTH the right edge of ` + AppName` (`compactTitleEndCGX`) AND the right edge of all
    /// visible menus (`Ablage ... Hilfe`, `fullMenusEndCGX`) on the SPECIFIC `displayCGFrame`
    /// (works reliably across macOS Separate Spaces even when another display has focus).
    func measureFrontmostAppMenuBounds(
        forDisplayCGFrame displayCGFrame: CGRect,
        notchMinCGX: CGFloat? = nil
    ) async -> FrontmostMenuBarBounds? {
        guard AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }

        let frontPID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        let rightLimitCGX = (notchMinCGX ?? (displayCGFrame.minX + displayCGFrame.width * 0.55)) + 6

        return await Task.detached(priority: .userInitiated) { [self] in
            // 1. Primary path: probe THIS specific display's menu bar directly at its top-left corner
            //    (`` / active app title on that display's Space), which works even when another monitor is focused.
            let sys = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sys, 0.12)
            let probeY = Float(displayCGFrame.minY + min(14, max(6, displayCGFrame.height * 0.5)))

            for offsetX: CGFloat in [20, 56, 95] {
                var hit: AXUIElement?
                let err = AXUIElementCopyElementAtPosition(sys, Float(displayCGFrame.minX + offsetX), probeY, &hit)
                guard err == .success, let hit else { continue }

                if let menuBar = self.resolveEnclosingMenuBar(from: hit),
                   let bounds = self.extractMenuBounds(
                       from: menuBar,
                       displayCGFrame: displayCGFrame,
                       rightLimitCGX: rightLimitCGX
                   ) {
                    return bounds
                }
            }

            // 2. Fallback: query the frontmost application's `AXMenuBar` directly.
            guard let frontPID, frontPID > 0 else { return nil }
            let appElement = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appElement, 0.12)
            guard let menuBar = self.copyElement(appElement, attribute: AXConst.menuBar as CFString) else {
                return nil
            }
            return self.extractMenuBounds(
                from: menuBar,
                displayCGFrame: displayCGFrame,
                rightLimitCGX: rightLimitCGX
            )
        }.value
    }

    private func resolveEnclosingMenuBar(from element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<3 {
            guard let node = current else { return nil }
            let role = copyString(node, attribute: AXConst.role as CFString) ?? ""
            if role == AXConst.menuBarRole {
                return node
            }
            current = copyElement(node, attribute: AXConst.parent as CFString)
        }
        return nil
    }

    private func extractMenuBounds(
        from menuBar: AXUIElement,
        displayCGFrame: CGRect,
        rightLimitCGX: CGFloat
    ) -> FrontmostMenuBarBounds? {
        guard let children = copyElementArray(menuBar, attribute: AXConst.children as CFString),
              !children.isEmpty else {
            return nil
        }

        var appleMaxX: CGFloat?
        var compactMaxX: CGFloat?
        var fullMaxX: CGFloat?

        for (idx, child) in children.prefix(24).enumerated() {
            let frame = copyFrame(child)
            guard frame.width >= 4,
                  frame.height >= 10,
                  frame.height <= 64,
                  frame.minY >= displayCGFrame.minY - 8,
                  frame.maxY <= displayCGFrame.minY + 72,
                  frame.minX >= displayCGFrame.minX - 6,
                  frame.maxX <= rightLimitCGX else {
                continue
            }

            if idx == 0 && frame.maxX <= displayCGFrame.minX + 96 {
                appleMaxX = frame.maxX
            }
            if idx < 2 && frame.maxX <= displayCGFrame.minX + 420 {
                compactMaxX = compactMaxX.map { max($0, frame.maxX) } ?? frame.maxX
            }
            fullMaxX = fullMaxX.map { max($0, frame.maxX) } ?? frame.maxX
        }

        guard let resolvedCompact = compactMaxX ?? fullMaxX else {
            return nil
        }
        let resolvedApple = appleMaxX.map { $0 + 6 } ?? (displayCGFrame.minX + 48)
        let resolvedFull = max(resolvedCompact, fullMaxX ?? resolvedCompact)
        return FrontmostMenuBarBounds(
            appleLogoEndCGX: resolvedApple,
            compactTitleEndCGX: resolvedCompact + 10,
            fullMenusEndCGX: resolvedFull + 12
        )
    }

    /// Measures the right edge (global CoreGraphics X) of the frontmost app's ` + AppName`
    /// items on the menu bar so BarGlide's inline strip never covers the Apple logo or active app title.
    func measureFrontmostAppTitleEndCGX(forDisplayCGFrame displayCGFrame: CGRect) async -> CGFloat? {
        await measureFrontmostAppMenuBounds(forDisplayCGFrame: displayCGFrame)?.compactTitleEndCGX
    }

    /// Scans `MenuBarAgent` (scoped to `targetDisplayCGFrame` when provided).
    /// When `MenuBarAgent` returns live slots (macOS 27), it is treated as authoritative so disabled
    /// third-party apps with phantom `AXExtrasMenuBar` frames are never injected; `AXExtrasMenuBar`
    /// is used only as a fallback when `MenuBarAgent` is unavailable.
    func scan(
        targetDisplayCGFrame: CGRect? = nil,
        excludingSelfPID selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) async -> MenuBarAXScanResult {
        guard AXIsProcessTrusted() else {
            return MenuBarAXScanResult(
                rawItems: [],
                elementHandles: [:],
                slotFallbackHandles: [:],
                overflowIndicator: nil,
                overflowElement: nil,
                isSessionLocked: false,
                isMenuBarAgentRunning: false
            )
        }

        if Self.isSessionLocked() {
            return MenuBarAXScanResult(
                rawItems: [],
                elementHandles: [:],
                slotFallbackHandles: [:],
                overflowIndicator: nil,
                overflowElement: nil,
                isSessionLocked: true,
                isMenuBarAgentRunning: true
            )
        }

        let (agentApp, allApps) = await MainActor.run { () -> (RunningAppDescriptor?, [RunningAppDescriptor]) in
            let workspaceApps = NSWorkspace.shared.runningApplications
            var agent: RunningAppDescriptor?
            var descriptors: [RunningAppDescriptor] = []
            descriptors.reserveCapacity(workspaceApps.count)

            for app in workspaceApps {
                let pid = app.processIdentifier
                guard pid > 0, !app.isTerminated else { continue }
                let name = Self.resolveAppName(app)
                let descriptor = RunningAppDescriptor(
                    pid: pid,
                    bundleIdentifier: app.bundleIdentifier,
                    localizedName: name
                )
                if app.bundleIdentifier == Self.menuBarAgentBundleID {
                    agent = descriptor
                } else if pid != selfPID {
                    descriptors.append(descriptor)
                }
            }
            return (agent, descriptors)
        }

        let appsByPID = Dictionary(uniqueKeysWithValues: allApps.map { ($0.pid, $0) })

        // 1. Scan MenuBarAgent's menu bar window for this display (authoritative on macOS 27).
        let agentResult = await Task.detached(priority: .userInitiated) { [self] in
            self.scanMenuBarAgent(
                agent: agentApp,
                appsByPID: appsByPID,
                targetDisplayCGFrame: targetDisplayCGFrame,
                excludingPID: selfPID
            )
        }.value

        var combinedItems: [DiscoveredMenuBarItem] = []
        var combinedHandles: [MenuBarItemID: UncheckedAXElement] = [:]
        var combinedSlotFallbacks: [MenuBarItemID: UncheckedAXElement] = [:]

        if !agentResult.items.isEmpty {
            // MenuBarAgent is authoritative on macOS 27: do NOT append phantom AXExtrasMenuBar-only apps
            // that macOS System Settings -> Menu Bar has excluded from MenuBarAgent.
            for entry in agentResult.items {
                combinedItems.append(entry.item)
                combinedHandles[entry.item.id] = entry.handle
                if let fallback = entry.slotFallbackHandle {
                    combinedSlotFallbacks[entry.item.id] = fallback
                }
            }
        } else {
            // Fallback for environments where MenuBarAgent returned no window items.
            let extrasResults = await scanRunningAppsExtrasMenuBars(allApps)
            for entry in extrasResults {
                combinedItems.append(entry.item)
                combinedHandles[entry.item.id] = entry.handle
            }
        }

        return MenuBarAXScanResult(
            rawItems: combinedItems,
            elementHandles: combinedHandles,
            slotFallbackHandles: combinedSlotFallbacks,
            overflowIndicator: agentResult.overflowIndicator,
            overflowElement: agentResult.overflowElement,
            isSessionLocked: false,
            isMenuBarAgentRunning: agentApp != nil
        )
    }

    // MARK: - Lightweight Overflow Probe

    private func findOverflowIndicatorAndElement(
        agentPID: pid_t,
        targetDisplayCGFrame: CGRect?
    ) -> (info: OverflowIndicatorInfo, element: UncheckedAXElement)? {
        let appElement = AXUIElementCreateApplication(agentPID)
        AXUIElementSetMessagingTimeout(appElement, perAppMessagingTimeoutSeconds)

        guard let targetWindow = selectMenuBarAgentWindow(
            appElement: appElement,
            targetDisplayCGFrame: targetDisplayCGFrame
        ) else {
            return nil
        }

        var visited = 0
        return searchOverflowNode(targetWindow, depth: 0, visited: &visited)
    }

    private func searchOverflowNode(
        _ element: AXUIElement,
        depth: Int,
        visited: inout Int
    ) -> (info: OverflowIndicatorInfo, element: UncheckedAXElement)? {
        guard depth <= 4, visited < 300 else { return nil }
        visited += 1

        let role = copyString(element, attribute: AXConst.role as CFString) ?? ""
        if role == AXConst.applicationRole {
            return nil
        }

        let identifier = copyString(element, attribute: AXConst.identifier as CFString)
        if OverflowIndicatorInfo.isOverflowIdentifier(identifier) {
            let description = copyString(element, attribute: AXConst.description as CFString)
            let title = copyString(element, attribute: AXConst.title as CFString)
            let frame = copyFrame(element)
            let info = OverflowIndicatorInfo(
                cgFrame: frame,
                axDescription: description ?? title,
                isExpanded: OverflowIndicatorInfo.inferExpanded(
                    identifier: identifier,
                    description: description ?? title
                )
            )
            return (info, UncheckedAXElement(element))
        }

        guard let children = copyElementArray(element, attribute: AXConst.children as CFString) else {
            return nil
        }
        for child in children.prefix(160) {
            if let found = searchOverflowNode(child, depth: depth + 1, visited: &visited) {
                return found
            }
        }
        return nil
    }

    // MARK: - MenuBarAgent Per-Slot Traversal (macOS 27)

    private struct ScannedHandleItem: Sendable {
        let item: DiscoveredMenuBarItem
        let handle: UncheckedAXElement
        let slotFallbackHandle: UncheckedAXElement?
    }

    private struct AgentScanOutput: Sendable {
        let items: [ScannedHandleItem]
        let overflowIndicator: OverflowIndicatorInfo?
        let overflowElement: UncheckedAXElement?
    }

    private func selectMenuBarAgentWindow(
        appElement: AXUIElement,
        targetDisplayCGFrame: CGRect?
    ) -> AXUIElement? {
        guard let windows = copyElementArray(appElement, attribute: AXConst.windows as CFString) else {
            return nil
        }

        var bestMatch: (window: AXUIElement, score: Int, width: CGFloat)?
        for window in windows {
            let frame = copyFrame(window)
            // Skip 0x0 lock-screen windows or unrelated popovers taller than a menu bar.
            guard frame.width >= 100, frame.height >= 16, frame.height <= 64 else {
                continue
            }

            var score = 1
            if let target = targetDisplayCGFrame {
                if frame.intersects(target) {
                    score += 10
                } else {
                    continue
                }
            }

            if let existing = bestMatch {
                if score > existing.score || (score == existing.score && frame.width > existing.width) {
                    bestMatch = (window, score, frame.width)
                }
            } else {
                bestMatch = (window, score, frame.width)
            }
        }
        return bestMatch?.window
    }

    private func scanMenuBarAgent(
        agent: RunningAppDescriptor?,
        appsByPID: [pid_t: RunningAppDescriptor],
        targetDisplayCGFrame: CGRect?,
        excludingPID: pid_t
    ) -> AgentScanOutput {
        guard let agent else {
            logger.debug("com.apple.MenuBarAgent not found among running processes.")
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        let appElement = AXUIElementCreateApplication(agent.pid)
        AXUIElementSetMessagingTimeout(appElement, perAppMessagingTimeoutSeconds)

        // Scan ONLY the single menu bar window for the active display.
        let container: AXUIElement
        let containerFrame: CGRect
        if let window = selectMenuBarAgentWindow(appElement: appElement, targetDisplayCGFrame: targetDisplayCGFrame) {
            container = window
            containerFrame = copyFrame(window)
        } else if let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString) {
            container = extrasBar
            containerFrame = .zero
        } else {
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        guard let slotElements = copyElementArray(container, attribute: AXConst.children as CFString),
              !slotElements.isEmpty else {
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        var rawSlots: [RawAgentSlot] = []
        rawSlots.reserveCapacity(slotElements.count)
        var overflowInfo: OverflowIndicatorInfo?
        var overflowHandle: UncheckedAXElement?

        // Phase A: Collect raw slots and detect macOS 27's native overflow indicator.
        for (slotIndex, slotElement) in slotElements.prefix(160).enumerated() {
            let slotRole = copyString(slotElement, attribute: AXConst.role as CFString) ?? ""
            if slotRole == AXConst.applicationRole {
                continue
            }

            let slotIdentifier = copyString(slotElement, attribute: AXConst.identifier as CFString)
            if OverflowIndicatorInfo.isOverflowIdentifier(slotIdentifier) {
                let desc = copyString(slotElement, attribute: AXConst.description as CFString)
                let title = copyString(slotElement, attribute: AXConst.title as CFString)
                overflowInfo = OverflowIndicatorInfo(
                    cgFrame: copyFrame(slotElement),
                    axDescription: desc ?? title,
                    isExpanded: OverflowIndicatorInfo.inferExpanded(
                        identifier: slotIdentifier,
                        description: desc ?? title
                    )
                )
                overflowHandle = UncheckedAXElement(slotElement)
                continue
            }

            if let parsed = parseRawSlot(
                slotElement: slotElement,
                slotIndex: slotIndex,
                agentPID: agent.pid,
                excludingPID: excludingPID,
                overflowInfo: &overflowInfo,
                overflowHandle: &overflowHandle
            ) {
                rawSlots.append(parsed)
            }
        }

        // Phase B: Enrich inactive-display `[AXApplication]` wrapper slots (where MenuBarAgent omits
        // inner `[AXButton]` metadata until that display becomes active) so `MenuBarItemID`, hover labels,
        // template fallbacks, and cross-display live icon lookup remain 100% consistent across displays.
        if rawSlots.contains(where: { $0.ownerPID > 0 && $0.ownerPID != agent.pid && !$0.details.hasDetailedMetadata }) {
            enrichInactiveSlots(
                &rawSlots,
                appElement: appElement,
                containerFrame: containerFrame,
                agentPID: agent.pid
            )
        }

        // Phase C: Finalize `DiscoveredMenuBarItem` records and handles.
        var collected: [ScannedHandleItem] = []
        collected.reserveCapacity(rawSlots.count)
        var seenSignatureCounts: [String: Int] = [:]

        for rawSlot in rawSlots {
            let finalized = finalizeSlotItem(
                rawSlot,
                agentPID: agent.pid,
                appsByPID: appsByPID,
                seenSignatureCounts: &seenSignatureCounts
            )
            collected.append(finalized)
        }

        // Phase D: Supplement active enabled third-party items culled by macOS 27 `MenuBarAgent`
        // from this narrow display's window, using the widest sibling `MenuBarAgent` window as authority.
        let supplemented = supplementCulledItemsFromWiderSiblingWindow(
            targetItems: collected,
            targetSlotCount: slotElements.count,
            appElement: appElement,
            containerFrame: containerFrame,
            agentPID: agent.pid,
            appsByPID: appsByPID,
            excludingPID: excludingPID
        )
        if !supplemented.isEmpty {
            collected.insert(contentsOf: supplemented, at: 0)
        }

        return AgentScanOutput(
            items: collected,
            overflowIndicator: overflowInfo,
            overflowElement: overflowHandle
        )
    }

    private func supplementCulledItemsFromWiderSiblingWindow(
        targetItems: [ScannedHandleItem],
        targetSlotCount: Int,
        appElement: AXUIElement,
        containerFrame: CGRect,
        agentPID: pid_t,
        appsByPID: [pid_t: RunningAppDescriptor],
        excludingPID: pid_t
    ) -> [ScannedHandleItem] {
        guard containerFrame.width >= 100,
              let windows = copyElementArray(appElement, attribute: AXConst.windows as CFString) else {
            return []
        }

        var bestSibling: (window: AXUIElement, frame: CGRect, slots: [AXUIElement])?
        for window in windows {
            let frame = copyFrame(window)
            guard frame.width >= 100, frame.height >= 16, frame.height <= 64 else { continue }
            let sameWindow = abs(frame.minX - containerFrame.minX) <= 4
                && abs(frame.minY - containerFrame.minY) <= 4
            if sameWindow { continue }

            guard let siblingSlots = copyElementArray(window, attribute: AXConst.children as CFString),
                  siblingSlots.count > targetSlotCount else {
                continue
            }
            if bestSibling == nil || siblingSlots.count > (bestSibling?.slots.count ?? 0) {
                bestSibling = (window, frame, siblingSlots)
            }
        }

        guard let bestSibling else { return [] }

        var siblingRawSlots: [RawAgentSlot] = []
        siblingRawSlots.reserveCapacity(bestSibling.slots.count)
        var ignoredOverflow: OverflowIndicatorInfo?
        var ignoredOverflowHandle: UncheckedAXElement?

        for (slotIndex, slotElement) in bestSibling.slots.prefix(160).enumerated() {
            let role = copyString(slotElement, attribute: AXConst.role as CFString) ?? ""
            if role == AXConst.applicationRole { continue }
            let slotID = copyString(slotElement, attribute: AXConst.identifier as CFString)
            if OverflowIndicatorInfo.isOverflowIdentifier(slotID) { continue }

            if let parsed = parseRawSlot(
                slotElement: slotElement,
                slotIndex: slotIndex,
                agentPID: agentPID,
                excludingPID: excludingPID,
                overflowInfo: &ignoredOverflow,
                overflowHandle: &ignoredOverflowHandle
            ) {
                siblingRawSlots.append(parsed)
            }
        }

        if siblingRawSlots.contains(where: { $0.ownerPID > 0 && $0.ownerPID != agentPID && !$0.details.hasDetailedMetadata }) {
            enrichInactiveSlots(
                &siblingRawSlots,
                appElement: appElement,
                containerFrame: bestSibling.frame,
                agentPID: agentPID
            )
        }

        var siblingCollected: [ScannedHandleItem] = []
        siblingCollected.reserveCapacity(siblingRawSlots.count)
        var siblingSignatures: [String: Int] = [:]
        for rawSlot in siblingRawSlots {
            siblingCollected.append(
                finalizeSlotItem(
                    rawSlot,
                    agentPID: agentPID,
                    appsByPID: appsByPID,
                    seenSignatureCounts: &siblingSignatures
                )
            )
        }

        siblingCollected.sort { lhs, rhs in
            if abs(lhs.item.cgFrame.minX - rhs.item.cgFrame.minX) > 1 {
                return lhs.item.cgFrame.minX < rhs.item.cgFrame.minX
            }
            return (lhs.item.agentSlotIndex ?? 0) < (rhs.item.agentSlotIndex ?? 0)
        }

        let culledItems = CulledItemMatcher.findCulledItems(
            targetItems: targetItems.map(\.item),
            siblingItems: siblingCollected.map(\.item)
        )
        guard !culledItems.isEmpty else { return [] }

        let handlesByID = Dictionary(
            siblingCollected.map { ($0.item.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let targetBarHeight = containerFrame.height > 0 ? containerFrame.height : 33
        var result: [ScannedHandleItem] = []
        result.reserveCapacity(culledItems.count)

        for (idx, culled) in culledItems.enumerated() {
            guard let donor = handlesByID[culled.id] else { continue }
            let offRowFrame = CGRect(
                x: -10_000,
                y: -10_000,
                width: max(20, donor.item.cgFrame.width),
                height: targetBarHeight
            )
            let supplementedItem = DiscoveredMenuBarItem(
                id: donor.item.id,
                ownerPID: donor.item.ownerPID,
                bundleIdentifier: donor.item.bundleIdentifier,
                ownerName: donor.item.ownerName,
                title: donor.item.title,
                axDescription: donor.item.axDescription,
                axIdentifier: donor.item.axIdentifier,
                cgFrame: offRowFrame,
                isSystemItem: false,
                supportsPress: donor.item.supportsPress,
                supportsShowMenu: donor.item.supportsShowMenu,
                discoverySource: .menuBarAgent,
                agentSlotIndex: -(culledItems.count - idx),
                donorOnScreenCGFrame: donor.item.cgFrame
            )
            result.append(
                ScannedHandleItem(
                    item: supplementedItem,
                    handle: donor.handle,
                    slotFallbackHandle: donor.slotFallbackHandle
                )
            )
        }

        return result
    }

    private struct SlotDetails {
        var actionableElement: AXUIElement?
        var supportsPress: Bool = false
        var supportsShowMenu: Bool = false
        var nonAgentPID: pid_t = 0
        var identifier: String?
        var title: String?
        var description: String?
        var valueString: String?
        var innerFrame: CGRect = .zero
        var overflowFound: (info: OverflowIndicatorInfo, element: AXUIElement)?

        var hasDetailedMetadata: Bool {
            identifier != nil || title != nil || description != nil || valueString != nil || actionableElement != nil
        }
    }

    private struct RawAgentSlot {
        let slotElement: AXUIElement
        let slotIndex: Int
        let outerActions: Set<String>
        let slotFrame: CGRect
        let ownerPID: pid_t
        let supportsPress: Bool
        let supportsShowMenu: Bool
        var details: SlotDetails
    }

    private func parseRawSlot(
        slotElement: AXUIElement,
        slotIndex: Int,
        agentPID: pid_t,
        excludingPID: pid_t,
        overflowInfo: inout OverflowIndicatorInfo?,
        overflowHandle: inout UncheckedAXElement?
    ) -> RawAgentSlot? {
        let outerFrame = copyFrame(slotElement)
        let outerActions = copyActions(slotElement)
        var details = SlotDetails()

        inspectSlotSubtree(slotElement, depth: 0, agentPID: agentPID, details: &details)

        if let foundOverflow = details.overflowFound {
            overflowInfo = foundOverflow.info
            overflowHandle = UncheckedAXElement(foundOverflow.element)
            return nil
        }

        let supportsPress = details.supportsPress || outerActions.contains(AXConst.pressAction)
        let supportsShowMenu = details.supportsShowMenu || outerActions.contains(AXConst.showMenuAction)

        guard supportsPress || supportsShowMenu || details.identifier != nil || details.nonAgentPID > 0 else {
            return nil
        }

        // Prefer the outer `AXGroup` slot frame (which captures the true native slot width, e.g. 17×33pt for
        // narrow inner AXButtons, and preserves exact collapsed maxX alignment).
        let slotFrame: CGRect
        if outerFrame.width >= 6 && outerFrame.width <= MenuBarItemClassifier.maxPlausibleIconWidth
            && outerFrame.height >= 8 && outerFrame.height <= MenuBarItemClassifier.maxPlausibleIconHeight {
            slotFrame = outerFrame
        } else if details.innerFrame.width >= 4 && details.innerFrame.width <= MenuBarItemClassifier.maxPlausibleIconWidth
            && details.innerFrame.height >= 4 && details.innerFrame.height <= MenuBarItemClassifier.maxPlausibleIconHeight {
            slotFrame = details.innerFrame
        } else {
            return nil
        }

        let ownerPID: pid_t = details.nonAgentPID > 0 ? details.nonAgentPID : copyPID(slotElement)
        if ownerPID == excludingPID {
            return nil
        }

        return RawAgentSlot(
            slotElement: slotElement,
            slotIndex: slotIndex,
            outerActions: outerActions,
            slotFrame: slotFrame,
            ownerPID: ownerPID,
            supportsPress: supportsPress,
            supportsShowMenu: supportsShowMenu,
            details: details
        )
    }

    private func enrichInactiveSlots(
        _ rawSlots: inout [RawAgentSlot],
        appElement: AXUIElement,
        containerFrame: CGRect,
        agentPID: pid_t
    ) {
        // Tier 1: Match against any sibling MenuBarAgent window (e.g. the currently active monitor)
        // whose slots expose materialized `[AXButton]` metadata in identical left-to-right order.
        let siblingDonors = collectSiblingWindowDonorMetadata(
            appElement: appElement,
            excludingContainerFrame: containerFrame,
            agentPID: agentPID
        )
        if !siblingDonors.isEmpty {
            applyDonorMetadata(siblingDonors, to: &rawSlots, agentPID: agentPID, widthTolerance: 4.0)
        }

        // Tier 2: Fallback to each still-unenriched process's own `AXExtrasMenuBar` (handles single-display edge cases).
        var remainingPIDs: [pid_t] = []
        var seenPIDs: Set<pid_t> = []
        for slot in rawSlots where slot.ownerPID > 0 && slot.ownerPID != agentPID && !slot.details.hasDetailedMetadata {
            if seenPIDs.insert(slot.ownerPID).inserted {
                remainingPIDs.append(slot.ownerPID)
            }
        }
        if !remainingPIDs.isEmpty {
            let extrasDonors = collectAppExtrasDonorMetadata(forPIDs: remainingPIDs)
            if !extrasDonors.isEmpty {
                applyDonorMetadata(extrasDonors, to: &rawSlots, agentPID: agentPID, widthTolerance: 16.0)
            }
        }
    }

    private func applyDonorMetadata(
        _ donors: [SlotDonorMetadata],
        to rawSlots: inout [RawAgentSlot],
        agentPID: pid_t,
        widthTolerance: CGFloat
    ) {
        let targets: [SlotTargetDescriptor] = rawSlots.compactMap { slot in
            guard slot.ownerPID > 0 && slot.ownerPID != agentPID else { return nil }
            return SlotTargetDescriptor(
                slotIndex: slot.slotIndex,
                ownerPID: slot.ownerPID,
                slotWidth: slot.slotFrame.width,
                hasDetailedMetadata: slot.details.hasDetailedMetadata
            )
        }

        let matched = SlotMetadataMatcher.match(
            targets: targets,
            donors: donors,
            widthTolerance: widthTolerance
        )
        guard !matched.isEmpty else { return }

        for index in rawSlots.indices {
            guard let donor = matched[rawSlots[index].slotIndex] else { continue }
            if rawSlots[index].details.identifier == nil {
                rawSlots[index].details.identifier = donor.axIdentifier
            }
            if rawSlots[index].details.title == nil {
                rawSlots[index].details.title = donor.title
            }
            if rawSlots[index].details.description == nil {
                rawSlots[index].details.description = donor.axDescription
            }
            if rawSlots[index].details.valueString == nil {
                rawSlots[index].details.valueString = donor.valueString
            }
        }
    }

    private func collectSiblingWindowDonorMetadata(
        appElement: AXUIElement,
        excludingContainerFrame: CGRect,
        agentPID: pid_t
    ) -> [SlotDonorMetadata] {
        guard let windows = copyElementArray(appElement, attribute: AXConst.windows as CFString) else {
            return []
        }

        for window in windows {
            let frame = copyFrame(window)
            guard frame.width >= 100, frame.height >= 16, frame.height <= 64 else {
                continue
            }
            let sameWindow = abs(frame.minX - excludingContainerFrame.minX) <= 4
                && abs(frame.minY - excludingContainerFrame.minY) <= 4
            if sameWindow {
                continue
            }

            guard let siblingSlots = copyElementArray(window, attribute: AXConst.children as CFString),
                  !siblingSlots.isEmpty else {
                continue
            }

            var keyedDonors: [(sortX: CGFloat, slotIndex: Int, donor: SlotDonorMetadata)] = []
            for (slotIndex, slotElement) in siblingSlots.prefix(160).enumerated() {
                let role = copyString(slotElement, attribute: AXConst.role as CFString) ?? ""
                if role == AXConst.applicationRole { continue }

                var details = SlotDetails()
                inspectSlotSubtree(slotElement, depth: 0, agentPID: agentPID, details: &details)
                if details.overflowFound != nil { continue }

                let ownerPID = details.nonAgentPID
                guard ownerPID > 0 && ownerPID != agentPID && details.hasDetailedMetadata else {
                    continue
                }

                let outerFrame = copyFrame(slotElement)
                let width = outerFrame.width >= 6 ? outerFrame.width : details.innerFrame.width
                let sortX = outerFrame.width >= 6 ? outerFrame.minX : CGFloat(slotIndex)
                let donor = SlotDonorMetadata(
                    ownerPID: ownerPID,
                    slotWidth: width,
                    axIdentifier: details.identifier,
                    title: details.title,
                    axDescription: details.description,
                    valueString: details.valueString
                )
                keyedDonors.append((sortX: sortX, slotIndex: slotIndex, donor: donor))
            }

            if !keyedDonors.isEmpty {
                return keyedDonors
                    .sorted { lhs, rhs in
                        if abs(lhs.sortX - rhs.sortX) > 1 {
                            return lhs.sortX < rhs.sortX
                        }
                        return lhs.slotIndex < rhs.slotIndex
                    }
                    .map(\.donor)
            }
        }
        return []
    }

    private func collectAppExtrasDonorMetadata(forPIDs pids: [pid_t]) -> [SlotDonorMetadata] {
        var donors: [SlotDonorMetadata] = []
        for pid in pids {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, perAppMessagingTimeoutSeconds)
            guard let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString),
                  let children = copyElementArray(extrasBar, attribute: AXConst.children as CFString),
                  !children.isEmpty else {
                continue
            }

            var entries: [(sortX: CGFloat, index: Int, donor: SlotDonorMetadata)] = []
            for (idx, child) in children.prefix(24).enumerated() {
                let role = copyString(child, attribute: AXConst.role as CFString) ?? ""
                if role == AXConst.applicationRole { continue }

                let target = resolveActionableChildIfNeeded(child, role: role)
                let identifier = copyString(target, attribute: AXConst.identifier as CFString)
                    ?? copyString(child, attribute: AXConst.identifier as CFString)
                if OverflowIndicatorInfo.isOverflowIdentifier(identifier) { continue }

                let title = copyString(target, attribute: AXConst.title as CFString)
                    ?? copyString(child, attribute: AXConst.title as CFString)
                let description = copyString(target, attribute: AXConst.description as CFString)
                    ?? copyString(child, attribute: AXConst.description as CFString)
                let valueStr = copyString(target, attribute: AXConst.value as CFString)
                    ?? copyString(child, attribute: AXConst.value as CFString)
                var frame = copyFrame(target)
                if frame == .zero { frame = copyFrame(child) }

                let estimatedOuterWidth: CGFloat = frame.width > 0 ? (frame.width + 14) : 36
                let sortX: CGFloat = frame.width > 0 ? frame.minX : CGFloat(idx)
                entries.append((
                    sortX: sortX,
                    index: idx,
                    donor: SlotDonorMetadata(
                        ownerPID: pid,
                        slotWidth: estimatedOuterWidth,
                        axIdentifier: identifier,
                        title: title,
                        axDescription: description,
                        valueString: valueStr
                    )
                ))
            }

            entries.sort { lhs, rhs in
                if abs(lhs.sortX - rhs.sortX) > 1 {
                    return lhs.sortX < rhs.sortX
                }
                return lhs.index < rhs.index
            }
            donors.append(contentsOf: entries.map(\.donor))
        }
        return donors
    }

    /// Deep fallback lookup locating an application's own `AXExtrasMenuBar` actionable item
    /// when a status item on an inactive display cannot be triggered via `MenuBarAgent`.
    func findAppExtrasActionableElement(
        ownerPID: pid_t,
        axIdentifier: String?,
        occurrenceInPID: Int
    ) async -> UncheckedAXElement? {
        guard ownerPID > 0, AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }
        return await Task.detached(priority: .userInitiated) { [self] in
            let appElement = AXUIElementCreateApplication(ownerPID)
            AXUIElementSetMessagingTimeout(appElement, self.perAppMessagingTimeoutSeconds)
            guard let extrasBar = self.copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString),
                  let children = self.copyElementArray(extrasBar, attribute: AXConst.children as CFString),
                  !children.isEmpty else {
                return nil
            }

            var resolved: [(sortX: CGFloat, idx: Int, id: String?, element: AXUIElement)] = []
            for (idx, child) in children.prefix(24).enumerated() {
                let role = self.copyString(child, attribute: AXConst.role as CFString) ?? ""
                if role == AXConst.applicationRole { continue }
                let target = self.resolveActionableChildIfNeeded(child, role: role)
                let id = self.copyString(target, attribute: AXConst.identifier as CFString)
                    ?? self.copyString(child, attribute: AXConst.identifier as CFString)
                if OverflowIndicatorInfo.isOverflowIdentifier(id) { continue }
                var frame = self.copyFrame(target)
                if frame == .zero { frame = self.copyFrame(child) }
                resolved.append((sortX: frame.width > 0 ? frame.minX : CGFloat(idx), idx: idx, id: id, element: target))
            }

            resolved.sort { lhs, rhs in
                if abs(lhs.sortX - rhs.sortX) > 1 {
                    return lhs.sortX < rhs.sortX
                }
                return lhs.idx < rhs.idx
            }

            if let axIdentifier, !axIdentifier.isEmpty,
               let exact = resolved.first(where: { $0.id == axIdentifier }) {
                return UncheckedAXElement(exact.element)
            }
            if resolved.indices.contains(occurrenceInPID) {
                return UncheckedAXElement(resolved[occurrenceInPID].element)
            }
            return resolved.first.map { UncheckedAXElement($0.element) }
        }.value
    }

    private func finalizeSlotItem(
        _ rawSlot: RawAgentSlot,
        agentPID: pid_t,
        appsByPID: [pid_t: RunningAppDescriptor],
        seenSignatureCounts: inout [String: Int]
    ) -> ScannedHandleItem {
        let details = rawSlot.details
        let primaryHandleElement = details.actionableElement ?? rawSlot.slotElement
        let ownerPID = rawSlot.ownerPID

        let resolvedApp = (ownerPID > 0 && ownerPID != agentPID) ? appsByPID[ownerPID] : nil
        let identifier = details.identifier
        let isSystem = (resolvedApp == nil)
            || (resolvedApp?.bundleIdentifier == Self.menuBarAgentBundleID)
            || (resolvedApp?.bundleIdentifier == "com.apple.controlcenter")
            || (identifier?.hasPrefix("com.apple.menuextra.") == true)
            || (identifier?.hasPrefix("live-activity-pill-") == true)

        let ownerBundle = resolvedApp?.bundleIdentifier ?? (isSystem ? Self.menuBarAgentBundleID : nil)
        let ownerName = resolvedApp?.localizedName
            ?? SystemItemSymbolMapper.localizedName(forIdentifier: identifier)
            ?? (isSystem ? "System" : (details.description ?? details.title ?? "App"))

        let cleanTitle = Self.flattenNewlines(details.title ?? details.valueString)
        let cleanDesc = Self.flattenNewlines(details.description)
        let cleanIdentifier = Self.flattenNewlines(identifier)

        // Include ownerPID when multiple live instances of the same bundle exist (e.g. multiple cloud accounts)
        // so IDs remain distinct and stable even if titles temporarily match.
        let pidKey = (ownerPID > 0 && ownerPID != agentPID) ? "#pid\(ownerPID)" : ""
        let sigKey = "\(ownerBundle ?? ownerName)\(pidKey)|\(cleanIdentifier ?? "")|\(cleanTitle ?? cleanDesc ?? "")"
        let occurrence = seenSignatureCounts[sigKey, default: 0]
        seenSignatureCounts[sigKey] = occurrence + 1

        let idOwnerComponent = (ownerPID > 0 && ownerPID != agentPID && ownerBundle == "com.microsoft.OneDrive")
            ? "\(ownerBundle ?? ownerName):pid\(ownerPID)"
            : ownerBundle

        let itemID = MenuBarItemID(
            bundleIdentifier: idOwnerComponent,
            ownerName: ownerName,
            axIdentifier: cleanIdentifier,
            title: cleanDesc ?? cleanTitle,
            occurrenceIndex: occurrence
        )

        let discovered = DiscoveredMenuBarItem(
            id: itemID,
            ownerPID: ownerPID,
            bundleIdentifier: ownerBundle,
            ownerName: ownerName,
            title: cleanTitle,
            axDescription: cleanDesc,
            axIdentifier: cleanIdentifier,
            cgFrame: rawSlot.slotFrame,
            isSystemItem: isSystem,
            supportsPress: rawSlot.supportsPress,
            supportsShowMenu: rawSlot.supportsShowMenu,
            discoverySource: .menuBarAgent,
            agentSlotIndex: rawSlot.slotIndex
        )

        let fallbackHandle: UncheckedAXElement? = (details.actionableElement != nil && rawSlot.outerActions.contains(AXConst.pressAction))
            ? UncheckedAXElement(rawSlot.slotElement)
            : nil

        return ScannedHandleItem(
            item: discovered,
            handle: UncheckedAXElement(primaryHandleElement),
            slotFallbackHandle: fallbackHandle
        )
    }

    private func inspectSlotSubtree(
        _ element: AXUIElement,
        depth: Int,
        agentPID: pid_t,
        details: inout SlotDetails
    ) {
        guard depth <= 3 else { return }

        let role = copyString(element, attribute: AXConst.role as CFString) ?? ""
        // Never recurse into a hosted `AXApplication` subtree, but DO record its owning PID
        // (macOS 27 wraps third-party slots on inactive secondary displays in `[AXApplication pid=<appPID>]`).
        if role == AXConst.applicationRole {
            let pid = copyPID(element)
            if pid > 0 && pid != agentPID && details.nonAgentPID == 0 {
                details.nonAgentPID = pid
            }
            return
        }

        let identifier = copyString(element, attribute: AXConst.identifier as CFString)
        let title = copyString(element, attribute: AXConst.title as CFString)
        let description = copyString(element, attribute: AXConst.description as CFString)
        let valueStr = copyString(element, attribute: AXConst.value as CFString)

        if OverflowIndicatorInfo.isOverflowIdentifier(identifier) {
            let info = OverflowIndicatorInfo(
                cgFrame: copyFrame(element),
                axDescription: description ?? title,
                isExpanded: OverflowIndicatorInfo.inferExpanded(
                    identifier: identifier,
                    description: description ?? title
                )
            )
            details.overflowFound = (info, element)
            return
        }

        let pid = copyPID(element)
        if pid > 0 && pid != agentPID && details.nonAgentPID == 0 {
            details.nonAgentPID = pid
        }

        let actions = copyActions(element)
        let isActionableRole = (role == AXConst.buttonRole || role == AXConst.menuBarItemRole)
        if isActionableRole && (actions.contains(AXConst.pressAction) || actions.contains(AXConst.showMenuAction)) {
            if details.actionableElement == nil {
                details.actionableElement = element
                details.supportsPress = details.supportsPress || actions.contains(AXConst.pressAction)
                details.supportsShowMenu = details.supportsShowMenu || actions.contains(AXConst.showMenuAction)
                let frame = copyFrame(element)
                if frame.width >= 2 && frame.height >= 2 {
                    details.innerFrame = frame
                }
            }
            if details.identifier == nil, let identifier {
                details.identifier = identifier
            }
            if details.description == nil, let description {
                details.description = description
            }
            if details.title == nil, let title {
                details.title = title
            }
            if details.valueString == nil, let valueStr {
                details.valueString = valueStr
            }
        } else {
            // Capture rich readout metadata from sibling AXUnknown / AXStaticText nodes
            // (e.g. iStat Menus `AXUnknown` title = "Gesamtleistung 34 W, CPU 71°", Live Activity static text).
            if details.identifier == nil, let identifier {
                details.identifier = identifier
            }
            if details.title == nil, let title, (role == AXConst.unknownRole || role == AXConst.staticTextRole || depth == 0) {
                details.title = title
            }
            if details.description == nil, let description, depth <= 2 {
                details.description = description
            }
            if details.valueString == nil, let valueStr {
                details.valueString = valueStr
            }
        }

        guard let children = copyElementArray(element, attribute: AXConst.children as CFString) else {
            return
        }
        for child in children.prefix(12) {
            inspectSlotSubtree(child, depth: depth + 1, agentPID: agentPID, details: &details)
            if details.overflowFound != nil {
                return
            }
        }
    }

    private static func flattenNewlines(_ value: String?) -> String? {
        guard let value else { return nil }
        let flattened = value
            .replacingOccurrences(of: "\r\n", with: " — ")
            .replacingOccurrences(of: "\n", with: " — ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flattened.isEmpty ? nil : flattened
    }

    // MARK: - Parallel Per-App AXExtrasMenuBar Scan

    private func scanRunningAppsExtrasMenuBars(_ apps: [RunningAppDescriptor]) async -> [ScannedHandleItem] {
        guard !apps.isEmpty else { return [] }

        return await withTaskGroup(of: [ScannedHandleItem].self, returning: [ScannedHandleItem].self) { group in
            var nextIndex = 0
            let initialBatch = min(maxConcurrentAppScans, apps.count)

            while nextIndex < initialBatch {
                let app = apps[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    self.scanSingleAppExtrasMenuBar(app)
                }
            }

            var allResults: [ScannedHandleItem] = []
            for await appItems in group {
                allResults.append(contentsOf: appItems)
                if nextIndex < apps.count {
                    let app = apps[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in
                        self.scanSingleAppExtrasMenuBar(app)
                    }
                }
            }
            return allResults
        }
    }

    private func scanSingleAppExtrasMenuBar(_ app: RunningAppDescriptor) -> [ScannedHandleItem] {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appElement, perAppMessagingTimeoutSeconds)

        guard let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString),
              let children = copyElementArray(extrasBar, attribute: AXConst.children as CFString),
              !children.isEmpty else {
            return []
        }

        var items: [ScannedHandleItem] = []
        var seenKeyCounts: [String: Int] = [:]

        for child in children.prefix(24) {
            let role = copyString(child, attribute: AXConst.role as CFString) ?? ""
            if role == AXConst.applicationRole {
                continue
            }

            let identifier = copyString(child, attribute: AXConst.identifier as CFString)
            if OverflowIndicatorInfo.isOverflowIdentifier(identifier) {
                continue
            }

            let targetElement = resolveActionableChildIfNeeded(child, role: role)
            let targetIdentifier = copyString(targetElement, attribute: AXConst.identifier as CFString) ?? identifier
            let title = copyString(targetElement, attribute: AXConst.title as CFString)
                ?? copyString(child, attribute: AXConst.title as CFString)
            let description = copyString(targetElement, attribute: AXConst.description as CFString)
                ?? copyString(child, attribute: AXConst.description as CFString)

            var frame = copyFrame(targetElement)
            if frame == .zero {
                frame = copyFrame(child)
            }
            if frame != .zero,
               (frame.height > MenuBarItemClassifier.maxPlausibleIconHeight || frame.width > MenuBarItemClassifier.maxPlausibleIconWidth) {
                continue
            }

            let actions = copyActions(targetElement)
            let supportsPress = actions.contains(AXConst.pressAction)
            let supportsShowMenu = actions.contains(AXConst.showMenuAction)
            let isSystem = app.bundleIdentifier == "com.apple.controlcenter"
                || app.bundleIdentifier == Self.menuBarAgentBundleID
                || (targetIdentifier?.hasPrefix("com.apple.menuextra.") == true)

            let dedupSignature = "\(targetIdentifier ?? "")|\(title ?? "")|\(description ?? "")"
            let occurrence = seenKeyCounts[dedupSignature, default: 0]
            seenKeyCounts[dedupSignature] = occurrence + 1

            let itemID = MenuBarItemID(
                bundleIdentifier: app.bundleIdentifier,
                ownerName: app.localizedName,
                axIdentifier: targetIdentifier,
                title: title ?? description,
                occurrenceIndex: occurrence
            )

            let discovered = DiscoveredMenuBarItem(
                id: itemID,
                ownerPID: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                ownerName: app.localizedName,
                title: title,
                axDescription: description,
                axIdentifier: targetIdentifier,
                cgFrame: frame,
                isSystemItem: isSystem,
                supportsPress: supportsPress,
                supportsShowMenu: supportsShowMenu,
                discoverySource: .extrasMenuBar
            )
            items.append(ScannedHandleItem(item: discovered, handle: UncheckedAXElement(targetElement), slotFallbackHandle: nil))
        }
        return items
    }

    private func resolveActionableChildIfNeeded(_ element: AXUIElement, role: String) -> AXUIElement {
        let actions = copyActions(element)
        if actions.contains(AXConst.pressAction) || actions.contains(AXConst.showMenuAction) {
            return element
        }
        if role == AXConst.groupRole || role == AXConst.hostingViewRole,
           let children = copyElementArray(element, attribute: AXConst.children as CFString) {
            for child in children.prefix(4) {
                let childRole = copyString(child, attribute: AXConst.role as CFString) ?? ""
                if childRole == AXConst.applicationRole { continue }
                let childActions = copyActions(child)
                if childActions.contains(AXConst.pressAction) || childActions.contains(AXConst.showMenuAction) {
                    return child
                }
            }
        }
        return element
    }

    /// Produces a compact diagnostic summary for troubleshooting macOS 27 `MenuBarAgent` scans.
    static func buildDiagnosticSummary(snapshot: DisplayMenuBarSnapshot?) -> String {
        guard let snapshot else {
            return "BarGlide Diagnose: Noch kein Snapshot vorhanden."
        }
        var lines: [String] = []
        lines.append("Display: \(snapshot.geometry.localizedName) (Notch: \(snapshot.geometry.hasNotch), BarHeight: \(Int(snapshot.geometry.menuBarHeight))pt)")
        if let left = snapshot.geometry.cgLeftOfNotchRect {
            lines.append("LeftOfNotch (CG): x=\(Int(left.minX))..\(Int(left.maxX)) w=\(Int(left.width))")
        }
        lines.append("RightOfNotch (CG): x=\(Int(snapshot.geometry.cgRightOfNotchRect.minX))..\(Int(snapshot.geometry.cgRightOfNotchRect.maxX)) w=\(Int(snapshot.geometry.cgRightOfNotchRect.width))")
        if let overflow = snapshot.overflowIndicator {
            let of = overflow.cgFrame
            lines.append("OverflowIndicator: expanded=\(overflow.isExpanded) frame=(\(Int(of.minX)),\(Int(of.minY)),\(Int(of.width))x\(Int(of.height))) desc=\(overflow.axDescription ?? "-")")
        } else {
            lines.append("OverflowIndicator: nil")
        }
        lines.append("Items total=\(snapshot.allItems.count) | rightOfNotch=\(snapshot.visibleRightOfNotchItems.count) | scrollable=\(snapshot.scrollableItems.count)")
        for item in snapshot.allItems {
            let f = item.item.cgFrame
            lines.append(" - [\(item.placement.rawValue)] \(item.item.ownerName) | label=\(item.item.displayName) | src=\(item.item.discoverySource.rawValue) | axID=\(item.item.axIdentifier ?? "-") | frame=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)))")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Low-Level AX Helpers

    private static func resolveAppName(_ app: NSRunningApplication) -> String {
        if let localized = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !localized.isEmpty {
            return localized
        }
        if let url = app.bundleURL {
            return url.deletingPathExtension().lastPathComponent
        }
        return app.bundleIdentifier ?? "App"
    }

    private func copyPID(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        let status = AXUIElementGetPid(element, &pid)
        return status == .success ? pid : 0
    }

    private func copyString(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let string = value as? String else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func copyElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let ref = value, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private func copyElementArray(_ element: AXUIElement, attribute: CFString) -> [AXUIElement]? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let array = value as? [AXUIElement] else {
            return nil
        }
        return array
    }

    private func copyActions(_ element: AXUIElement) -> Set<String> {
        var names: CFArray?
        let status = AXUIElementCopyActionNames(element, &names)
        guard status == .success, let list = names as? [String] else {
            return []
        }
        return Set(list)
    }

    private func copyFrame(_ element: AXUIElement) -> CGRect {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?

        let posStatus = AXUIElementCopyAttributeValue(element, AXConst.position as CFString, &positionRef)
        let sizeStatus = AXUIElementCopyAttributeValue(element, AXConst.size as CFString, &sizeRef)

        if posStatus == .success,
           sizeStatus == .success,
           let posVal = positionRef,
           let sizeVal = sizeRef,
           CFGetTypeID(posVal) == AXValueGetTypeID(),
           CFGetTypeID(sizeVal) == AXValueGetTypeID() {
            let axPos = unsafeDowncast(posVal, to: AXValue.self)
            let axSize = unsafeDowncast(sizeVal, to: AXValue.self)
            var origin = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(axPos, .cgPoint, &origin),
               AXValueGetValue(axSize, .cgSize, &size) {
                return CGRect(origin: origin, size: size)
            }
        }

        var frameRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, AXConst.frame as CFString, &frameRef) == .success,
           let frameVal = frameRef,
           CFGetTypeID(frameVal) == AXValueGetTypeID() {
            let axRect = unsafeDowncast(frameVal, to: AXValue.self)
            var rect = CGRect.zero
            if AXValueGetValue(axRect, .cgRect, &rect) {
                return rect
            }
        }

        return .zero
    }
}
