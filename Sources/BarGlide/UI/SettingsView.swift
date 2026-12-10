import AppKit
import BarGlideCore
import SwiftUI

/// Native SwiftUI Settings and Permission Onboarding window for BarGlide.
struct SettingsView: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        TabView(selection: $coordinator.selectedSettingsTab) {
            GeneralSettingsTab(coordinator: coordinator)
                .tabItem {
                    Label("General", systemImage: "slider.horizontal.3")
                }
                .tag(SettingsTab.general)

            IconsAndNotchTab(coordinator: coordinator)
                .tabItem {
                    Label("Icons & Notch", systemImage: "menubar.rectangle")
                }
                .tag(SettingsTab.icons)

            PermissionsTab(coordinator: coordinator)
                .tabItem {
                    Label("Permissions", systemImage: "lock.shield")
                }
                .tag(SettingsTab.permissions)
        }
        .padding(16)
        .frame(width: 560, height: 500)
    }
}

// MARK: - Tab 1: General

private struct GeneralSettingsTab: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        Form {
            Section("Menu Bar Controls (Left of Notch)") {
                Toggle(
                    "Continuously use free space left of the notch for overflow icons",
                    isOn: $coordinator.settings.alwaysShowInFreeLeftSpace
                )

                Toggle(
                    "Attach to Apple's native overflow button («)",
                    isOn: $coordinator.settings.attachToNativeOverflow
                )

                Toggle(
                    "Direct scrolling in the menu bar area",
                    isOn: $coordinator.settings.enableMenuBarScrollTrigger
                )

                Toggle(
                    "Click and drag horizontally to pan icons",
                    isOn: $coordinator.settings.enableClickAndDragPanning
                )

                Toggle(
                    "Map vertical mouse wheel (up/down) to horizontal glide",
                    isOn: $coordinator.settings.mapVerticalWheelToHorizontal
                )

                Toggle(
                    "Invert mouse wheel scroll direction",
                    isOn: $coordinator.settings.invertMouseWheelDirection
                )
                .disabled(!coordinator.settings.mapVerticalWheelToHorizontal)

                HStack {
                    Text("Scroll Speed")
                    Slider(
                        value: $coordinator.settings.scrollSensitivity,
                        in: 0.5...2.2,
                        step: 0.1
                    )
                    Text(String(format: "%.1f×", coordinator.settings.scrollSensitivity))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }

                HStack {
                    Text("Menu Bar Monitor (CGEventTap)")
                    Spacer()
                    ScrollMonitorStatusBadge(status: coordinator.scrollMonitorStatus)
                }
            }

            Section("Appearance") {
                Picker("Position", selection: $coordinator.settings.barPlacement) {
                    ForEach(BarPlacement.allCases, id: \.self) { placement in
                        Text(placement.localizedTitle).tag(placement)
                    }
                }

                Picker("Displayed Icons", selection: $coordinator.settings.filterMode) {
                    ForEach(BarFilterMode.allCases, id: \.self) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }

                Toggle("Automatically close strip after clicking an icon", isOn: $coordinator.settings.autoCloseAfterClick)
                Toggle("Show app name tooltip on hover", isOn: $coordinator.settings.showHoverTooltips)
                Toggle("Show subtle scroll indicator", isOn: $coordinator.settings.showScrollIndicator)
                Toggle("Show BarGlide icon in the menu bar", isOn: $coordinator.settings.showMenuBarStatusIcon)

                Text("Without its own menu bar icon, you can open Settings anytime by launching BarGlide again (e.g. via Spotlight) or right-clicking the scrollable strip.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("System") {
                Toggle(
                    "Launch BarGlide at login",
                    isOn: Binding(
                        get: { coordinator.launchAtLoginEnabled },
                        set: { coordinator.setLaunchAtLogin($0) }
                    )
                )

                if let error = coordinator.launchAtLoginError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("About BarGlide") {
                HStack(spacing: 12) {
                    if let icon = NSApp.applicationIconImage {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 36, height: 36)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BarGlide \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0")")
                            .font(.subheadline.weight(.semibold))
                        Text("Created by Emir Muminović · Apache License 2.0")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let url = URL(string: "https://github.com/Emcooo/BarGlide") {
                        Link("GitHub", destination: url)
                            .font(.caption.weight(.medium))
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ScrollMonitorStatusBadge: View {
    let status: ScrollMonitorStatus

    var body: some View {
        switch status {
        case .active:
            Label("Active", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption.weight(.medium))
        case .inactive:
            Label("Off", systemImage: "pause.circle")
                .foregroundStyle(.secondary)
                .font(.caption)
        case .missingPermission:
            Label("Accessibility Needed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption.weight(.medium))
        case .failedToCreateTap:
            Label("EventTap Failed", systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.caption.weight(.medium))
        }
    }
}

// MARK: - Tab 2: Icons & Notch

private struct IconsAndNotchTab: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Detected Menu Bar Icons")
                        .font(.headline)
                    Text("Your priority icons stay visible right of the notch; all hidden and overflow icons glide smoothly on the left.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(coordinator.diagnosticCopiedFeedback ? "Copied ✓" : "Copy Diagnostics") {
                    coordinator.copyDiagnosticReportToPasteboard()
                }
                .controlSize(.small)
                .disabled(coordinator.latestSnapshot == nil)

                Button {
                    coordinator.refreshInventoryNow()
                } label: {
                    if coordinator.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(coordinator.isRefreshing || !coordinator.permissions.hasAccessibilityPermission)
            }

            displayGeometrySummary

            if !coordinator.permissions.hasAccessibilityPermission {
                ContentUnavailableView(
                    "Accessibility Not Granted",
                    systemImage: "hand.raised.slash",
                    description: Text("Allow BarGlide in the Permissions tab to read status icons from MenuBarAgent.")
                )
            } else if let snapshot = coordinator.latestSnapshot {
                List {
                    Section("Left of Notch / Overflow (\(snapshot.scrollableItems.count))") {
                        if snapshot.scrollableItems.isEmpty {
                            Text("No icons are currently overflowed on this display.")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        } else {
                            ForEach(snapshot.scrollableItems) { item in
                                IconInventoryRow(
                                    item: item,
                                    onTogglePin: { coordinator.togglePinned(item: item) },
                                    onTrigger: { coordinator.triggerItemFromSettings(item) }
                                )
                            }
                        }
                    }

                    Section("Visible Right of Notch (\(snapshot.visibleRightOfNotchItems.count))") {
                        if snapshot.visibleRightOfNotchItems.isEmpty {
                            Text("No visible icons detected.")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        } else {
                            ForEach(snapshot.visibleRightOfNotchItems) { item in
                                IconInventoryRow(
                                    item: item,
                                    onTogglePin: { coordinator.togglePinned(item: item) },
                                    onTrigger: { coordinator.triggerItemFromSettings(item) }
                                )
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ContentUnavailableView(
                    "No Scan Yet",
                    systemImage: "menubar.rectangle",
                    description: Text("Click Refresh to inspect your macOS menu bar.")
                )
            }
        }
    }

    private var displayGeometrySummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(coordinator.displayGeometries, id: \.displayID) { geometry in
                HStack(spacing: 8) {
                    Image(systemName: geometry.hasNotch ? "laptopcomputer" : "display")
                        .foregroundStyle(geometry.hasNotch ? .blue : .secondary)
                    Text(geometry.localizedName)
                        .font(.caption.weight(.medium))
                    if geometry.hasNotch {
                        Text("Notch Detected")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.14), in: Capsule())
                    } else {
                        Text("External / No Notch")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    Text("Bar: \(Int(geometry.menuBarHeight)) pt · Right: \(Int(geometry.cgRightOfNotchRect.width)) pt")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct IconInventoryRow: View {
    let item: ClassifiedMenuBarItem
    let onTogglePin: () -> Void
    let onTrigger: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.item.displayName)
                    .font(.body)
                HStack(spacing: 6) {
                    Text(item.item.ownerName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if item.item.isSystemItem {
                        Text("System")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.16), in: Capsule())
                    }
                }
            }

            Spacer()

            Button("Open") {
                onTrigger()
            }
            .buttonStyle(.borderless)
            .font(.caption)

            Button {
                onTogglePin()
            } label: {
                Image(systemName: item.isPinnedRightOfNotch ? "pin.fill" : "pin")
                    .foregroundStyle(item.isPinnedRightOfNotch ? .blue : .secondary)
            }
            .buttonStyle(.borderless)
            .help(item.isPinnedRightOfNotch ? "Unpin priority mark" : "Pin as priority icon")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Tab 3: Permissions

private struct PermissionsTab: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("macOS 27 Permissions")
                    .font(.headline)

                Text("BarGlide runs 100% locally on your Mac and never sends any data over the network.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                PermissionCard(
                    title: "Accessibility (Required)",
                    subtitle: "Allows BarGlide to read status icons from com.apple.MenuBarAgent, attach to the native overflow button («), detect scroll gestures in the menu bar (CGEventTap), and open clicked app menus.",
                    isGranted: coordinator.permissions.hasAccessibilityPermission,
                    primaryButtonTitle: "Request",
                    onPrimaryAction: { coordinator.permissions.requestAccessibilityPermission() },
                    onOpenSystemSettings: { coordinator.permissions.openAccessibilitySettings() }
                )

                PermissionCard(
                    title: "Screen Recording (Recommended for Live 1:1 Icons & Seamless Backdrop)",
                    subtitle: "Allows ScreenCaptureKit to capture crisp 1:1 Retina menu bar glyphs and the exact wallpaper behind your menu bar. Without it, BarGlide automatically falls back to app icons and SF Symbols.",
                    isGranted: coordinator.permissions.hasScreenRecordingPermission,
                    primaryButtonTitle: "Request",
                    onPrimaryAction: { coordinator.permissions.requestScreenRecordingPermission() },
                    onOpenSystemSettings: { coordinator.permissions.openScreenRecordingSettings() }
                )

                if coordinator.permissions.screenRecordingRestartHintVisible {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.blue)
                        Text("After enabling Screen Recording, a quick relaunch of BarGlide is usually required.")
                            .font(.caption)
                        Spacer()
                        Button("Relaunch") {
                            coordinator.permissions.relaunchApplication()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }

                if !coordinator.isMenuBarAgentDetected {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text("Note: com.apple.MenuBarAgent was not detected. BarGlide is designed for macOS 27 or later.")
                            .font(.caption)
                    }
                    .padding(10)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack {
                    Spacer()
                    Button("Check Status") {
                        coordinator.permissions.refreshStatus()
                    }
                }
            }
            .padding(4)
        }
    }
}

private struct PermissionCard: View {
    let title: String
    let subtitle: String
    let isGranted: Bool
    let primaryButtonTitle: String
    let onPrimaryAction: () -> Void
    let onOpenSystemSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if isGranted {
                    Label("Granted", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption.weight(.semibold))
                } else {
                    Label("Required", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption.weight(.semibold))
                }
            }

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if !isGranted {
                    Button(primaryButtonTitle) {
                        onPrimaryAction()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button("Open System Settings") {
                    onOpenSystemSettings()
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}
