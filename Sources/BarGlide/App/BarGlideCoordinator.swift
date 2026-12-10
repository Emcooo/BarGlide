import AppKit
@preconcurrency import ApplicationServices
import BarGlideCore
import CoreGraphics
import Foundation
import Observation
import OSLog
import ServiceManagement

/// Tab identifiers for BarGlide's Settings & Onboarding window.
enum SettingsTab: String, CaseIterable, Hashable {
    case general
    case icons
    case permissions
}

/// Central `@MainActor` coordinator orchestrating BarGlide's menu bar discovery,
/// ScreenCaptureKit icon & backdrop capture, `CGEventTap` scroll & native `«` overflow
/// attachment, inline left-of-notch strip UI, and Settings state.
@MainActor
@Observable
final class BarGlideCoordinator {
    static let openSettingsDistributedNotification = Notification.Name("com.emcooo.barglide.openSettings")

    let permissions = PermissionManager()

    var settings: BarGlideSettings {
        didSet {
            settingsStore.save(settings)
            syncStatusBarItemVisibility()
            syncScrollMonitor()
            if let activeSnapshot = latestSnapshot {
                renderCurrentMode(using: activeSnapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
            }
        }
    }

    private(set) var latestSnapshot: DisplayMenuBarSnapshot?
    private(set) var displayGeometries: [ScreenMenuBarGeometry] = []
    private(set) var scrollMonitorStatus: ScrollMonitorStatus = .inactive
    private(set) var isRefreshing: Bool = false
    private(set) var isMenuBarAgentDetected: Bool = true
    private(set) var launchAtLoginEnabled: Bool = false
    private(set) var launchAtLoginError: String?
    private(set) var diagnosticCopiedFeedback: Bool = false
    var selectedSettingsTab: SettingsTab = .general

    private let logger = Logger(subsystem: "com.emcooo.barglide", category: "BarGlideCoordinator")
    private let settingsStore: SettingsStore
    private let axService = MenuBarAXService()
    private let captureService = MenuBarCaptureService()
    private let positionPreferences = MenuBarPositionPreferencesService()
    private let actionExecutor: MenuBarActionExecutor
    private let panelController = GlideBarPanelController()
    private var statusBarController: StatusBarItemController?
    private var scrollMonitor: MenuBarScrollMonitor?
    private var settingsWindowController: SettingsWindowController?

    private var cachedHandles: [MenuBarItemID: UncheckedAXElement] = [:]
    private var cachedSlotFallbackHandles: [MenuBarItemID: UncheckedAXElement] = [:]
    private var cachedOverflowElement: UncheckedAXElement?
    private var cachedIcons: [MenuBarItemID: CapturedIconPayload] = [:]
    private var cachedIconsByCrossDisplayKey: [String: CapturedIconPayload] = [:]
    private var cachedIconsByUniquePID: [Int32: CapturedIconPayload] = [:]
    private var cachedIconsByPIDOrder: [Int32: [CapturedIconPayload]] = [:]
    private var sessionCulledItemsCache: [DiscoveredMenuBarItem] = []
    private var cachedBackdrop: MenuBarBackdropCapture?
    private var appleLogoLeadingReservedWidth: CGFloat = 48
    private var compactLeadingReservedWidth: CGFloat = 140
    private var fullMenusLeadingReservedWidth: CGFloat = 460
    private var isExpandedInlineMode: Bool = false
    private var lastAnchorX: CGFloat?
    private var suppressMenuBarClickUntil: Date = .distantPast
    private var activeRefreshTask: Task<Void, Never>?
    private var overflowProbeTask: Task<Void, Never>?
    private var screenChangeDebounceTask: Task<Void, Never>?
    private var appActivationDebounceTask: Task<Void, Never>?
    private var defaultNotificationObservers: [NSObjectProtocol] = []
    private var workspaceNotificationObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init(settingsStore: SettingsStore = SettingsStore()) {
        self.settingsStore = settingsStore
        self.settings = settingsStore.load()
        self.actionExecutor = MenuBarActionExecutor(axService: axService)
        self.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    // MARK: - Lifecycle

    func start() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.18)

        displayGeometries = ScreenGeometryProvider.allGeometries()
        permissions.refreshStatus()
        permissions.setOnAccessibilityGranted { [weak self] in
            self?.handleAccessibilityGranted()
        }
        permissions.setOnScreenRecordingGranted { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshInventory(captureLiveIcons: true)
            }
        }

        wirePanelCallbacks()
        syncStatusBarItemVisibility()
        setupScrollMonitor()
        installSystemObservers()

        if permissions.hasAccessibilityPermission {
            syncScrollMonitor()
            Task { [weak self] in
                await self?.refreshInventory(captureLiveIcons: true)
            }
        } else {
            permissions.startPollingWhileAwaitingPermissions()
            openSettings(tab: .permissions)
        }
    }

    func stop() {
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        overflowProbeTask?.cancel()
        overflowProbeTask = nil
        screenChangeDebounceTask?.cancel()
        screenChangeDebounceTask = nil
        appActivationDebounceTask?.cancel()
        appActivationDebounceTask = nil
        isExpandedInlineMode = false
        permissions.stopPolling()
        panelController.dismiss(animated: false)
        scrollMonitor?.stop()
        statusBarController?.teardown()
        statusBarController = nil
        removeSystemObservers()
    }

    // MARK: - User Actions

    func toggleBarFromStatusItem() {
        guard panelController.canToggleNow() else { return }

        if isExpandedInlineMode && panelController.isPresented {
            exitExpandedMode(collapseNativeOverflow: true)
            return
        }

        let geometry = preferredManagedDisplayGeometry()
        let anchorX = statusBarController?.anchorAppKitCenterX()
            ?? NSEvent.mouseLocation.x

        presentExpandedBar(on: geometry, anchorAppKitX: anchorX, initialScrollSample: nil, allowEmptyBanner: true)
    }

    func openSettings(tab: SettingsTab = .general) {
        selectedSettingsTab = tab
        permissions.refreshStatus()
        displayGeometries = ScreenGeometryProvider.allGeometries()
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)

        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(coordinator: self)
        }
        settingsWindowController?.showAndActivate()

        if !permissions.hasAccessibilityPermission || !permissions.hasScreenRecordingPermission {
            permissions.startPollingWhileAwaitingPermissions()
        }

        if permissions.hasAccessibilityPermission {
            Task { [weak self] in
                await self?.refreshInventory(captureLiveIcons: true)
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            launchAtLoginError = "Anmeldeobjekt konnte nicht aktualisiert werden (App ggf. nach /Applications verschieben): \(error.localizedDescription)"
        }
    }

    func togglePinned(item: ClassifiedMenuBarItem) {
        var updated = settings
        updated.togglePinned(item.id)
        settings = updated
        Task { [weak self] in
            await self?.refreshInventory(captureLiveIcons: false)
        }
    }

    func toggleFilterMode() {
        var updated = settings
        updated.filterMode = (updated.filterMode == .hiddenAndOverflowOnly) ? .allItems : .hiddenAndOverflowOnly
        settings = updated
    }

    func triggerItemFromSettings(_ item: ClassifiedMenuBarItem) {
        let handle = cachedHandles[item.id]
        let slotFallback = cachedSlotFallbackHandles[item.id]
        let overflow = latestSnapshot?.overflowIndicator
        let overflowElement = cachedOverflowElement
        let targetDisplay = latestSnapshot?.geometry.cgScreenFrame
        Task { [weak self] in
            guard let self else { return }
            _ = await self.actionExecutor.triggerPrimaryAction(
                for: item,
                cachedHandle: handle,
                slotFallbackHandle: slotFallback,
                overflowIndicator: overflow,
                overflowElement: overflowElement,
                targetDisplayCGFrame: targetDisplay
            )
        }
    }

    func refreshInventoryNow() {
        Task { [weak self] in
            await self?.refreshInventory(captureLiveIcons: true)
        }
    }

    func copyDiagnosticReportToPasteboard() {
        let report = MenuBarAXService.buildDiagnosticSummary(snapshot: latestSnapshot)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        diagnosticCopiedFeedback = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.diagnosticCopiedFeedback = false
        }
    }

    // MARK: - Discovery & Capture Pipeline

    /// Selects the primary display managed by BarGlide: always prefers a notched MacBook display
    /// (so working on a wide external monitor never dismisses or overwrites the notched display's strip),
    /// falling back to the active mouse display only when no notched display is connected.
    private func preferredManagedDisplayGeometry() -> ScreenMenuBarGeometry? {
        displayGeometries = ScreenGeometryProvider.allGeometries()
        if let notched = displayGeometries.first(where: { $0.hasNotch }) {
            return notched
        }
        return ScreenGeometryProvider.activeMouseScreenGeometry() ?? displayGeometries.first
    }

    func refreshInventory(
        targetGeometry: ScreenMenuBarGeometry? = nil,
        captureLiveIcons: Bool = true
    ) async {
        permissions.refreshStatus()
        guard permissions.hasAccessibilityPermission else {
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        let geometry = targetGeometry ?? preferredManagedDisplayGeometry()
        guard let geometry else { return }

        let scanResult = await axService.scan(targetDisplayCGFrame: geometry.cgScreenFrame)
        isMenuBarAgentDetected = scanResult.isMenuBarAgentRunning

        if scanResult.isSessionLocked {
            isExpandedInlineMode = false
            panelController.dismiss(animated: false)
            return
        }

        if let menuBounds = await axService.measureFrontmostAppMenuBounds(
            forDisplayCGFrame: geometry.cgScreenFrame,
            notchMinCGX: geometry.cgNotchRect?.minX
        ) {
            appleLogoLeadingReservedWidth = min(76, max(36, menuBounds.appleLogoEndCGX - geometry.cgScreenFrame.minX))
            compactLeadingReservedWidth = max(0, menuBounds.compactTitleEndCGX - geometry.cgScreenFrame.minX)
            fullMenusLeadingReservedWidth = max(0, menuBounds.fullMenusEndCGX - geometry.cgScreenFrame.minX)
        }

        cachedHandles = scanResult.elementHandles
        cachedSlotFallbackHandles = scanResult.slotFallbackHandles
        cachedOverflowElement = scanResult.overflowElement
        let preferredPositions = positionPreferences.readPreferredPositions()

        // Cache live-verified culled items discovered from wider sibling displays so they remain available
        // if the user unplugs the external display later in the same session.
        let currentCulled = scanResult.rawItems.filter { $0.donorOnScreenCGFrame != nil }
        var effectiveRawItems = scanResult.rawItems
        if !currentCulled.isEmpty {
            sessionCulledItemsCache = currentCulled
        } else if displayGeometries.count == 1 && !sessionCulledItemsCache.isEmpty {
            let presentPIDs = Set(scanResult.rawItems.map(\.ownerPID))
            let runningPIDs = Set(
                NSWorkspace.shared.runningApplications
                    .filter { !$0.isTerminated && $0.processIdentifier > 0 }
                    .map(\.processIdentifier)
            )
            let carryOver = sessionCulledItemsCache.compactMap { cached -> DiscoveredMenuBarItem? in
                guard runningPIDs.contains(cached.ownerPID), !presentPIDs.contains(cached.ownerPID) else {
                    return nil
                }
                return DiscoveredMenuBarItem(
                    id: cached.id,
                    ownerPID: cached.ownerPID,
                    bundleIdentifier: cached.bundleIdentifier,
                    ownerName: cached.ownerName,
                    title: cached.title,
                    axDescription: cached.axDescription,
                    axIdentifier: cached.axIdentifier,
                    cgFrame: cached.cgFrame,
                    isSystemItem: false,
                    supportsPress: cached.supportsPress,
                    supportsShowMenu: cached.supportsShowMenu,
                    discoverySource: cached.discoverySource,
                    agentSlotIndex: cached.agentSlotIndex,
                    donorOnScreenCGFrame: nil
                )
            }
            if !carryOver.isEmpty {
                effectiveRawItems.insert(contentsOf: carryOver, at: 0)
            }
        }

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: effectiveRawItems,
            geometry: geometry,
            overflowIndicator: scanResult.overflowIndicator,
            pinnedIDs: settings.pinnedIDSet,
            preferredPositions: preferredPositions,
            excludedBundleIdentifier: Bundle.main.bundleIdentifier,
            excludedPID: ProcessInfo.processInfo.processIdentifier
        )
        latestSnapshot = snapshot

        let expandedStripCGFrame = computeExpandedStripCGFrame(
            for: geometry,
            leadingReservedWidth: appleLogoLeadingReservedWidth
        )

        let quickCached = await captureService.cachedIcons(for: snapshot.allItems)
        for (id, payload) in quickCached {
            cachedIcons[id] = payload
        }
        applyCrossDisplayCachedIcons(to: snapshot.allItems)

        if let backdrop = await captureService.cachedBackdropCapture(),
           backdrop.fullMenuBarCGFrame?.intersects(geometry.cgScreenFrame) == true {
            cachedBackdrop = backdrop
        }
        renderCurrentMode(using: snapshot, anchorAppKitX: lastAnchorX, resetScroll: false)

        if captureLiveIcons && permissions.hasScreenRecordingPermission {
            let request = IconCaptureRequest(
                displayCGFrame: geometry.cgScreenFrame,
                menuBarCGFrame: geometry.cgMenuBarRect,
                stripCGFrame: expandedStripCGFrame,
                backingScaleFactor: geometry.backingScaleFactor,
                items: snapshot.allItems,
                updateBackdropCache: true
            )
            let captureOutput = await captureService.captureIconsAndBackdrop(for: request)
            for (id, payload) in captureOutput.icons {
                cachedIcons[id] = payload
            }
            recordCrossDisplayIcons(from: snapshot.allItems, payloads: captureOutput.icons)
            if let backdrop = captureOutput.backdropCapture {
                cachedBackdrop = backdrop
            }

            // Cross-display live 1:1 icon harvesting: if a wider external display is connected where
            // all status items are visibly drawn uncollapsed, harvest their real Retina glyphs for
            // any collapsed overflow items on the notched MacBook display!
            if snapshot.scrollableItems.contains(where: { cachedIcons[$0.id] == nil }) {
                await harvestLiveIconsFromOtherDisplays(excludingDisplayID: geometry.displayID)
                applyCrossDisplayCachedIcons(to: snapshot.allItems)
            }

            if let currentSnapshot = latestSnapshot {
                renderCurrentMode(using: currentSnapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
            }
        }
    }

    private func crossDisplayExactKey(for item: DiscoveredMenuBarItem) -> String? {
        guard item.ownerPID > 0 else { return nil }
        if let axID = item.axIdentifier, !axID.isEmpty {
            return "\(item.ownerPID)|\(item.bundleIdentifier ?? "")|id:\(axID)"
        }
        return nil
    }

    private func sortedItemsByPIDSlotOrder(_ items: [ClassifiedMenuBarItem]) -> [Int32: [ClassifiedMenuBarItem]] {
        var grouped: [Int32: [ClassifiedMenuBarItem]] = [:]
        for item in items where item.item.ownerPID > 0 {
            grouped[item.item.ownerPID, default: []].append(item)
        }
        for pid in grouped.keys {
            grouped[pid]?.sort { lhs, rhs in
                let ls = lhs.item.agentSlotIndex ?? Int.max
                let rs = rhs.item.agentSlotIndex ?? Int.max
                if ls != rs { return ls < rs }
                return lhs.item.cgFrame.minX < rhs.item.cgFrame.minX
            }
        }
        return grouped
    }

    private func recordCrossDisplayIcons(
        from items: [ClassifiedMenuBarItem],
        payloads: [MenuBarItemID: CapturedIconPayload]
    ) {
        let grouped = sortedItemsByPIDSlotOrder(items)

        for (pid, pidItems) in grouped {
            var orderedPayloads: [CapturedIconPayload] = []
            orderedPayloads.reserveCapacity(pidItems.count)

            for classified in pidItems {
                guard let payload = payloads[classified.id] else { continue }
                if let key = crossDisplayExactKey(for: classified.item) {
                    cachedIconsByCrossDisplayKey[key] = payload
                }
                if pidItems.count == 1 {
                    cachedIconsByUniquePID[pid] = payload
                }
                orderedPayloads.append(payload)
            }

            if orderedPayloads.count == pidItems.count && !orderedPayloads.isEmpty {
                cachedIconsByPIDOrder[pid] = orderedPayloads
            }
        }
    }

    private func applyCrossDisplayCachedIcons(to items: [ClassifiedMenuBarItem]) {
        let grouped = sortedItemsByPIDSlotOrder(items)

        for (pid, pidItems) in grouped {
            let orderedHarvested = cachedIconsByPIDOrder[pid]
            for (pidOccurrence, classified) in pidItems.enumerated() {
                if cachedIcons[classified.id] != nil { continue }

                if let key = crossDisplayExactKey(for: classified.item),
                   let harvested = cachedIconsByCrossDisplayKey[key] {
                    cachedIcons[classified.id] = harvested
                    continue
                }
                if pidItems.count == 1, let harvested = cachedIconsByUniquePID[pid] {
                    cachedIcons[classified.id] = harvested
                    continue
                }
                if let orderedHarvested, orderedHarvested.indices.contains(pidOccurrence) {
                    cachedIcons[classified.id] = orderedHarvested[pidOccurrence]
                }
            }
        }
    }

    private func harvestLiveIconsFromOtherDisplays(excludingDisplayID: UInt32) async {
        let otherDisplays = displayGeometries.filter { $0.displayID != excludingDisplayID }
        guard !otherDisplays.isEmpty else { return }

        let preferredPositions = positionPreferences.readPreferredPositions()
        for otherGeometry in otherDisplays {
            let otherScan = await axService.scan(targetDisplayCGFrame: otherGeometry.cgScreenFrame)
            guard !otherScan.rawItems.isEmpty else { continue }

            let otherSnapshot = MenuBarItemClassifier.classify(
                rawItems: otherScan.rawItems,
                geometry: otherGeometry,
                overflowIndicator: otherScan.overflowIndicator,
                pinnedIDs: [],
                preferredPositions: preferredPositions,
                excludedBundleIdentifier: Bundle.main.bundleIdentifier,
                excludedPID: ProcessInfo.processInfo.processIdentifier
            )

            let capturable = otherSnapshot.allItems.filter { $0.isCapturableOnBar }
            guard !capturable.isEmpty else { continue }

            // Always capture at the source display's native backingScaleFactor: macOS 27 ScreenCaptureKit
            // returns an empty transparent buffer if a 1x external display's Menubar layer is requested at 2x.
            let request = IconCaptureRequest(
                displayCGFrame: otherGeometry.cgScreenFrame,
                menuBarCGFrame: otherGeometry.cgMenuBarRect,
                stripCGFrame: nil,
                backingScaleFactor: otherGeometry.backingScaleFactor,
                items: capturable,
                updateBackdropCache: false
            )
            let output = await captureService.captureIconsAndBackdrop(for: request)
            for (id, payload) in output.icons where cachedIcons[id] == nil {
                cachedIcons[id] = payload
            }
            recordCrossDisplayIcons(from: otherSnapshot.allItems, payloads: output.icons)
        }
    }

    // MARK: - Presentation, Scroll & Native Overflow Handling

    private func computeExpandedStripCGFrame(
        for geometry: ScreenMenuBarGeometry,
        leadingReservedWidth: CGFloat
    ) -> CGRect {
        let layout = BarLayoutCalculator.calculate(
            itemCount: 1,
            geometry: geometry,
            placement: .leftOfNotch,
            leadingReservedWidth: leadingReservedWidth
        )
        return ScreenGeometryProvider.coordinateConverter().appKitToCG(rect: layout.appKitFrame)
    }

    private func presentExpandedBar(
        on geometry: ScreenMenuBarGeometry?,
        anchorAppKitX: CGFloat?,
        initialScrollSample: ScrollWheelSample?,
        allowEmptyBanner: Bool = false
    ) {
        permissions.refreshStatus()
        guard let targetGeometry = geometry ?? ScreenGeometryProvider.allGeometries().first else {
            return
        }
        lastAnchorX = anchorAppKitX

        guard permissions.hasAccessibilityPermission else {
            isExpandedInlineMode = true
            panelController.present(
                state: .missingAccessibility,
                geometry: targetGeometry,
                settings: settings,
                backdropCapture: cachedBackdrop,
                leadingReservedWidth: appleLogoLeadingReservedWidth,
                anchorAppKitX: anchorAppKitX,
                resetScroll: true
            )
            return
        }

        let wasExpanded = isExpandedInlineMode
        isExpandedInlineMode = true

        if let snapshot = latestSnapshot, snapshot.displayID == targetGeometry.displayID {
            let barItems = snapshot.itemsForBar(filterMode: settings.filterMode)
            if !barItems.isEmpty || allowEmptyBanner {
                renderCurrentMode(
                    using: snapshot,
                    anchorAppKitX: anchorAppKitX,
                    resetScroll: !wasExpanded && !panelController.isPresented,
                    allowEmptyBanner: allowEmptyBanner
                )
                if let initialScrollSample, panelController.isPresented {
                    panelController.handleExternalScroll(initialScrollSample)
                }
            }
        }

        activeRefreshTask?.cancel()
        activeRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshInventory(targetGeometry: targetGeometry, captureLiveIcons: true)
            guard !Task.isCancelled, let snapshot = self.latestSnapshot else { return }
            let barItems = snapshot.itemsForBar(filterMode: self.settings.filterMode)
            guard !barItems.isEmpty || allowEmptyBanner else {
                self.isExpandedInlineMode = false
                self.panelController.dismiss(animated: false)
                return
            }

            let wasPresented = self.panelController.isPresented
            self.renderCurrentMode(
                using: snapshot,
                anchorAppKitX: anchorAppKitX,
                resetScroll: !wasPresented,
                allowEmptyBanner: allowEmptyBanner
            )
            if let initialScrollSample, self.panelController.isPresented {
                self.panelController.handleExternalScroll(initialScrollSample)
            }
        }
    }

    private func exitExpandedMode(collapseNativeOverflow: Bool) {
        isExpandedInlineMode = false

        if collapseNativeOverflow {
            let targetDisplay = latestSnapshot?.geometry.cgScreenFrame
            Task { [weak self] in
                guard let self else { return }
                if let probed = await self.axService.probeOverflowIndicatorWithElement(forDisplayCGFrame: targetDisplay),
                   probed.info.isExpanded {
                    _ = self.actionExecutor.pressOverflowIndicator(probed.element)
                }
            }
        }

        if let snapshot = latestSnapshot {
            renderCurrentMode(using: snapshot, anchorAppKitX: nil, resetScroll: true)
        } else {
            panelController.dismiss(animated: false)
        }
    }

    private func renderCurrentMode(
        using snapshot: DisplayMenuBarSnapshot,
        anchorAppKitX: CGFloat?,
        resetScroll: Bool,
        allowEmptyBanner: Bool = false
    ) {
        let barItems = snapshot.itemsForBar(filterMode: settings.filterMode)

        if isExpandedInlineMode {
            if barItems.isEmpty {
                if allowEmptyBanner {
                    let layout = BarLayoutCalculator.calculate(
                        itemCount: 0,
                        geometry: snapshot.geometry,
                        placement: settings.barPlacement,
                        anchorAppKitX: anchorAppKitX,
                        maxWidthRatio: settings.maxBarWidthRatio,
                        leadingReservedWidth: appleLogoLeadingReservedWidth
                    )
                    let stripCG = ScreenGeometryProvider.coordinateConverter().appKitToCG(rect: layout.appKitFrame)
                    panelController.present(
                        state: .empty(totalVisibleCount: snapshot.visibleRightOfNotchItems.count),
                        layout: layout,
                        geometry: snapshot.geometry,
                        settings: settings,
                        backdropCapture: cachedBackdrop?.sliced(for: stripCG),
                        isExpanded: true,
                        resetScroll: resetScroll
                    )
                } else {
                    isExpandedInlineMode = false
                    panelController.dismiss(animated: false)
                }
                return
            }

            let tiles = buildTiles(for: barItems)
            let contentWidth = GlideBarContentState.totalContentWidth(for: tiles)
            let layout = BarLayoutCalculator.calculate(
                itemCount: tiles.count,
                geometry: snapshot.geometry,
                placement: settings.barPlacement,
                anchorAppKitX: anchorAppKitX,
                maxWidthRatio: settings.maxBarWidthRatio,
                leadingReservedWidth: appleLogoLeadingReservedWidth,
                contentWidthOverride: contentWidth
            )
            let stripCG = ScreenGeometryProvider.coordinateConverter().appKitToCG(rect: layout.appKitFrame)
            let matchedBackdrop = cachedBackdrop?.sliced(for: stripCG)

            panelController.present(
                state: .items(tiles),
                layout: layout,
                geometry: snapshot.geometry,
                settings: settings,
                backdropCapture: matchedBackdrop,
                isExpanded: true,
                resetScroll: resetScroll
            )
            return
        }

        // Passive Mode: fill ONLY unused space left of the notch (after active app's last menu item)
        // when enabled and hidden overflow items exist; never cover active app menus.
        guard settings.barPlacement == .leftOfNotch,
              settings.alwaysShowInFreeLeftSpace,
              permissions.hasAccessibilityPermission,
              !barItems.isEmpty else {
            panelController.dismiss(animated: false)
            return
        }

        let tiles = buildTiles(for: barItems)
        let contentWidth = GlideBarContentState.totalContentWidth(for: tiles)
        guard let passiveLayout = BarLayoutCalculator.calculatePassiveInline(
            itemCount: tiles.count,
            geometry: snapshot.geometry,
            fullMenusReservedWidth: fullMenusLeadingReservedWidth,
            contentWidthOverride: contentWidth
        ) else {
            panelController.dismiss(animated: false)
            return
        }

        let stripCG = ScreenGeometryProvider.coordinateConverter().appKitToCG(rect: passiveLayout.appKitFrame)
        let matchedBackdrop = cachedBackdrop?.sliced(for: stripCG)

        panelController.present(
            state: .items(tiles),
            layout: passiveLayout,
            geometry: snapshot.geometry,
            settings: settings,
            backdropCapture: matchedBackdrop,
            isExpanded: false,
            resetScroll: resetScroll
        )
    }

    private func buildTiles(for barItems: [ClassifiedMenuBarItem]) -> [GlideBarTileModel] {
        barItems.map { classified -> GlideBarTileModel in
            let rendered = MenuBarIconRenderer.image(for: classified, capturedPayloads: cachedIcons)
            return GlideBarTileModel(
                classified: classified,
                image: rendered.image,
                isTemplate: rendered.isTemplate,
                isLiveCapture: rendered.isLiveCapture
            )
        }
    }

    private func handleMenuBarScrollTrigger(_ event: MenuBarScrollTriggerEvent) {
        // 1. Direct scrolling over BarGlide's currently visible strip (Passive or Expanded):
        //    promote to full-width Expanded Mode immediately if passive, and apply the scroll sample at 120Hz!
        if panelController.isPresented,
           let openFrame = panelController.currentCGFrame,
           openFrame.insetBy(dx: -6, dy: -6).contains(event.cgLocation) {
            if !isExpandedInlineMode,
               ScrollInputMapper.shouldRevealBar(for: event.sample, settings: settings),
               let snapshot = latestSnapshot {
                isExpandedInlineMode = true
                renderCurrentMode(using: snapshot, anchorAppKitX: nil, resetScroll: false)
            }
            panelController.handleExternalScroll(event.sample)
            return
        }

        if isExpandedInlineMode && panelController.isPresented && latestSnapshot?.displayID == event.displayID {
            panelController.handleExternalScroll(event.sample)
            return
        }

        let triggerGeometry = ScreenGeometryProvider.geometry(forDisplayID: event.displayID)
            ?? ScreenGeometryProvider.geometry(containingCGPoint: event.cgLocation)

        // When a notched MacBook display is active alongside a wide external monitor without a notch,
        // ignore accidental scrolls on the external monitor's menu bar so the notched display's bar stays undisturbed.
        if let triggerGeometry,
           !triggerGeometry.hasNotch,
           displayGeometries.contains(where: { $0.hasNotch }) {
            return
        }

        let converter = ScreenGeometryProvider.coordinateConverter()
        let anchorAppKitX = converter.cgToAppKit(point: event.cgLocation).x

        presentExpandedBar(
            on: triggerGeometry,
            anchorAppKitX: anchorAppKitX,
            initialScrollSample: event.sample,
            allowEmptyBanner: false
        )
    }

    /// Invoked shortly after a click in the top menu bar row so BarGlide attaches seamlessly
    /// whenever the user clicks macOS 27's native `«` (`menu-bar-overflow-indicator`) button.
    private func handleMenuBarClick(_ event: MenuBarClickEvent) {
        guard Date() >= suppressMenuBarClickUntil else {
            return
        }
        guard settings.attachToNativeOverflow, permissions.hasAccessibilityPermission else {
            return
        }

        let geometry = ScreenGeometryProvider.geometry(forDisplayID: event.displayID)
            ?? ScreenGeometryProvider.geometry(containingCGPoint: event.cgLocation)
        guard let geometry else { return }

        // Ignore menu bar clicks on a non-notched external display while managing a notched display.
        if !geometry.hasNotch, displayGeometries.contains(where: { $0.hasNotch }) {
            return
        }

        let previousOverflowFrame = latestSnapshot?.overflowIndicator?.cgFrame
        let clickHitKnownOverflow = previousOverflowFrame.map { $0.insetBy(dx: -14, dy: -8).contains(event.cgLocation) } ?? false

        overflowProbeTask?.cancel()
        overflowProbeTask = Task { @MainActor [weak self] in
            // Allow MenuBarAgent ~110ms to toggle its native overflow state (`menu-bar-overflow-indicator-expanded`)
            // and render live icons on the left of the notch.
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled, let self else { return }

            let probed = await self.axService.probeOverflowIndicatorWithElement(forDisplayCGFrame: geometry.cgScreenFrame)
            guard !Task.isCancelled else { return }

            let overflow = probed?.info
            if let el = probed?.element {
                self.cachedOverflowElement = el
            }

            let clickHitLiveOverflow = overflow.map { $0.cgFrame.insetBy(dx: -14, dy: -8).contains(event.cgLocation) } ?? false
            let clickedOverflowButton = clickHitKnownOverflow || clickHitLiveOverflow

            if overflow?.isExpanded == true {
                let wasExpanded = self.isExpandedInlineMode
                self.isExpandedInlineMode = true
                if !wasExpanded, let snapshot = self.latestSnapshot, snapshot.displayID == geometry.displayID {
                    self.renderCurrentMode(using: snapshot, anchorAppKitX: nil, resetScroll: true)
                }
                await self.refreshInventory(targetGeometry: geometry, captureLiveIcons: true)
                return
            }

            if clickedOverflowButton {
                // User clicked `»` to collapse native overflow -> return to Passive Mode.
                self.isExpandedInlineMode = false
                await self.refreshInventory(targetGeometry: geometry, captureLiveIcons: false)
                return
            }

            // Click landed elsewhere on the top menu bar (e.g. an app menu like `Ablage` or a right-of-notch icon).
            if self.isExpandedInlineMode {
                self.isExpandedInlineMode = false
                if let snapshot = self.latestSnapshot {
                    self.renderCurrentMode(using: snapshot, anchorAppKitX: nil, resetScroll: true)
                } else {
                    self.panelController.dismiss(animated: false)
                }
            }
        }
    }

    // MARK: - Internal Setup

    /// Only creates a menu bar icon when the user explicitly opts in via Settings (default OFF: zero extra icon).
    private func syncStatusBarItemVisibility() {
        if settings.showMenuBarStatusIcon {
            if statusBarController == nil {
                statusBarController = StatusBarItemController(
                    onToggleBar: { [weak self] in
                        self?.toggleBarFromStatusItem()
                    },
                    onOpenSettings: { [weak self] in
                        self?.openSettings(tab: .general)
                    },
                    onRefreshIcons: { [weak self] in
                        self?.refreshInventoryNow()
                    },
                    onToggleFilterMode: { [weak self] in
                        self?.toggleFilterMode()
                    },
                    isShowingAllItems: { [weak self] in
                        self?.settings.filterMode == .allItems
                    },
                    onQuit: {
                        NSApp.terminate(nil)
                    }
                )
            }
        } else {
            statusBarController?.teardown()
            statusBarController = nil
        }
    }

    private func wirePanelCallbacks() {
        panelController.onVisibilityChanged = { [weak self] isVisible, cgFrame in
            guard let self else { return }
            self.statusBarController?.setBarOpen(isVisible)
            self.scrollMonitor?.updateContext(
                geometries: self.displayGeometries,
                settings: self.settings,
                isBarOpen: isVisible,
                barCGFrame: cgFrame
            )
        }

        panelController.onSelectItem = { [weak self] item, tileCGFrame in
            self?.handleIconClick(item: item, tileCGFrame: tileCGFrame, secondary: false)
        }

        panelController.onSecondarySelectItem = { [weak self] item, tileCGFrame in
            self?.handleIconClick(item: item, tileCGFrame: tileCGFrame, secondary: true)
        }

        panelController.onTogglePinItem = { [weak self] item in
            self?.togglePinned(item: item)
        }

        panelController.onActivateApp = { [weak self] item in
            guard let self else { return }
            if self.settings.autoCloseAfterClick {
                self.panelController.dismiss(animated: false)
            }
            self.actionExecutor.activateOwningApp(for: item)
        }

        panelController.onRequestAccessibility = { [weak self] in
            self?.openSettings(tab: .permissions)
        }

        panelController.onShowAllItems = { [weak self] in
            guard let self else { return }
            var updated = self.settings
            updated.filterMode = .allItems
            self.settings = updated
        }

        panelController.onOpenSettings = { [weak self] in
            self?.openSettings(tab: .general)
        }

        panelController.onQuitApp = {
            NSApp.terminate(nil)
        }

        panelController.onPromoteToExpanded = { [weak self] in
            guard let self, !self.isExpandedInlineMode else { return }
            self.isExpandedInlineMode = true
            if let snapshot = self.latestSnapshot {
                self.renderCurrentMode(using: snapshot, anchorAppKitX: self.lastAnchorX, resetScroll: false)
            }
        }

        panelController.onExitExpanded = { [weak self] clickedInsideMenuBar in
            guard let self else { return }
            if clickedInsideMenuBar {
                // Let `handleMenuBarClick` coordinate cleanly when the user clicked the top menu bar row (e.g. `»`).
                self.exitExpandedMode(collapseNativeOverflow: false)
            } else {
                self.exitExpandedMode(collapseNativeOverflow: true)
            }
        }
    }

    private func handleIconClick(item: ClassifiedMenuBarItem, tileCGFrame: CGRect, secondary: Bool) {
        let handle = cachedHandles[item.id]
        let slotFallback = cachedSlotFallbackHandles[item.id]
        let overflow = latestSnapshot?.overflowIndicator
        let overflowElement = cachedOverflowElement
        let targetDisplay = latestSnapshot?.geometry.cgScreenFrame

        let suppressDeadline = Date().addingTimeInterval(0.85)
        suppressMenuBarClickUntil = suppressDeadline
        panelController.suppressDismissUntil = suppressDeadline
        panelController.activeMenuOwnerPID = item.item.ownerPID

        if settings.autoCloseAfterClick {
            isExpandedInlineMode = false
            panelController.dismiss(animated: false)
        } else {
            panelController.setSelectedItemID(item.id)
        }

        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(25))
            let setClickThrough: @MainActor @Sendable (Bool) -> Void = { [weak self] enabled in
                self?.panelController.setClickThrough(enabled)
            }
            let outcome: MenuBarActionOutcome
            if secondary {
                outcome = await self.actionExecutor.triggerSecondaryAction(
                    for: item,
                    cachedHandle: handle,
                    slotFallbackHandle: slotFallback,
                    overflowElement: overflowElement,
                    targetDisplayCGFrame: targetDisplay,
                    anchorTileCGFrame: tileCGFrame,
                    setPanelClickThrough: setClickThrough
                )
            } else {
                outcome = await self.actionExecutor.triggerPrimaryAction(
                    for: item,
                    cachedHandle: handle,
                    slotFallbackHandle: slotFallback,
                    overflowIndicator: overflow,
                    overflowElement: overflowElement,
                    targetDisplayCGFrame: targetDisplay,
                    anchorTileCGFrame: tileCGFrame,
                    setPanelClickThrough: setClickThrough
                )
            }

            if case .openedMirroredMenu(let mirroredItems, let donorCGFrame, let reopenHandle) = outcome,
               !mirroredItems.isEmpty,
               self.panelController.isPresented {
                let menuDeadline = Date().addingTimeInterval(0.65)
                self.suppressMenuBarClickUntil = menuDeadline
                self.panelController.suppressDismissUntil = menuDeadline
                self.panelController.presentMirroredMenu(mirroredItems, belowTileCGFrame: tileCGFrame) { [weak self] chosen in
                    guard let self else { return }
                    let execDeadline = Date().addingTimeInterval(0.85)
                    self.suppressMenuBarClickUntil = execDeadline
                    self.panelController.suppressDismissUntil = execDeadline
                    Task { [weak self] in
                        guard let self else { return }
                        await self.actionExecutor.triggerMirroredMenuItem(
                            chosen,
                            ownerPID: item.item.ownerPID,
                            axIdentifier: item.item.axIdentifier,
                            donorCGFrame: donorCGFrame,
                            reopenHandle: reopenHandle,
                            targetDisplayCGFrame: targetDisplay
                        )
                    }
                }
            }

            if !self.isExpandedInlineMode, self.settings.alwaysShowInFreeLeftSpace, let snapshot = self.latestSnapshot {
                try? await Task.sleep(for: .milliseconds(600))
                if !self.isExpandedInlineMode {
                    self.renderCurrentMode(using: snapshot, anchorAppKitX: nil, resetScroll: false)
                }
            }
        }
    }

    private func setupScrollMonitor() {
        scrollMonitor = MenuBarScrollMonitor(
            onScrollTrigger: { [weak self] triggerEvent in
                self?.handleMenuBarScrollTrigger(triggerEvent)
            },
            onMenuBarClick: { [weak self] clickEvent in
                self?.handleMenuBarClick(clickEvent)
            }
        )
    }

    private func syncScrollMonitor() {
        guard let scrollMonitor else { return }
        let needsMonitor = settings.enableMenuBarScrollTrigger || settings.attachToNativeOverflow
        if !needsMonitor {
            scrollMonitor.stop()
            scrollMonitorStatus = .inactive
            return
        }

        if scrollMonitor.status == .active {
            scrollMonitor.updateContext(
                geometries: displayGeometries,
                settings: settings,
                isBarOpen: panelController.isPresented,
                barCGFrame: panelController.currentCGFrame
            )
            scrollMonitorStatus = scrollMonitor.status
        } else {
            scrollMonitorStatus = scrollMonitor.start(
                geometries: displayGeometries,
                settings: settings,
                isBarOpen: panelController.isPresented,
                barCGFrame: panelController.currentCGFrame
            )
        }
    }

    private func handleAccessibilityGranted() {
        logger.info("Accessibility permission granted; activating MenuBarScrollMonitor and initial AX scan.")
        syncScrollMonitor()
        Task { [weak self] in
            await self?.refreshInventory(captureLiveIcons: true)
        }
    }

    // MARK: - System Notifications

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter

        let screenObserver = nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleScreenReconfiguration()
            }
        }

        let spaceObserver = ws.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExpandedInlineMode = false
                self.panelController.dismiss(animated: false)
                self.scheduleAppMenuRealignment()
            }
        }

        let wakeObserver = ws.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isExpandedInlineMode = false
                self.panelController.dismiss(animated: false)
                self.scheduleScreenReconfiguration()
            }
        }

        let activateObserver = ws.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleAppMenuRealignment()
            }
        }

        let launchObserver = ws.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleInventoryRefreshAfterAppLifecycleChange()
            }
        }

        let terminateObserver = ws.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleInventoryRefreshAfterAppLifecycleChange()
            }
        }

        defaultNotificationObservers = [screenObserver]
        workspaceNotificationObservers = [spaceObserver, wakeObserver, activateObserver, launchObserver, terminateObserver]

        let lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.panelController.dismiss(animated: false)
            }
        }

        let reopenSettingsObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.openSettingsDistributedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.openSettings(tab: .general)
            }
        }

        distributedObservers = [lockObserver, reopenSettingsObserver]
    }

    private func removeSystemObservers() {
        let nc = NotificationCenter.default
        for observer in defaultNotificationObservers {
            nc.removeObserver(observer)
        }
        defaultNotificationObservers.removeAll()

        let ws = NSWorkspace.shared.notificationCenter
        for observer in workspaceNotificationObservers {
            ws.removeObserver(observer)
        }
        workspaceNotificationObservers.removeAll()

        let dnc = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            dnc.removeObserver(observer)
        }
        distributedObservers.removeAll()
    }

    private func scheduleScreenReconfiguration() {
        isExpandedInlineMode = false
        panelController.dismiss(animated: false)
        screenChangeDebounceTask?.cancel()
        screenChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            let managed = self.preferredManagedDisplayGeometry()
            self.syncScrollMonitor()
            if self.permissions.hasAccessibilityPermission {
                await self.refreshInventory(targetGeometry: managed, captureLiveIcons: true)
            }
        }
    }

    private func scheduleAppMenuRealignment() {
        appActivationDebounceTask?.cancel()
        appActivationDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(85))
            guard !Task.isCancelled, let self, self.permissions.hasAccessibilityPermission else { return }
            guard let geometry = self.preferredManagedDisplayGeometry() else {
                return
            }

            if let menuBounds = await self.axService.measureFrontmostAppMenuBounds(
                forDisplayCGFrame: geometry.cgScreenFrame,
                notchMinCGX: geometry.cgNotchRect?.minX
            ) {
                self.appleLogoLeadingReservedWidth = min(76, max(36, menuBounds.appleLogoEndCGX - geometry.cgScreenFrame.minX))
                self.compactLeadingReservedWidth = max(0, menuBounds.compactTitleEndCGX - geometry.cgScreenFrame.minX)
                self.fullMenusLeadingReservedWidth = max(0, menuBounds.fullMenusEndCGX - geometry.cgScreenFrame.minX)
            }

            if let snapshot = self.latestSnapshot, snapshot.displayID == geometry.displayID {
                self.renderCurrentMode(using: snapshot, anchorAppKitX: self.lastAnchorX, resetScroll: false)
            } else {
                await self.refreshInventory(targetGeometry: geometry, captureLiveIcons: true)
            }
        }
    }

    private func scheduleInventoryRefreshAfterAppLifecycleChange() {
        appActivationDebounceTask?.cancel()
        appActivationDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.permissions.hasAccessibilityPermission else { return }
            await self.refreshInventory(captureLiveIcons: true)
        }
    }
}
