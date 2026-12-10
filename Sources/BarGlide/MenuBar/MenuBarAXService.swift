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
    static let menuBar = "AXMenuBar"
    static let extrasMenuBar = "AXExtrasMenuBar"
    static let children = "AXChildren"
    static let role = "AXRole"
    static let identifier = "AXIdentifier"
    static let title = "AXTitle"
    static let description = "AXDescription"
    static let value = "AXValue"
    static let position = "AXPosition"
    static let size = "AXSize"
    static let frame = "AXFrame"

    static let groupRole = "AXGroup"
    static let hostingViewRole = "AXHostingView"
    static let applicationRole = "AXApplication"
    static let buttonRole = "AXButton"
    static let menuBarItemRole = "AXMenuBarItem"
    static let unknownRole = "AXUnknown"
    static let staticTextRole = "AXStaticText"

    static let pressAction = "AXPress"
    static let showMenuAction = "AXShowMenu"
}

/// Measured horizontal bounds (in global CoreGraphics X) of the active app's menu bar on the left of the notch.
struct FrontmostMenuBarBounds: Equatable, Sendable {
    /// Right edge of ` + ActiveAppName` plus spacing (used in Expanded Mode).
    let compactTitleEndCGX: CGFloat
    /// Right edge of the active app's last menu item (`Ablage ... Hilfe`) plus spacing (used in Passive Mode).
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
    /// visible menus (`Ablage ... Hilfe`, `fullMenusEndCGX`) for the frontmost app on the target display.
    func measureFrontmostAppMenuBounds(
        forDisplayCGFrame displayCGFrame: CGRect,
        notchMinCGX: CGFloat? = nil
    ) async -> FrontmostMenuBarBounds? {
        guard AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }

        let frontPID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let frontPID, frontPID > 0 else { return nil }

        let rightLimitCGX = (notchMinCGX ?? (displayCGFrame.minX + displayCGFrame.width * 0.55)) + 6

        return await Task.detached(priority: .userInitiated) { [self] in
            let appElement = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appElement, 0.12)
            guard let menuBar = self.copyElement(appElement, attribute: AXConst.menuBar as CFString),
                  let children = self.copyElementArray(menuBar, attribute: AXConst.children as CFString),
                  !children.isEmpty else {
                return nil
            }

            var compactMaxX: CGFloat?
            var fullMaxX: CGFloat?

            for (idx, child) in children.prefix(24).enumerated() {
                let frame = self.copyFrame(child)
                guard frame.width >= 4,
                      frame.height >= 10,
                      frame.minX >= displayCGFrame.minX - 6,
                      frame.maxX <= rightLimitCGX else {
                    continue
                }

                if idx < 2 && frame.maxX <= displayCGFrame.minX + 420 {
                    compactMaxX = compactMaxX.map { max($0, frame.maxX) } ?? frame.maxX
                }
                fullMaxX = fullMaxX.map { max($0, frame.maxX) } ?? frame.maxX
            }

            guard let resolvedCompact = compactMaxX ?? fullMaxX else {
                return nil
            }
            let resolvedFull = max(resolvedCompact, fullMaxX ?? resolvedCompact)
            return FrontmostMenuBarBounds(
                compactTitleEndCGX: resolvedCompact + 10,
                fullMenusEndCGX: resolvedFull + 12
            )
        }.value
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
        if let window = selectMenuBarAgentWindow(appElement: appElement, targetDisplayCGFrame: targetDisplayCGFrame) {
            container = window
        } else if let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString) {
            container = extrasBar
        } else {
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        guard let slotElements = copyElementArray(container, attribute: AXConst.children as CFString),
              !slotElements.isEmpty else {
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        var collected: [ScannedHandleItem] = []
        var seenSignatureCounts: [String: Int] = [:]
        var overflowInfo: OverflowIndicatorInfo?
        var overflowHandle: UncheckedAXElement?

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

            if let extracted = extractSlotItem(
                slotElement: slotElement,
                slotIndex: slotIndex,
                agentPID: agent.pid,
                appsByPID: appsByPID,
                excludingPID: excludingPID,
                seenSignatureCounts: &seenSignatureCounts,
                overflowInfo: &overflowInfo,
                overflowHandle: &overflowHandle
            ) {
                collected.append(extracted)
            }
        }

        return AgentScanOutput(
            items: collected,
            overflowIndicator: overflowInfo,
            overflowElement: overflowHandle
        )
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
    }

    private func extractSlotItem(
        slotElement: AXUIElement,
        slotIndex: Int,
        agentPID: pid_t,
        appsByPID: [pid_t: RunningAppDescriptor],
        excludingPID: pid_t,
        seenSignatureCounts: inout [String: Int],
        overflowInfo: inout OverflowIndicatorInfo?,
        overflowHandle: inout UncheckedAXElement?
    ) -> ScannedHandleItem? {
        let outerFrame = copyFrame(slotElement)
        let outerActions = copyActions(slotElement)
        var details = SlotDetails()

        inspectSlotSubtree(slotElement, depth: 0, agentPID: agentPID, details: &details)

        if let foundOverflow = details.overflowFound {
            overflowInfo = foundOverflow.info
            overflowHandle = UncheckedAXElement(foundOverflow.element)
            return nil
        }

        let primaryHandleElement = details.actionableElement ?? slotElement
        let supportsPress = details.supportsPress || outerActions.contains(AXConst.pressAction)
        let supportsShowMenu = details.supportsShowMenu || outerActions.contains(AXConst.showMenuAction)

        guard supportsPress || supportsShowMenu || details.identifier != nil || details.nonAgentPID > 0 else {
            return nil
        }

        // Prefer the outer `AXGroup` slot frame (which captures the true native slot width, e.g. 17×33pt for
        // iStat Menus Disks/Memory whose inner AXButton is only 3pt wide, and preserves exact collapsed maxX alignment).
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

        // Include ownerPID when multiple live instances of the same bundle exist (e.g. 3 OneDrive accounts)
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
            cgFrame: slotFrame,
            isSystemItem: isSystem,
            supportsPress: supportsPress,
            supportsShowMenu: supportsShowMenu,
            discoverySource: .menuBarAgent,
            agentSlotIndex: slotIndex
        )

        let fallbackHandle: UncheckedAXElement? = (details.actionableElement != nil && outerActions.contains(AXConst.pressAction))
            ? UncheckedAXElement(slotElement)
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
        // Never recurse into a hosted `AXApplication` subtree.
        if role == AXConst.applicationRole {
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
