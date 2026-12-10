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
/// 1. `com.apple.MenuBarAgent`'s centralized menu bar window (`AXGroup -> AXApplication` + `AXGroup -> AXButton` with `AXPress`, plus `menu-bar-overflow-indicator`)
/// 2. Running applications' `AXExtrasMenuBar` hierarchies (parallelized with strict per-app timeouts so frozen apps never stall BarGlide)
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

    /// Scans `MenuBarAgent` and running apps' `AXExtrasMenuBar` concurrently.
    func scan(excludingSelfPID selfPID: pid_t = ProcessInfo.processInfo.processIdentifier) async -> MenuBarAXScanResult {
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

        // 1. Scan MenuBarAgent window(s) off the main thread.
        let agentResult = await Task.detached(priority: .userInitiated) { [self] in
            self.scanMenuBarAgent(agent: agentApp, appsByPID: appsByPID, excludingPID: selfPID)
        }.value

        // 2. Scan running apps' AXExtrasMenuBar in parallel with bounded concurrency to catch
        //    real third-party app attribution AND items currently hidden behind the overflow button.
        let extrasResults = await scanRunningAppsExtrasMenuBars(allApps)

        var combinedItems: [DiscoveredMenuBarItem] = []
        var combinedHandles: [MenuBarItemID: UncheckedAXElement] = [:]

        // Prefer AXExtrasMenuBar handles for third-party items (more reliable AXPress even when overflowed),
        // and MenuBarAgent handles for system items and wrappers.
        for entry in agentResult.items {
            combinedItems.append(entry.item)
            combinedHandles[entry.item.id] = entry.handle
        }
        for entry in extrasResults {
            combinedItems.append(entry.item)
            if combinedHandles[entry.item.id] == nil || entry.item.supportsPress {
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

    private func scanMenuBarAgent(
        agent: RunningAppDescriptor?,
        appsByPID: [pid_t: RunningAppDescriptor],
        excludingPID: pid_t
    ) -> AgentScanOutput {
        guard let agent else {
            logger.debug("com.apple.MenuBarAgent not found among running processes.")
            return AgentScanOutput(items: [], overflowIndicator: nil, overflowElement: nil)
        }

        let appElement = AXUIElementCreateApplication(agent.pid)
        AXUIElementSetMessagingTimeout(appElement, perAppMessagingTimeoutSeconds)

        var rootContainers: [AXUIElement] = []
        if let windows = copyElementArray(appElement, attribute: AXConst.windows as CFString) {
            for window in windows {
                // On lock screen or hidden states, MenuBarAgent can expose a 0x0 window; skip empty windows.
                let frame = copyFrame(window)
                if frame == .zero || (frame.width >= 10 && frame.height >= 10) {
                    rootContainers.append(window)
                }
            }
        }
        if let extrasBar = copyElement(appElement, attribute: AXConst.extrasMenuBar as CFString) {
            rootContainers.append(extrasBar)
        }
        if let menuBar = copyElement(appElement, attribute: AXConst.menuBar as CFString) {
            rootContainers.append(menuBar)
        }

        var collected: [ScannedHandleItem] = []
        var overflowInfo: OverflowIndicatorInfo?
        var overflowHandle: UncheckedAXElement?
        var visitedNodes = 0
        var occurrenceCounter: [String: Int] = [:]

        for root in rootContainers {
            walkAgentNode(
                root,
                agentPID: agent.pid,
                appsByPID: appsByPID,
                excludingPID: excludingPID,
                inheritedOwner: nil,
                depth: 0,
                visitedNodes: &visitedNodes,
                occurrenceCounter: &occurrenceCounter,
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
        inheritedOwner: RunningAppDescriptor?,
        depth: Int,
        visitedNodes: inout Int,
        occurrenceCounter: inout [String: Int],
        collected: inout [ScannedHandleItem],
        overflowInfo: inout OverflowIndicatorInfo?,
        overflowHandle: inout UncheckedAXElement?
    ) {
        guard depth <= 8, visitedNodes < 1200 else { return }
        visitedNodes += 1

        let role = copyString(element, attribute: AXConst.role as CFString) ?? ""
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

        let children = copyElementArray(element, attribute: AXConst.children as CFString) ?? []

        // Determine owning application if this node (or a sibling AXApplication child inside an AXGroup)
        // carries a non-MenuBarAgent PID. Matches macOS 27.3 `AXGroup -> AXApplication` + `AXGroup -> AXButton`.
        var resolvedOwner = inheritedOwner
        let elementPID = copyPID(element)
        if elementPID > 0 && elementPID != agentPID, let app = appsByPID[elementPID] {
            resolvedOwner = app
        }
        if role == AXConst.groupRole || role == AXConst.hostingViewRole {
            for child in children {
                let childRole = copyString(child, attribute: AXConst.role as CFString)
                if childRole == AXConst.applicationRole {
                    let childPID = copyPID(child)
                    if childPID > 0, let app = appsByPID[childPID] {
                        resolvedOwner = app
                        break
                    }
                    if let appTitle = copyString(child, attribute: AXConst.title as CFString), !appTitle.isEmpty {
                        resolvedOwner = RunningAppDescriptor(pid: childPID, bundleIdentifier: nil, localizedName: appTitle)
                        break
                    }
                }
            }
        }

        // Check if this node itself is an actionable status item (`AXButton` or `AXMenuBarItem`).
        let actions = copyActions(element)
        let supportsPress = actions.contains(AXConst.pressAction)
        let supportsShowMenu = actions.contains(AXConst.showMenuAction)
        let isActionableRole = role == AXConst.buttonRole || role == AXConst.menuBarItemRole

        if isActionableRole && (supportsPress || supportsShowMenu || identifier != nil) {
            let frame = copyFrame(element)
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

            let counterKey = "\(ownerBundle ?? ownerName)::\(identifier ?? title ?? "")"
            let occurrence = occurrenceCounter[counterKey, default: 0]
            occurrenceCounter[counterKey] = occurrence + 1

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
                cgFrame: frame,
                isSystemItem: isSystem,
                supportsPress: supportsPress,
                supportsShowMenu: supportsShowMenu,
                discoverySource: .menuBarAgent
            )
            collected.append(ScannedHandleItem(item: discovered, handle: UncheckedAXElement(element)))
            return
        }

        // Recurse into children, bounding per-node fan-out to avoid pathological trees.
        for child in children.prefix(256) {
            walkAgentNode(
                child,
                agentPID: agentPID,
                appsByPID: appsByPID,
                excludingPID: excludingPID,
                inheritedOwner: resolvedOwner,
                depth: depth + 1,
                visitedNodes: &visitedNodes,
                occurrenceCounter: &occurrenceCounter,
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
        for (index, child) in children.prefix(32).enumerated() {
            let role = copyString(child, attribute: AXConst.role as CFString) ?? ""
            let identifier = copyString(child, attribute: AXConst.identifier as CFString)
            if identifier == OverflowIndicatorInfo.knownIdentifier {
                continue
            }

            // Some wrappers host the actionable AXMenuBarItem / AXButton one level down.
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

            let actions = copyActions(targetElement)
            let supportsPress = actions.contains(AXConst.pressAction)
            let supportsShowMenu = actions.contains(AXConst.showMenuAction)
            let isSystem = app.bundleIdentifier == "com.apple.controlcenter"
                || app.bundleIdentifier == Self.menuBarAgentBundleID
                || (targetIdentifier?.hasPrefix("com.apple.menuextra.") == true)

            let itemID = MenuBarItemID(
                bundleIdentifier: app.bundleIdentifier,
                ownerName: app.localizedName,
                axIdentifier: targetIdentifier,
                title: title ?? description,
                occurrenceIndex: index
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
            for child in children.prefix(6) {
                let childActions = copyActions(child)
                if childActions.contains(AXConst.pressAction) || childActions.contains(AXConst.showMenuAction) {
                    return child
                }
            }
        }
        return element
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

        // Fallback to combined AXFrame attribute if exposed by macOS 27 wrapper views.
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
