import AppKit
import Foundation

/// Controls BarGlide's own fixed-width status item in the macOS menu bar.
/// - Left-click toggles the horizontal scrollable bar.
/// - Right-click opens a compact native options menu.
/// - Smoothly rotates a vector template chevron while open (respecting Reduce Motion) with zero idle CPU.
@MainActor
final class StatusBarItemController: NSObject {
    private let statusItem: NSStatusItem
    private let onToggleBar: () -> Void
    private let onOpenSettings: () -> Void
    private let onRefreshIcons: () -> Void
    private let onToggleFilterMode: () -> Void
    private let isShowingAllItems: () -> Bool
    private let onQuit: () -> Void

    private var currentAngleDegrees: CGFloat = 0
    private var targetAngleDegrees: CGFloat = 0
    private var animationTimer: Timer?
    private var animationStartDate: Date?
    private var animationStartAngle: CGFloat = 0
    private let animationDuration: TimeInterval = 0.16

    init(
        onToggleBar: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onRefreshIcons: @escaping () -> Void,
        onToggleFilterMode: @escaping () -> Void,
        isShowingAllItems: @escaping () -> Bool,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: 24)
        self.onToggleBar = onToggleBar
        self.onOpenSettings = onOpenSettings
        self.onRefreshIcons = onRefreshIcons
        self.onToggleFilterMode = onToggleFilterMode
        self.isShowingAllItems = isShowingAllItems
        self.onQuit = onQuit

        super.init()

        statusItem.autosaveName = "com.emcooo.barglide.toggle"
        configureButton()
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusButtonClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.toolTip = "BarGlide – Klick zum Öffnen, Rechtsklick für Optionen"
        button.setAccessibilityLabel("BarGlide Menüleisten-Erweiterung")
        renderChevron(angleDegrees: 0)
    }

    /// Updates the chevron rotation state (`true` = rotated downward while bar is open).
    func setBarOpen(_ isOpen: Bool) {
        let nextTarget: CGFloat = isOpen ? -90 : 0
        guard abs(nextTarget - targetAngleDegrees) > 0.1 else { return }
        targetAngleDegrees = nextTarget

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopAnimation()
            currentAngleDegrees = nextTarget
            renderChevron(angleDegrees: nextTarget)
            return
        }

        animationStartDate = Date()
        animationStartAngle = currentAngleDegrees

        guard animationTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepAnimation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    /// Best-effort AppKit X center of BarGlide's status button if exposed by the system.
    /// On macOS 27 `MenuBarAgent` may omit per-item windows, returning `nil` safely.
    func anchorAppKitCenterX() -> CGFloat? {
        guard let frame = statusItem.button?.window?.frame, frame.width > 0 else {
            return nil
        }
        return frame.midX
    }

    func teardown() {
        stopAnimation()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    // MARK: - Actions

    @objc
    private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            onToggleBar()
            return
        }

        let isRightClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))

        if isRightClick {
            presentContextMenu(from: sender)
        } else {
            onToggleBar()
        }
    }

    private func presentContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu(title: "BarGlide")

        let toggleItem = NSMenuItem(
            title: "Scroll-Leiste ein-/ausblenden",
            action: #selector(menuToggleBar),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let filterItem = NSMenuItem(
            title: "Alle Menüleisten-Icons anzeigen",
            action: #selector(menuToggleFilterMode),
            keyEquivalent: ""
        )
        filterItem.target = self
        filterItem.state = isShowingAllItems() ? .on : .off
        menu.addItem(filterItem)

        let refreshItem = NSMenuItem(
            title: "Icons jetzt aktualisieren",
            action: #selector(menuRefreshIcons),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "Einstellungen & Berechtigungen …",
            action: #selector(menuOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "BarGlide beenden",
            action: #selector(menuQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggleBar() { onToggleBar() }
    @objc private func menuToggleFilterMode() { onToggleFilterMode() }
    @objc private func menuRefreshIcons() { onRefreshIcons() }
    @objc private func menuOpenSettings() { onOpenSettings() }
    @objc private func menuQuit() { onQuit() }

    // MARK: - Chevron Vector Rendering

    private func stepAnimation() {
        guard let startDate = animationStartDate else {
            stopAnimation()
            return
        }
        let elapsed = Date().timeIntervalSince(startDate)
        let progress = min(max(elapsed / animationDuration, 0), 1)
        // Smoothstep easing: 3t^2 - 2t^3
        let eased = progress * progress * (3 - 2 * progress)
        currentAngleDegrees = animationStartAngle + (targetAngleDegrees - animationStartAngle) * CGFloat(eased)
        renderChevron(angleDegrees: currentAngleDegrees)

        if progress >= 1 {
            currentAngleDegrees = targetAngleDegrees
            renderChevron(angleDegrees: currentAngleDegrees)
            stopAnimation()
        }
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animationStartDate = nil
    }

    private func renderChevron(angleDegrees: CGFloat) {
        guard let button = statusItem.button else { return }
        let canvasSize = NSSize(width: 18, height: 18)

        let image = NSImage(size: canvasSize, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: angleDegrees * .pi / 180.0)

            // Draw a crisp left-pointing chevron (`‹`) with balanced stroke weight.
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 2.4, y: 4.6))
            path.addLine(to: CGPoint(x: -2.4, y: 0))
            path.addLine(to: CGPoint(x: 2.4, y: -4.6))

            context.setStrokeColor(NSColor.labelColor.cgColor)
            context.setLineWidth(1.65)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        button.image = image
    }
}
