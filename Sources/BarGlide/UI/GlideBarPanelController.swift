import AppKit
import BarGlideCore
import CoreGraphics
import Foundation
import QuartzCore

/// Borderless, non-activating floating panel for BarGlide's horizontal icon strip.
/// Intentionally does not shadow `NSWindow.isVisible`.
@MainActor
private final class GlideBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Lightweight floating tooltip bubble shown cleanly below a hovered icon tile.
@MainActor
private final class HoverTooltipPanel: NSPanel {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false

        let effectView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 7
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: effectView.centerYAnchor)
        ])

        contentView = effectView
    }

    func show(text: String, belowAnchorAppKitRect anchorRect: CGRect, on screenFrame: CGRect) {
        label.stringValue = text
        label.sizeToFit()
        let width = min(240, max(56, ceil(label.frame.width) + 18))
        let height: CGFloat = 24

        let unclampedX = anchorRect.midX - width * 0.5
        let clampedX = max(screenFrame.minX + 8, min(unclampedX, screenFrame.maxX - width - 8))
        let y = max(screenFrame.minY + 8, anchorRect.minY - height - 5)

        setFrame(NSRect(x: clampedX.rounded(), y: y.rounded(), width: width, height: height), display: true)
        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }
}

/// Manages the lifecycle, flush inline positioning, seamless menu bar appearance matching,
/// and outside-click dismissal of `GlideBarPanel`.
@MainActor
final class GlideBarPanelController {
    var onVisibilityChanged: ((Bool, CGRect?) -> Void)?
    var onSelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onSecondarySelectItem: ((ClassifiedMenuBarItem) -> Void)?
    var onTogglePinItem: ((ClassifiedMenuBarItem) -> Void)?
    var onActivateApp: ((DiscoveredMenuBarItem) -> Void)?
    var onRequestAccessibility: (() -> Void)?
    var onShowAllItems: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuitApp: (() -> Void)?
    var onPromoteToExpanded: (() -> Void)?
    /// Called when the user clicks outside an expanded bar or presses Escape.
    /// `clickedInsideMenuBar` is `true` when the outside click landed on the top menu bar row (e.g. Apple's `»` button).
    var onExitExpanded: ((_ clickedInsideMenuBar: Bool) -> Void)?

    private let panel: GlideBarPanel
    private let effectView: NSVisualEffectView
    private let stripView: GlideBarStripView
    private let tooltipPanel = HoverTooltipPanel()

    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastToggleTimestamp: Date = .distantPast
    private var currentScreenFrame: CGRect = .zero
    private var currentMenuBarAppKitRect: CGRect = .zero
    private var showTooltips: Bool = true
    private var tooltipDelayTask: Task<Void, Never>?
    private(set) var isExpandedPresentation: Bool = false

    var isPresented: Bool {
        panel.isVisible
    }

    var currentCGFrame: CGRect? {
        guard panel.isVisible else { return nil }
        return ScreenGeometryProvider.coordinateConverter().appKitToCG(rect: panel.frame)
    }

    init() {
        let initialRect = NSRect(x: 0, y: 0, width: 320, height: BarLayoutMetrics.default.defaultPanelHeight)
        let panel = GlideBarPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none

        let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: initialRect.size))
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .menu
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.masksToBounds = true

        let stripView = GlideBarStripView(frame: effectView.bounds)
        stripView.autoresizingMask = [.width, .height]
        effectView.addSubview(stripView)
        panel.contentView = effectView

        self.panel = panel
        self.effectView = effectView
        self.stripView = stripView

        wireStripCallbacks()
    }

    private func wireStripCallbacks() {
        stripView.onSelectItem = { [weak self] item in
            self?.tooltipPanel.hide()
            self?.onSelectItem?(item)
        }
        stripView.onSecondarySelectItem = { [weak self] item in
            self?.tooltipPanel.hide()
            self?.onSecondarySelectItem?(item)
        }
        stripView.onTogglePinItem = { [weak self] item in
            self?.onTogglePinItem?(item)
        }
        stripView.onActivateApp = { [weak self] item in
            self?.tooltipPanel.hide()
            self?.onActivateApp?(item)
        }
        stripView.onRequestAccessibility = { [weak self] in
            self?.dismiss(animated: false)
            self?.onRequestAccessibility?()
        }
        stripView.onShowAllItems = { [weak self] in
            self?.onShowAllItems?()
        }
        stripView.onOpenSettings = { [weak self] in
            self?.dismiss(animated: false)
            self?.onOpenSettings?()
        }
        stripView.onQuitApp = { [weak self] in
            self?.onQuitApp?()
        }
        stripView.onRequestDismiss = { [weak self] in
            self?.handleDismissRequest(clickedInsideMenuBar: false)
        }
        stripView.onPromoteToExpanded = { [weak self] in
            self?.onPromoteToExpanded?()
        }
        stripView.onHoverItemChanged = { [weak self] tile, localTileRect in
            self?.handleHoverChange(tile: tile, localTileRect: localTileRect)
        }
    }

    private func handleDismissRequest(clickedInsideMenuBar: Bool) {
        if let onExitExpanded {
            onExitExpanded(clickedInsideMenuBar)
        } else {
            dismiss(animated: false)
        }
    }

    func canToggleNow() -> Bool {
        Date().timeIntervalSince(lastToggleTimestamp) > 0.22
    }

    /// Presents or updates the strip using a precomputed `BarPanelLayout` in either Passive or Expanded mode.
    func present(
        state: GlideBarContentState,
        layout: BarPanelLayout,
        geometry: ScreenMenuBarGeometry,
        settings: BarGlideSettings,
        backdropCapture: MenuBarBackdropCapture?,
        isExpanded: Bool,
        resetScroll: Bool
    ) {
        lastToggleTimestamp = Date()
        showTooltips = settings.showHoverTooltips
        currentScreenFrame = geometry.appKitScreenFrame
        currentMenuBarAppKitRect = CGRect(
            x: geometry.appKitScreenFrame.minX,
            y: geometry.appKitScreenFrame.maxY - geometry.menuBarHeight,
            width: geometry.appKitScreenFrame.width,
            height: geometry.menuBarHeight
        )
        isExpandedPresentation = isExpanded

        let wasVisible = panel.isVisible
        applySurfaceChrome(isInline: layout.isInlineInMenuBar, backdropCapture: backdropCapture)

        panel.setFrame(layout.appKitFrame, display: true)
        stripView.configure(
            state: state,
            settings: settings,
            isInlineInMenuBar: layout.isInlineInMenuBar,
            backdropCapture: backdropCapture,
            resetScroll: resetScroll || !wasVisible
        )

        if !wasVisible {
            if layout.isInlineInMenuBar || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            } else {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.12
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        } else {
            panel.orderFrontRegardless()
        }

        if isExpanded {
            installDismissMonitors()
            panel.makeFirstResponder(stripView)
        } else {
            removeDismissMonitors()
        }

        onVisibilityChanged?(true, currentCGFrame)
    }

    /// Convenience overload computing layout internally (used for permission prompts or floating states).
    func present(
        state: GlideBarContentState,
        geometry: ScreenMenuBarGeometry,
        settings: BarGlideSettings,
        backdropCapture: MenuBarBackdropCapture?,
        leadingReservedWidth: CGFloat,
        anchorAppKitX: CGFloat?,
        resetScroll: Bool
    ) {
        let itemCount: Int
        let contentWidthOverride: CGFloat?
        switch state {
        case .items(let tiles):
            itemCount = tiles.count
            contentWidthOverride = GlideBarContentState.totalContentWidth(for: tiles)
        case .empty, .missingAccessibility:
            itemCount = 0
            contentWidthOverride = nil
        }

        let layout = BarLayoutCalculator.calculate(
            itemCount: itemCount,
            geometry: geometry,
            placement: settings.barPlacement,
            anchorAppKitX: anchorAppKitX,
            maxWidthRatio: settings.maxBarWidthRatio,
            leadingReservedWidth: leadingReservedWidth,
            contentWidthOverride: contentWidthOverride
        )

        present(
            state: state,
            layout: layout,
            geometry: geometry,
            settings: settings,
            backdropCapture: backdropCapture,
            isExpanded: true,
            resetScroll: resetScroll
        )
    }

    func handleExternalScroll(_ sample: ScrollWheelSample) {
        guard panel.isVisible else { return }
        stripView.applyScrollSample(sample)
    }

    func dismiss(animated: Bool) {
        isExpandedPresentation = false
        guard panel.isVisible else { return }
        lastToggleTimestamp = Date()
        removeDismissMonitors()
        cancelTooltip()
        stripView.stopAnimations()

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            panel.alphaValue = 1
            onVisibilityChanged?(false, nil)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
                self.onVisibilityChanged?(false, nil)
            }
        }
    }

    // MARK: - Surface Appearance

    private func applySurfaceChrome(isInline: Bool, backdropCapture: MenuBarBackdropCapture?) {
        if isInline {
            panel.hasShadow = false
            effectView.layer?.cornerRadius = 0
            effectView.layer?.borderWidth = 0
            effectView.layer?.borderColor = nil

            if let backdropCapture {
                // Exact 1:1 Retina wallpaper image is drawn opaquely inside `stripView` — keep effectView unobtrusive.
                effectView.material = .hudWindow
                effectView.state = .inactive
                panel.appearance = NSAppearance(named: backdropCapture.isDark ? .darkAqua : .aqua)
            } else {
                // Fallback when Screen Recording permission is not yet active: sleek translucent dark glass, NEVER bright white.
                effectView.material = .hudWindow
                effectView.state = .active
                panel.appearance = NSAppearance(named: .darkAqua)
            }
        } else {
            panel.hasShadow = true
            panel.appearance = nil
            effectView.material = .hudWindow
            effectView.state = .active
            effectView.layer?.cornerRadius = 11
            effectView.layer?.borderWidth = 0.75
            effectView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        }
    }

    // MARK: - Tooltip Handling

    private func handleHoverChange(tile: GlideBarTileModel?, localTileRect: CGRect?) {
        cancelTooltip()
        guard showTooltips, panel.isVisible, let tile, let localTileRect else { return }

        let anchorRect = panel.convertToScreen(stripView.convert(localTileRect, to: nil))
        let screenFrame = currentScreenFrame
        let displayName = tile.displayName

        tooltipDelayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, self.panel.isVisible else { return }
            self.tooltipPanel.show(text: displayName, belowAnchorAppKitRect: anchorRect, on: screenFrame)
        }
    }

    private func cancelTooltip() {
        tooltipDelayTask?.cancel()
        tooltipDelayTask = nil
        tooltipPanel.hide()
    }

    // MARK: - Transient Dismiss Monitors

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible, self.isExpandedPresentation else { return }
                let mouseLocation = NSEvent.mouseLocation
                if !self.panel.frame.insetBy(dx: -2, dy: -2).contains(mouseLocation) {
                    let clickedMenuBar = self.currentMenuBarAppKitRect.insetBy(dx: -2, dy: -2).contains(mouseLocation)
                    self.handleDismissRequest(clickedInsideMenuBar: clickedMenuBar)
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                MainActor.assumeIsolated {
                    self?.handleDismissRequest(clickedInsideMenuBar: false)
                }
                return nil
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }
}
