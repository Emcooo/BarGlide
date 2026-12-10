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
            if panelController.isPresented, let activeSnapshot = latestSnapshot {
                renderPanel(using: activeSnapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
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
    private var cachedIcons: [MenuBarItemID: CapturedIconPayload] = [:]
    private var cachedBackdrop: MenuBarBackdropCapture?
    private var lastLeadingReservedWidth: CGFloat = 170
    private var lastAnchorX: CGFloat?
    private var activeRefreshTask: Task<Void, Never>?
    private var overflowProbeTask: Task<Void, Never>?
    private var screenChangeDebounceTask: Task<Void, Never>?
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

        if panelController.isPresented {
            panelController.dismiss(animated: false)
            return
        }

        let geometry = ScreenGeometryProvider.activeMouseScreenGeometry()
            ?? displayGeometries.first
        let anchorX = statusBarController?.anchorAppKitCenterX()
            ?? NSEvent.mouseLocation.x

        presentBar(on: geometry, anchorAppKitX: anchorX, initialScrollSample: nil)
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
        let overflow = latestSnapshot?.overflowIndicator
        Task { [weak self] in
            guard let self else { return }
            _ = await self.actionExecutor.triggerPrimaryAction(
                for: item,
                cachedHandle: handle,
                overflowIndicator: overflow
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

        let geometry = targetGeometry
            ?? ScreenGeometryProvider.activeMouseScreenGeometry()
            ?? ScreenGeometryProvider.allGeometries().first

        guard let geometry else { return }

        let scanResult = await axService.scan(targetDisplayCGFrame: geometry.cgScreenFrame)
        isMenuBarAgentDetected = scanResult.isMenuBarAgentRunning

        if scanResult.isSessionLocked {
            panelController.dismiss(animated: false)
            return
        }

        if let appTitleEndX = await axService.measureFrontmostAppTitleEndCGX(forDisplayCGFrame: geometry.cgScreenFrame) {
            lastLeadingReservedWidth = max(0, appTitleEndX - geometry.cgScreenFrame.minX)
        }

        cachedHandles = scanResult.elementHandles
        let preferredPositions = positionPreferences.readPreferredPositions()

        let snapshot = MenuBarItemClassifier.classify(
            rawItems: scanResult.rawItems,
            geometry: geometry,
            overflowIndicator: scanResult.overflowIndicator,
            pinnedIDs: settings.pinnedIDSet,
            preferredPositions: preferredPositions,
            excludedBundleIdentifier: Bundle.main.bundleIdentifier,
            excludedPID: ProcessInfo.processInfo.processIdentifier
        )
        latestSnapshot = snapshot

        let stripCGFrame = computeInlineStripCGFrame(
            for: geometry,
            leadingReservedWidth: lastLeadingReservedWidth
        )

        let quickCached = await captureService.cachedIcons(for: snapshot.allItems)
        for (id, payload) in quickCached {
            cachedIcons[id] = payload
        }
        if let backdrop = await captureService.cachedBackdropCapture(),
           backdrop.matches(stripCGFrame: stripCGFrame) {
            cachedBackdrop = backdrop
        }
        if panelController.isPresented {
            renderPanel(using: snapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
        }

        if captureLiveIcons && permissions.hasScreenRecordingPermission {
            let request = IconCaptureRequest(
                displayCGFrame: geometry.cgScreenFrame,
                menuBarCGFrame: geometry.cgMenuBarRect,
                stripCGFrame: stripCGFrame,
                backingScaleFactor: geometry.backingScaleFactor,
                items: snapshot.allItems
            )
            let captureOutput = await captureService.captureIconsAndBackdrop(for: request)
            for (id, payload) in captureOutput.icons {
                cachedIcons[id] = payload
            }
            if let backdrop = captureOutput.backdropCapture {
                cachedBackdrop = backdrop
            }
            if panelController.isPresented, let currentSnapshot = latestSnapshot {
                renderPanel(using: currentSnapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
            }
        }
    }

    // MARK: - Presentation, Scroll & Native Overflow Handling

    private func computeInlineStripCGFrame(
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

    private func presentBar(
        on geometry: ScreenMenuBarGeometry?,
        anchorAppKitX: CGFloat?,
        initialScrollSample: ScrollWheelSample?
    ) {
        permissions.refreshStatus()
        guard let targetGeometry = geometry ?? ScreenGeometryProvider.allGeometries().first else {
            return
        }
        lastAnchorX = anchorAppKitX

        guard permissions.hasAccessibilityPermission else {
            panelController.present(
                state: .missingAccessibility,
                geometry: targetGeometry,
                settings: settings,
                backdropCapture: cachedBackdrop,
                leadingReservedWidth: lastLeadingReservedWidth,
                anchorAppKitX: anchorAppKitX,
                resetScroll: true
            )
            return
        }

        let expectedStripFrame = computeInlineStripCGFrame(
            for: targetGeometry,
            leadingReservedWidth: lastLeadingReservedWidth
        )
        let hasMatchingBackdrop = cachedBackdrop?.matches(stripCGFrame: expectedStripFrame) == true
        let hasLiveCapturesForSnapshot: Bool = {
            guard let snapshot = latestSnapshot else { return false }
            let capturableBarItems = snapshot.itemsForBar(filterMode: settings.filterMode).filter { $0.isCapturableOnBar }
            guard !capturableBarItems.isEmpty else { return true }
            return capturableBarItems.contains { cachedIcons[$0.id] != nil }
        }()
        let canPresentImmediately = (latestSnapshot?.displayID == targetGeometry.displayID)
            && (!permissions.hasScreenRecordingPermission
                || (hasMatchingBackdrop && hasLiveCapturesForSnapshot)
                || settings.barPlacement == .belowMenuBar)

        if canPresentImmediately, let snapshot = latestSnapshot {
            let barItems = snapshot.itemsForBar(filterMode: settings.filterMode)
            if !barItems.isEmpty || initialScrollSample == nil {
                renderPanel(using: snapshot, anchorAppKitX: anchorAppKitX, resetScroll: true)
                if let initialScrollSample {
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
            guard !barItems.isEmpty || initialScrollSample == nil else { return }

            let wasPresented = self.panelController.isPresented
            self.renderPanel(using: snapshot, anchorAppKitX: anchorAppKitX, resetScroll: !wasPresented)
            if let initialScrollSample, self.panelController.isPresented {
                self.panelController.handleExternalScroll(initialScrollSample)
            }
        }
    }

    private func renderPanel(
        using snapshot: DisplayMenuBarSnapshot,
        anchorAppKitX: CGFloat?,
        resetScroll: Bool
    ) {
        let barItems = snapshot.itemsForBar(filterMode: settings.filterMode)
        let state: GlideBarContentState

        if barItems.isEmpty {
            state = .empty(totalVisibleCount: snapshot.visibleRightOfNotchItems.count)
        } else {
            let tiles = barItems.map { classified -> GlideBarTileModel in
                let rendered = MenuBarIconRenderer.image(for: classified, capturedPayloads: cachedIcons)
                return GlideBarTileModel(
                    classified: classified,
                    image: rendered.image,
                    isTemplate: rendered.isTemplate,
                    isLiveCapture: rendered.isLiveCapture
                )
            }
            state = .items(tiles)
        }

        let expectedStripFrame = computeInlineStripCGFrame(
            for: snapshot.geometry,
            leadingReservedWidth: lastLeadingReservedWidth
        )
        let matchedBackdrop = (cachedBackdrop?.matches(stripCGFrame: expectedStripFrame) == true)
            ? cachedBackdrop
            : nil

        panelController.present(
            state: state,
            geometry: snapshot.geometry,
            settings: settings,
            backdropCapture: matchedBackdrop,
            leadingReservedWidth: lastLeadingReservedWidth,
            anchorAppKitX: anchorAppKitX,
            resetScroll: resetScroll
        )
    }

    private func handleMenuBarScrollTrigger(_ event: MenuBarScrollTriggerEvent) {
        if panelController.isPresented {
            panelController.handleExternalScroll(event.sample)
            return
        }

        let geometry = ScreenGeometryProvider.geometry(forDisplayID: event.displayID)
            ?? ScreenGeometryProvider.geometry(containingCGPoint: event.cgLocation)
        let converter = ScreenGeometryProvider.coordinateConverter()
        let anchorAppKitX = converter.cgToAppKit(point: event.cgLocation).x

        presentBar(
            on: geometry,
            anchorAppKitX: anchorAppKitX,
            initialScrollSample: event.sample
        )
    }

    /// Invoked shortly after a click in the top menu bar row so BarGlide attaches seamlessly
    /// whenever the user clicks macOS 27's native `«` (`menu-bar-overflow-indicator`) button.
    private func handleMenuBarClick(_ event: MenuBarClickEvent) {
        guard settings.attachToNativeOverflow, permissions.hasAccessibilityPermission else {
            return
        }

        let geometry = ScreenGeometryProvider.geometry(forDisplayID: event.displayID)
            ?? ScreenGeometryProvider.geometry(containingCGPoint: event.cgLocation)
        guard let geometry else { return }

        let previousOverflowFrame = latestSnapshot?.overflowIndicator?.cgFrame
        let clickHitKnownOverflow = previousOverflowFrame.map { $0.insetBy(dx: -14, dy: -8).contains(event.cgLocation) } ?? false

        overflowProbeTask?.cancel()
        overflowProbeTask = Task { @MainActor [weak self] in
            // Allow MenuBarAgent ~105ms to toggle its native overflow state and lay out left-of-notch icons.
            try? await Task.sleep(for: .milliseconds(105))
            guard !Task.isCancelled, let self else { return }

            let overflow = await self.axService.probeOverflowIndicator(forDisplayCGFrame: geometry.cgScreenFrame)
            guard !Task.isCancelled else { return }

            let clickHitLiveOverflow = overflow.map { $0.cgFrame.insetBy(dx: -14, dy: -8).contains(event.cgLocation) } ?? false
            let clickedOverflowButton = clickHitKnownOverflow || clickHitLiveOverflow

            if overflow?.isExpanded == true {
                await self.refreshInventory(targetGeometry: geometry, captureLiveIcons: true)
                guard !Task.isCancelled else { return }
                if let snapshot = self.latestSnapshot {
                    let barItems = snapshot.itemsForBar(filterMode: self.settings.filterMode)
                    if !barItems.isEmpty {
                        self.renderPanel(using: snapshot, anchorAppKitX: nil, resetScroll: !self.panelController.isPresented)
                    }
                }
                return
            }

            if clickedOverflowButton {
                await self.refreshInventory(targetGeometry: geometry, captureLiveIcons: true)
                guard !Task.isCancelled else { return }
                if let snapshot = self.latestSnapshot {
                    let hasExpandedLeftIcons = snapshot.allItems.contains(where: { $0.placement == .leftOfNotch })
                    let barItems = snapshot.itemsForBar(filterMode: self.settings.filterMode)
                    if hasExpandedLeftIcons && !barItems.isEmpty {
                        self.renderPanel(using: snapshot, anchorAppKitX: nil, resetScroll: !self.panelController.isPresented)
                        return
                    }
                }
            }

            if self.panelController.isPresented {
                self.panelController.dismiss(animated: false)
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

        panelController.onSelectItem = { [weak self] item in
            self?.handleIconClick(item: item, secondary: false)
        }

        panelController.onSecondarySelectItem = { [weak self] item in
            self?.handleIconClick(item: item, secondary: true)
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
    }

    private func handleIconClick(item: ClassifiedMenuBarItem, secondary: Bool) {
        let handle = cachedHandles[item.id]
        let overflow = latestSnapshot?.overflowIndicator

        if settings.autoCloseAfterClick {
            panelController.dismiss(animated: false)
        }

        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(30))
            if secondary {
                _ = await self.actionExecutor.triggerSecondaryAction(for: item, cachedHandle: handle)
            } else {
                _ = await self.actionExecutor.triggerPrimaryAction(
                    for: item,
                    cachedHandle: handle,
                    overflowIndicator: overflow
                )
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
                self?.panelController.dismiss(animated: false)
            }
        }

        let wakeObserver = ws.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.panelController.dismiss(animated: false)
                self?.scheduleScreenReconfiguration()
            }
        }

        defaultNotificationObservers = [screenObserver]
        workspaceNotificationObservers = [spaceObserver, wakeObserver]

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
        panelController.dismiss(animated: false)
        screenChangeDebounceTask?.cancel()
        screenChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.displayGeometries = ScreenGeometryProvider.allGeometries()
            self.syncScrollMonitor()
        }
    }
}
