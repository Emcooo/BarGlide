import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Observation

/// Manages macOS privacy permissions required by BarGlide:
/// - **Accessibility (`AXUIElement` & `CGEventTap`)**: Required to read `MenuBarAgent` items, intercept menu bar scrolling, and open clicked app menus.
/// - **Screen Recording (`ScreenCaptureKit`)**: Optional/recommended to display crisp Retina icon snapshots from `MenuBarAgent`. Without it, BarGlide falls back cleanly to app icons and SF Symbols.
@MainActor
@Observable
final class PermissionManager {
    private(set) var hasAccessibilityPermission: Bool
    private(set) var hasScreenRecordingPermission: Bool
    private(set) var screenRecordingRestartHintVisible: Bool = false

    private var pollTimer: Timer?
    private var onAccessibilityGranted: (() -> Void)?
    private var onScreenRecordingGranted: (() -> Void)?

    init() {
        self.hasAccessibilityPermission = AXIsProcessTrusted()
        self.hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    func setOnAccessibilityGranted(_ handler: @escaping () -> Void) {
        self.onAccessibilityGranted = handler
    }

    func setOnScreenRecordingGranted(_ handler: @escaping () -> Void) {
        self.onScreenRecordingGranted = handler
    }

    /// Refreshes both permission states synchronously without triggering system prompts.
    func refreshStatus() {
        let previousAccessibility = hasAccessibilityPermission
        let previousScreenRecording = hasScreenRecordingPermission

        hasAccessibilityPermission = AXIsProcessTrusted()
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()

        if !previousAccessibility && hasAccessibilityPermission {
            onAccessibilityGranted?()
        }
        if !previousScreenRecording && hasScreenRecordingPermission {
            screenRecordingRestartHintVisible = true
            onScreenRecordingGranted?()
        }
    }

    /// Triggers the macOS Accessibility trust prompt once (only on explicit user action).
    func requestAccessibilityPermission() {
        let options: [CFString: Any] = ["AXTrustedCheckOptionPrompt" as CFString: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        refreshStatus()
        startPollingWhileAwaitingPermissions()
    }

    /// Triggers the macOS Screen Recording access request once (only on explicit user action).
    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshStatus()
        screenRecordingRestartHintVisible = true
        startPollingWhileAwaitingPermissions()
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Accessibility.
    func openAccessibilitySettings() {
        openPrivacyPane("Privacy_Accessibility")
        startPollingWhileAwaitingPermissions()
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Screen & System Audio Recording.
    func openScreenRecordingSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
        screenRecordingRestartHintVisible = true
        startPollingWhileAwaitingPermissions()
    }

    /// Polls permission status every 1.5 seconds while waiting for the user to toggle a switch in System Settings.
    /// Automatically stops once both permissions are granted to keep idle CPU usage at 0%.
    func startPollingWhileAwaitingPermissions() {
        guard pollTimer == nil else { return }
        guard !hasAccessibilityPermission || !hasScreenRecordingPermission else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshStatus()
                if self.hasAccessibilityPermission && self.hasScreenRecordingPermission {
                    self.stopPolling()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Relaunches BarGlide so newly granted macOS Screen Recording TCC tokens take effect immediately.
    func relaunchApplication() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false

        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, error in
            guard error == nil else { return }
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
