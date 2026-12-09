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
/// ScreenCaptureKit icon capture, `CGEventTap` scroll interception, floating strip UI,
/// and Settings state.
@MainActor
@Observable
final class BarGlideCoordinator {
    let permissions = PermissionManager()

    var settings: BarGlideSettings {
        didSet {
            settingsStore.save(settings)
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
    private var lastAnchorX: CGFloat?
    private var activeRefreshTask: Task<Void, Never>?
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
        // Apply a short global Accessibility messaging timeout so a hung third-party app never stalls BarGlide.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.18)

        displayGeometries = ScreenGeometryProvider.allGeometries()
        permissions.refreshStatus()
        permissions.setOnAccessibilityGranted { [weak self] in
            self?.handleAccessibilityGranted()
        }

        wirePanelCallbacks()
        setupStatusBarItem()
        setupScrollMonitor()
        installSystemObservers()

        if permissions.hasAccessibilityPermission {
            syncScrollMonitor()
            Task { [weak self] in
                await self?.refreshInventory(captureLiveIcons: false)
            }
        } else {
            permissions.startPollingWhileAwaitingPermissions()
            openSettings(tab: .permissions)
        }
    }

    func stop() {
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        screenChangeDebounceTask?.cancel()
        screenChangeDebounceTask = nil
        permissions.stopPolling()
        panelController.dismiss(animated: false)
        scrollMonitor?.stop()
        statusBarController?.teardown()
        removeSystemObservers()
    }

    // MARK: - User Actions

    func toggleBarFromStatusItem() {
        guard panelController.canToggleNow() else { return }

        if panelController.isPresented {
            panelController.dismiss(animated: true)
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

        let scanResult = await axService.scan()
        isMenuBarAgentDetected = scanResult.isMenuBarAgentRunning

        if scanResult.isSessionLocked {
            panelController.dismiss(animated: false)
            return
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

        // Immediately hydrate panel with cached images so the bar feels instantaneous.
        let quickCached = await captureService.cachedIcons(for: snapshot.allItems)
        for (id, payload) in quickCached {
            cachedIcons[id] = payload
        }
        if panelController.isPresented {
            renderPanel(using: snapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
        }

        // Follow up with a single coalesced ScreenCaptureKit capture for sharp live Retina crops.
        if captureLiveIcons && permissions.hasScreenRecordingPermission {
            let request = IconCaptureRequest(
                displayCGFrame: geometry.cgScreenFrame,
                backingScaleFactor: geometry.backingScaleFactor,
                items: snapshot.allItems
            )
            let updatedIcons = await captureService.captureIcons(for: request)
            for (id, payload) in updatedIcons {
                cachedIcons[id] = payload
            }
            if panelController.isPresented, let currentSnapshot = latestSnapshot {
                renderPanel(using: currentSnapshot, anchorAppKitX: lastAnchorX, resetScroll: false)
            }
        }
    }

    // MARK: - Presentation & Scroll Handling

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
                anchorAppKitX: anchorAppKitX,
                resetScroll: true
            )
            return
        }

        // Show immediately using the latest snapshot if available for zero perceived latency.
        if let snapshot = latestSnapshot, snapshot.displayID == targetGeometry.displayID {
            renderPanel(using: snapshot, anchorAppKitX: anchorAppKitX, resetScroll: true)
            if let initialScrollSample {
                panelController.handleExternalScroll(initialScrollSample)
            }
        } else {
            panelController.present(
                state: .empty(totalVisibleCount: 0),
                geometry: targetGeometry,
                settings: settings,
                anchorAppKitX: anchorAppKitX,
                resetScroll: true
            )
        }

        // Kick off fresh AX + ScreenCaptureKit scan to keep items and glyphs up to date.
        activeRefreshTask?.cancel()
        activeRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshInventory(targetGeometry: targetGeometry, captureLiveIcons: true)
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

        panelController.present(
            state: state,
            geometry: snapshot.geometry,
            settings: settings,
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

    // MARK: - Internal Setup

    private func setupStatusBarItem() {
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
        scrollMonitor = MenuBarScrollMonitor { [weak self] triggerEvent in
            self?.handleMenuBarScrollTrigger(triggerEvent)
        }
    }

    private func syncScrollMonitor() {
        guard let scrollMonitor else { return }
        if !settings.enableMenuBarScrollTrigger {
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
        distributedObservers = [lockObserver]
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
