import AppKit
import Foundation

/// AppKit lifecycle delegate for BarGlide.
/// Enforces single-instance execution (opening Settings on the running instance if relaunched),
/// skips live UI startup when hosted under `XCTest`, and guarantees clean teardown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: BarGlideCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        // If BarGlide is already running, ask the existing instance to show Settings and exit cleanly.
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let currentPID = ProcessInfo.processInfo.processIdentifier
            if running.contains(where: { $0.processIdentifier != currentPID && !$0.isTerminated }) {
                DistributedNotificationCenter.default().post(
                    name: BarGlideCoordinator.openSettingsDistributedNotification,
                    object: nil
                )
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        let coordinator = BarGlideCoordinator()
        self.coordinator = coordinator
        coordinator.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator?.openSettings(tab: .general)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
        coordinator = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
