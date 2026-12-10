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
    static let position = "AXPosition"
    static let size = "AXSize"
    static let frame = "AXFrame"

    static let groupRole = "AXGroup"
    static let hostingViewRole = "AXHostingView"
    static let applicationRole = "AXApplication"
    static let buttonRole = "AXButton"
    static let menuBarItemRole = "AXMenuBarItem"

    static let pressAction = "AXPress"
    static let showMenuAction = "AXShowMenu"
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

    /// Lightweight check of `MenuBarAgent`'s native `menu-bar-overflow-indicator` (`«`) state on a display.
    func probeOverflowIndicator(forDisplayCGFrame targetDisplayCGFrame: CGRect?) async -> OverflowIndicatorInfo? {
        guard AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }

        let agentPID = await MainActor.run {
            NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == Self.menuBarAgentBundleID && !$0.isTerminated })?
                .processIdentifier
        }
        guard let agentPID, agentPID > 0 else { return nil }

        return await Task.detached(priority: .userInitiated) { [self] in
            self.findOverflowIndicatorOnly(agentPID: agentPID, targetDisplayCGFrame: targetDisplayCGFrame)
        }.value
    }

    /// Measures the right edge (global CoreGraphics X) of the frontmost app's ` + AppName`
    /// items on the menu bar so BarGlide's inline strip never covers the Apple logo or active app title.
    func measureFrontmostAppTitleEndCGX(forDisplayCGFrame displayCGFrame: CGRect) async -> CGFloat? {
        guard AXIsProcessTrusted(), !Self.isSessionLocked() else { return nil }

        let frontPID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard let frontPID, frontPID > 0 else { return nil }

        return await Task.detached(priority: .userInitiated) { [self] in
            let appElement = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(appElement, 0.12)
            guard let menuBar = self.copyElement(appElement, attribute: AXConst.menuBar as CFString),
                  let children = self.copyElementArray(menuBar, attribute: AXConst.children as CFString),
                  !children.isEmpty else {
                return nil
            }

            // Index 0 = Apple menu (``), Index 1 = active application title (e.g. "Systemeinstellungen").
            var maxTitleX: CGFloat?
            for child in children.prefix(2) {
                let frame = self.copyFrame(child)
                guard frame.width >= 4,
                      frame.height >= 10,
                      frame.minX >= displayCGFrame.minX - 6,
                      frame.maxX <= displayCGFrame.minX + 420 else {
                    continue
                }
                if let current = maxTitleX {
                    maxTitleX = max(current, frame.maxX)
                } else {
                    maxTitleX = frame.maxX
                }
            }
            return maxTitleX.map { $0 + 12 }
        }.value
    }

    /// Scans `MenuBarAgent` (scoped to `targetDisplayCGFrame` when provided) and running apps' `AXExtrasMenuBar`.
    func scan(
        targetDisplayCGFrame: CGRect? = nil,
        excludingSelfPID selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) async -> MenuBarAXScanResult {
        guard AXIsProcessTrusted() else {
            return MenuBarAXScanResult(
                rawItems: [],
                elementHandles: [:],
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

        // 1. Scan MenuBarAgent's menu bar window for this display (system items, live slots, overflow button).
        let agentResult = await Task.detached(priority: .userInitiated) { [self] in
            self.scanMenuBarAgent(
                agent: agentApp,
                appsByPID: appsByPID,
                targetDisplayCGFrame: targetDisplayCGFrame,
                excludingPID: selfPID
            )
        }.value

        // 2. Scan running apps' AXExtrasMenuBar in parallel with bounded concurrency for exact third-party attribution.
        let extrasResults = await scanRunningAppsExtrasMenuBars(allApps)

        var combinedItems: [DiscoveredMenuBarItem] = []
        var combinedHandles: [MenuBarItemID: UncheckedAXElement] = [:]

        // Add authoritative third-party AXExtrasMenuBar entries first so their real bundle/PID/handles take precedence.
        for entry in extrasResults {
            combinedItems.append(entry.item)
            combinedHandles[entry.item.id] = entry.handle
        }
        for entry in agentResult.items {
            combinedItems.append(entry.item)
            if combinedHandles[entry.item.id] == nil {
                combinedHandles[entry.item.id] = entry.handle
            }
        }

        return MenuBarAXScanResult(
            rawItems: combinedItems,
            elementHandles: combinedHandles,
            overflowIndicator: agentResult.overflowIndicator,
            overflowElement: agentResult.overflowElement,
            isSessionLocked: false,
            isMenuBarAgentRunning: agentApp != nil
        )
    }

    // MARK: - Lightweight Overflow Probe

    private func findOverflowIndicatorOnly(
        agentPID: pid_t,
        targetDisplayCGFrame: CGRect?
    ) -> OverflowIndicatorInfo? {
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
    ) -> OverflowIndicatorInfo? {
        guard depth <= 6, visited < 600 else { return nil }
        visited += 1

        let role = copyString(element, attribute: AXConst.role as CFString) ?? ""
        // Never traverse into hosted third-party AXApplication subtrees.
        if role == AXConst.applicationRole {
            return nil
        }

        let identifier = copyString(element, attribute: AXConst.identifier as CFString)
        if identifier == OverflowIndicatorInfo.knownIdentifier {
            let description = copyString(element, attribute: AXConst.description as CFString)
            let title = copyString(element, attribute: AXConst.title as CFString)
            let frame = copyFrame(element)
            return OverflowIndicatorInfo(
                cgFrame: frame,
                axDescription: description ?? title,
                isExpanded: OverflowIndicatorInfo.inferExpanded(fromDescription: description ?? title)
            )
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

    // MARK: - MenuBarAgent Traversal (macOS 27)

    private struct ScannedHandleItem: Sendable {
        let item: DiscoveredMenuBarItem
        let handle: UncheckedAXElement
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

        // Scan ONLY the single menu bar window for the active display (avoids multi-window & AXMenuBar/AXExtrasMenuBar duplication).
        let roots: [AXUIElement]
        if let window = selectMenuBarAgentWindow(appElement: appElement, targetDisplayCGFrame: targetDisplayCGFrame) {
            roots = [window]
        } else if let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString) {
            roots = [extrasBar]
        } else {
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        var collected: [ScannedHandleItem] = []
        var seenFrameBuckets: [CGRect] = []
        var seenSignatureCounts: [String: Int] = [:]
        var overflowInfo: OverflowIndicatorInfo?
        var overflowHandle: UncheckedAXElement?
        var visitedNodes = 0

        for root in roots {
            walkAgentNode(
                root,
                agentPID: agent.pid,
                appsByPID: appsByPID,
                excludingPID: excludingPID,
                singleItemOwner: nil,
                depth: 0,
                visitedNodes: &visitedNodes,
                seenFrameBuckets: &seenFrameBuckets,
                seenSignatureCounts: &seenSignatureCounts,
                collected: &collected,
                overflowInfo: &overflowInfo,
                overflowHandle: &overflowHandle
            )
        }

        return AgentScanOutput(
            items: collected,
            overflowIndicator: overflowInfo,
            overflowElement: overflowHandle
        )
    }

    private func walkAgentNode(
        _ element: AXUIElement,
        agentPID: pid_t,
        appsByPID: [pid_t: RunningAppDescriptor],
        excludingPID: pid_t,
        singleItemOwner: RunningAppDescriptor?,
        depth: Int,
        visitedNodes: inout Int,
        seenFrameBuckets: inout [CGRect],
        seenSignatureCounts: inout [String: Int],
        collected: inout [ScannedHandleItem],
        overflowInfo: inout OverflowIndicatorInfo?,
        overflowHandle: inout UncheckedAXElement?
    ) {
        guard depth <= 6, visitedNodes < 900 else { return }
        visitedNodes += 1

        let role = copyString(element, attribute: AXConst.role as CFString) ?? ""

        // CRITICAL: Never recurse into a hosted `AXApplication` node!
        // Walking an `AXApplication`'s children traverses that app's regular windows/toolbars and causes massive false duplicates.
        if role == AXConst.applicationRole {
            return
        }

        let identifier = copyString(element, attribute: AXConst.identifier as CFString)
        let title = copyString(element, attribute: AXConst.title as CFString)
        let description = copyString(element, attribute: AXConst.description as CFString)

        // Capture macOS 27 native overflow indicator (`«`) separately.
        if identifier == OverflowIndicatorInfo.knownIdentifier {
            let frame = copyFrame(element)
            overflowInfo = OverflowIndicatorInfo(
                cgFrame: frame,
                axDescription: description ?? title,
                isExpanded: OverflowIndicatorInfo.inferExpanded(fromDescription: description ?? title)
            )
            overflowHandle = UncheckedAXElement(element)
            return
        }

        let elementFrame = copyFrame(element)
        let actions = copyActions(element)
        let supportsPress = actions.contains(AXConst.pressAction)
        let supportsShowMenu = actions.contains(AXConst.showMenuAction)
        let isActionableRole = role == AXConst.buttonRole || role == AXConst.menuBarItemRole

        if isActionableRole && (supportsPress || supportsShowMenu || identifier != nil) {
            // Reject implausible frames (e.g., full-bar container buttons or stray window controls).
            if elementFrame != .zero {
                guard elementFrame.width >= 4,
                      elementFrame.width <= MenuBarItemClassifier.maxPlausibleIconWidth,
                      elementFrame.height >= 4,
                      elementFrame.height <= MenuBarItemClassifier.maxPlausibleIconHeight else {
                    return
                }
                // Deduplicate same visual slot inside MenuBarAgent's own tree.
                if seenFrameBuckets.contains(where: {
                    abs($0.minX - elementFrame.minX) <= 4 && abs($0.minY - elementFrame.minY) <= 4
                }) {
                    return
                }
                seenFrameBuckets.append(elementFrame)
            }

            let elementPID = copyPID(element)
            let directApp = (elementPID > 0 && elementPID != agentPID) ? appsByPID[elementPID] : nil
            let resolvedOwner = directApp ?? singleItemOwner
            let ownerPID = resolvedOwner?.pid ?? elementPID
            if ownerPID == excludingPID {
                return
            }

            let isSystem = (resolvedOwner == nil)
                || (resolvedOwner?.bundleIdentifier == Self.menuBarAgentBundleID)
                || (resolvedOwner?.bundleIdentifier == "com.apple.controlcenter")
                || (identifier?.hasPrefix("com.apple.menuextra.") == true)

            let ownerBundle = resolvedOwner?.bundleIdentifier ?? (isSystem ? Self.menuBarAgentBundleID : nil)
            let ownerName = resolvedOwner?.localizedName
                ?? SystemItemSymbolMapper.localizedName(forIdentifier: identifier)
                ?? (isSystem ? "System" : (title ?? description ?? "App"))

            let sigKey = "\(ownerBundle ?? ownerName)|\(identifier ?? "")|\(title ?? description ?? "")"
            let occurrence = seenSignatureCounts[sigKey, default: 0]
            seenSignatureCounts[sigKey] = occurrence + 1

            let itemID = MenuBarItemID(
                bundleIdentifier: ownerBundle,
                ownerName: ownerName,
                axIdentifier: identifier,
                title: title ?? description,
                occurrenceIndex: occurrence
            )

            let discovered = DiscoveredMenuBarItem(
                id: itemID,
                ownerPID: ownerPID,
                bundleIdentifier: ownerBundle,
                ownerName: ownerName,
                title: title,
                axDescription: description,
                axIdentifier: identifier,
                cgFrame: elementFrame,
                isSystemItem: isSystem,
                supportsPress: supportsPress,
                supportsShowMenu: supportsShowMenu,
                discoverySource: .menuBarAgent
            )
            collected.append(ScannedHandleItem(item: discovered, handle: UncheckedAXElement(element)))
            return
        }

        let children = copyElementArray(element, attribute: AXConst.children as CFString) ?? []
        guard !children.isEmpty else { return }

        // Only bind a sibling `AXApplication` owner when this group is a TIGHT single-item wrapper
        // (e.g. `AXGroup` with 1 `AXApplication` + 1 button/item group, narrow width).
        // Never bind from a wide multi-item bar container, which would smear one app's name onto every sibling.
        var childItemOwner = singleItemOwner
        let isTightWrapper = (role == AXConst.groupRole || role == AXConst.hostingViewRole)
            && children.count <= 3
            && (elementFrame == .zero || elementFrame.width <= 140)

        if isTightWrapper {
            let appChildren = children.filter { copyString($0, attribute: AXConst.role as CFString) == AXConst.applicationRole }
            if appChildren.count == 1, let appChild = appChildren.first {
                let childPID = copyPID(appChild)
                if childPID > 0, childPID != agentPID, let app = appsByPID[childPID] {
                    childItemOwner = app
                } else if let appTitle = copyString(appChild, attribute: AXConst.title as CFString), !appTitle.isEmpty {
                    childItemOwner = RunningAppDescriptor(pid: childPID, bundleIdentifier: nil, localizedName: appTitle)
                }
            }
        }

        for child in children.prefix(160) {
            walkAgentNode(
                child,
                agentPID: agentPID,
                appsByPID: appsByPID,
                excludingPID: excludingPID,
                singleItemOwner: isTightWrapper ? childItemOwner : nil,
                depth: depth + 1,
                visitedNodes: &visitedNodes,
                seenFrameBuckets: &seenFrameBuckets,
                seenSignatureCounts: &seenSignatureCounts,
                collected: &collected,
                overflowInfo: &overflowInfo,
                overflowHandle: &overflowHandle
            )
        }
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
            if identifier == OverflowIndicatorInfo.knownIdentifier {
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
            items.append(ScannedHandleItem(item: discovered, handle: UncheckedAXElement(targetElement)))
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
