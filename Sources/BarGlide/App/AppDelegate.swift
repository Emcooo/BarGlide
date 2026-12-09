import AppKit
import Foundation

/// AppKit lifecycle delegate for BarGlide.
/// Enforces single-instance execution, skips live UI startup when hosted under `XCTest`,
/// and guarantees deterministic teardown of event taps and monitors on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: BarGlideCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Guard against launching UI/event taps if ever loaded into an XCTest host.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        // Prevent duplicate running instances of BarGlide.
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let currentPID = ProcessInfo.processInfo.processIdentifier
            if running.contains(where: { $0.processIdentifier != currentPID && !$0.isTerminated }) {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        let coordinator = BarGlideCoordinator()
        self.coordinator = coordinator
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
        coordinator = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
