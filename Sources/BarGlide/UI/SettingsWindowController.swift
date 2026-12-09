import AppKit
import SwiftUI

/// Hosts `SettingsView` inside a standard reusable macOS window for an `LSUIElement` app.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private unowned let coordinator: BarGlideCoordinator

    init(coordinator: BarGlideCoordinator) {
        self.coordinator = coordinator
        let rootView = SettingsView(coordinator: coordinator)
        let hostingController = NSHostingController(rootView: rootView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "BarGlide Einstellungen"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 560, height: 470))
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func showAndActivate() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        // Stop permission polling when Settings closes if Accessibility is already granted.
        if coordinator.permissions.hasAccessibilityPermission {
            coordinator.permissions.stopPolling()
        }
    }
}
