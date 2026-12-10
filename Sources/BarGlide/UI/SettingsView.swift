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
                    Label("Allgemein", systemImage: "slider.horizontal.3")
                }
                .tag(SettingsTab.general)

            IconsAndNotchTab(coordinator: coordinator)
                .tabItem {
                    Label("Icons & Notch", systemImage: "menubar.rectangle")
                }
                .tag(SettingsTab.icons)

            PermissionsTab(coordinator: coordinator)
                .tabItem {
                    Label("Berechtigungen", systemImage: "lock.shield")
                }
                .tag(SettingsTab.permissions)
        }
        .padding(16)
        .frame(width: 560, height: 500)
    }
}

// MARK: - Tab 1: Allgemein

private struct GeneralSettingsTab: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        Form {
            Section("Menüleisten-Steuerung (links neben der Notch)") {
                Toggle(
                    "Freien Platz links neben der Notch dauerhaft für weitere Icons nutzen",
                    isOn: $coordinator.settings.alwaysShowInFreeLeftSpace
                )

                Toggle(
                    "An Apples nativen Überlauf-Pfeil («) andocken",
                    isOn: $coordinator.settings.attachToNativeOverflow
                )

                Toggle(
                    "Direktes Scrollen im Menüleisten-Bereich",
                    isOn: $coordinator.settings.enableMenuBarScrollTrigger
                )

                Toggle(
                    "Mit gedrückter Maustaste links/rechts verschieben",
                    isOn: $coordinator.settings.enableClickAndDragPanning
                )

                Toggle(
                    "Mausrad (hoch/runter) horizontal verschieben",
                    isOn: $coordinator.settings.mapVerticalWheelToHorizontal
                )

                Toggle(
                    "Mausrad-Richtung umkehren",
                    isOn: $coordinator.settings.invertMouseWheelDirection
                )
                .disabled(!coordinator.settings.mapVerticalWheelToHorizontal)

                HStack {
                    Text("Scroll-Geschwindigkeit")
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
                    Text("Menüleisten-Monitor (CGEventTap)")
                    Spacer()
                    ScrollMonitorStatusBadge(status: coordinator.scrollMonitorStatus)
                }
            }

            Section("Darstellung") {
                Picker("Position", selection: $coordinator.settings.barPlacement) {
                    ForEach(BarPlacement.allCases, id: \.self) { placement in
                        Text(placement.localizedTitle).tag(placement)
                    }
                }

                Picker("Angezeigte Icons", selection: $coordinator.settings.filterMode) {
                    ForEach(BarFilterMode.allCases, id: \.self) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }

                Toggle("Leiste nach Icon-Klick automatisch schließen", isOn: $coordinator.settings.autoCloseAfterClick)
                Toggle("App-Namen beim Überfahren anzeigen", isOn: $coordinator.settings.showHoverTooltips)
                Toggle("Dezenten Scroll-Indikator anzeigen", isOn: $coordinator.settings.showScrollIndicator)
                Toggle("Eigenes BarGlide-Icon in der Menüleiste anzeigen", isOn: $coordinator.settings.showMenuBarStatusIcon)

                Text("Ohne eigenes Icon öffnest du diese Einstellungen jederzeit durch erneutes Starten von BarGlide (z. B. über Spotlight) oder per Rechtsklick auf die Scroll-Leiste.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("System") {
                Toggle(
                    "BarGlide bei Anmeldung starten",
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

            Section("Über BarGlide") {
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
                        Text("Entwickelt von Emir Muminović · Apache License 2.0")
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
            Label("Aktiv", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption.weight(.medium))
        case .inactive:
            Label("Aus", systemImage: "pause.circle")
                .foregroundStyle(.secondary)
                .font(.caption)
        case .missingPermission:
            Label("Bedienungshilfen fehlen", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption.weight(.medium))
        case .failedToCreateTap:
            Label("EventTap fehlgeschlagen", systemImage: "xmark.octagon.fill")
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
                    Text("Erkannte Menüleisten-Icons")
                        .font(.headline)
                    Text("Rechts von der Notch bleiben deine wichtigsten Icons sichtbar; alle übrigen erscheinen links neben der Notch zum Scrollen und Verschieben.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(coordinator.diagnosticCopiedFeedback ? "Kopiert ✓" : "Diagnose kopieren") {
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
                        Label("Aktualisieren", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(coordinator.isRefreshing || !coordinator.permissions.hasAccessibilityPermission)
            }

            displayGeometrySummary

            if !coordinator.permissions.hasAccessibilityPermission {
                ContentUnavailableView(
                    "Bedienungshilfen nicht freigegeben",
                    systemImage: "hand.raised.slash",
                    description: Text("Bitte erlaube BarGlide im Tab „Berechtigungen“, um Status-Icons aus MenuBarAgent auszulesen.")
                )
            } else if let snapshot = coordinator.latestSnapshot {
                List {
                    Section("Links neben der Notch / Überlauf (\(snapshot.scrollableItems.count))") {
                        if snapshot.scrollableItems.isEmpty {
                            Text("Aktuell sind keine Icons im Überlauf auf diesem Bildschirm.")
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

                    Section("Rechts von der Notch sichtbar (\(snapshot.visibleRightOfNotchItems.count))") {
                        if snapshot.visibleRightOfNotchItems.isEmpty {
                            Text("Keine sichtbaren Icons erkannt.")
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
                    "Noch kein Scan durchgeführt",
                    systemImage: "menubar.rectangle",
                    description: Text("Klicke auf „Aktualisieren“, um die Menüleiste auszulesen.")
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
                        Text("Notch erkannt")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.14), in: Capsule())
                    } else {
                        Text("Extern / Ohne Notch")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    Text("Leiste: \(Int(geometry.menuBarHeight)) pt · Rechts: \(Int(geometry.cgRightOfNotchRect.width)) pt")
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

            Button("Öffnen") {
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
            .help(item.isPinnedRightOfNotch ? "Markierung entfernen" : "Als wichtig markieren")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Tab 3: Berechtigungen

private struct PermissionsTab: View {
    @Bindable var coordinator: BarGlideCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("macOS-27-Berechtigungen")
                    .font(.headline)

                Text("BarGlide arbeitet vollständig lokal auf deinem Mac und sendet keinerlei Daten ins Netzwerk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                PermissionCard(
                    title: "Bedienungshilfen (Erforderlich)",
                    subtitle: "Ermöglicht das Auslesen von com.apple.MenuBarAgent, das Andocken an den Überlauf-Pfeil («), das Scrollen im Menüleisten-Bereich (CGEventTap) und das Öffnen angeklickter App-Menüs via AXPress.",
                    isGranted: coordinator.permissions.hasAccessibilityPermission,
                    primaryButtonTitle: "Anfragen",
                    onPrimaryAction: { coordinator.permissions.requestAccessibilityPermission() },
                    onOpenSystemSettings: { coordinator.permissions.openAccessibilitySettings() }
                )

                PermissionCard(
                    title: "Bildschirmaufnahme (Empfohlen für Live-Icons & nahtlosen Hintergrund)",
                    subtitle: "Erlaubt ScreenCaptureKit, Retina-Ausschnitte der Menüleisten-Icons sowie die exakte Hintergrundfarbe der Menüleiste zu erfassen. Ohne diese Freigabe nutzt BarGlide automatisch App-Icons und SF Symbols.",
                    isGranted: coordinator.permissions.hasScreenRecordingPermission,
                    primaryButtonTitle: "Anfragen",
                    onPrimaryAction: { coordinator.permissions.requestScreenRecordingPermission() },
                    onOpenSystemSettings: { coordinator.permissions.openScreenRecordingSettings() }
                )

                if coordinator.permissions.screenRecordingRestartHintVisible {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.blue)
                        Text("Nach dem Aktivieren der Bildschirmaufnahme ist häufig ein kurzer Neustart von BarGlide erforderlich.")
                            .font(.caption)
                        Spacer()
                        Button("Neu starten") {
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
                        Text("Hinweis: com.apple.MenuBarAgent wurde aktuell nicht gefunden. BarGlide ist für macOS 27 ausgelegt.")
                            .font(.caption)
                    }
                    .padding(10)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack {
                    Spacer()
                    Button("Status prüfen") {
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
                    Label("Erteilt", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption.weight(.semibold))
                } else {
                    Label("Ausstehend", systemImage: "exclamationmark.circle.fill")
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

                Button("Systemeinstellungen öffnen") {
                    onOpenSystemSettings()
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }
}
