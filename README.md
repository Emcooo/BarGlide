# BarGlide

**BarGlide** ist ein natives macOS-Werkzeug (ab macOS 27) für MacBooks mit Notch (und externe Bildschirme), das ausgeblendete Menüleisten-Icons in einer **flüssig horizontal scrollbaren Leiste** zugänglich macht.

> **Status:** MVP-Umsetzung erstellt (siehe [Issue #1](https://github.com/Emcooo/BarGlide/issues/1)) — lokale Build-, Test- und Live-Prüfung auf macOS 27.3 über `./Scripts/verify-local.sh`.

## Ziel & Verhalten

Seit macOS 27 verwaltet `com.apple.MenuBarAgent` Status-Icons zentral und versteckt überlaufende Icons hinter Apples nativem Überlauf-Pfeil (`«`). Auf MacBooks mit Notch reicht der verfügbare Platz links von der Notch beim Aufklappen jedoch oft nicht für alle versteckten Icons.

**BarGlide** schließt genau diese Lücke:
- **Rechts von der Notch** bleiben die wichtigsten Icons dauerhaft sichtbar.
- Über **BarGlides Menüleisten-Pfeil (`‹`)** oder **direktes Scrollen im oberen Menüleisten-Bereich** (`CGEventTap`) öffnet sich die horizontal scrollbare Leiste (wahlweise *unter der Menüleiste* oder *inline links neben der Notch*).
- **Mausrad (hoch/runter)** verschiebt die Icons flüssig **nach links und rechts** (120Hz-ProMotion-fähige `CADisplayLink`-Physik, 0 % Idle-Last im Ruhezustand).
- **Trackpad (links/rechts wischen)** verschiebt die Icons 1:1 samt nativer Trägheit und sanftem Rand-Rückprall.
- **Klick auf ein Icon** öffnet direkt das jeweilige App-Menü (`AXPress` / `AXShowMenu` mit sicherem Fallback); **Rechtsklick** bietet Direktaktionen (Sekundärmenü, Anpinnen, App in den Vordergrund).

## Architektur

- **`BarGlideCore`** (`Sources/BarGlideCore/`): Testbare Kernlogik für Koordinatenkonvertierung (AppKit ↔ CoreGraphics über mehrere Displays), Notch-Geometrie (`auxiliaryTopLeftArea` / `auxiliaryTopRightArea`), Layout-Berechnung, Retina-Crop-Rechtecke, `MenuBarItemClassifier`, `ScrollInputMapper`, `ScrollPhysicsEngine`, `TrailingItemPositionsParser` und System-Icon-Fallbacks.
- **`BarGlide`** (`Sources/BarGlide/`): Native `LSUIElement`-App für macOS 27 mit:
  - `MenuBarAXService`: Liest `com.apple.MenuBarAgent` (`AXGroup -> AXApplication` / `AXButton`, `menu-bar-overflow-indicator`) sowie parallel `AXExtrasMenuBar` aller laufenden Apps (mit 180 ms Messaging-Timeout und Lockscreen-Erkennung).
  - `MenuBarCaptureService`: Erfasst Retina-Ausschnitte über `ScreenCaptureKit` (`SCScreenshotManager.captureImage`) mit Request-Coalescing, Timeout-Schutz, In-Memory-Cache und App-Icon-/SF-Symbol-Fallbacks ohne Bildschirmaufnahme.
  - `MenuBarScrollMonitor`: Schlanker `.scrollWheel`-`CGEventTap` mit automatischer Wiederaktivierung nach Timeout.
  - `GlideBarPanelController` & `GlideBarStripView`: Nicht-aktivierendes Glas-Panel mit flüssigem Horizontal-Scrollen, Rand-Fades, Hover-Tooltips, Tastaturnavigation (`←`/`→`/`⏎`/`Esc`) sowie sauberen Leer- und Berechtigungszuständen.
  - `SettingsView`: Einstellungen für Scroll-Verhalten, Leistenposition, Icon-/Notch-Übersicht, Anmeldeobjekt (`SMAppService`) und Berechtigungs-Assistent.
- **`BarGlideTests`** (`Tests/BarGlideTests/`): Umfassende Unit-Tests für alle Kernmodule und Edge Cases.

## Lokal bauen & testen (macOS 27.3)

Voraussetzungen: macOS 27+, Xcode 27+, `xcodegen`.

```bash
chmod +x Scripts/verify-local.sh
./Scripts/verify-local.sh
```

Oder einzeln:

```bash
xcodegen generate
xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Debug -destination "platform=macOS" build
xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Debug -destination "platform=macOS" test
```

> **Hinweis zur Signatur & Berechtigungen (TCC):** Standardmäßig verwendet `project.yml` Ad-hoc-Signierung (`CODE_SIGN_IDENTITY: "-"`), damit lokale CLI-Builds ohne Team-ID direkt durchlaufen. Um die macOS-Freigaben (*Bedienungshilfen* und *Bildschirmaufnahme*) über mehrere Rebuilds hinweg stabil zu behalten, empfiehlt sich lokal in Xcode eine feste eigene Code-Signing-Identität (z. B. ein lokales Zertifikat aus der Schlüsselbundverwaltung oder Apple Development).

## Berechtigungen

- **Bedienungshilfen (`Accessibility`, erforderlich):** Liest Status-Items aus `MenuBarAgent` / `AXExtrasMenuBar`, erkennt Scroll-Gesten im Menüleisten-Bereich (`CGEventTap`) und öffnet angeklickte Menüs (`AXPress`).
- **Bildschirmaufnahme (`ScreenCaptureKit`, empfohlen):** Zeigt Live-Retina-Ausschnitte der Menüleisten-Icons an. Ohne diese Berechtigung arbeitet BarGlide direkt im Fallback-Modus mit App-Icons und SF Symbols.

## Regeln für dieses Repository

Siehe [CLAUDE.md](CLAUDE.md) (und [AGENTS.md](AGENTS.md)):
- Alle Builds und Tests lokal ausführen; keine GitHub-Actions-CI-Workflows anlegen.
- Privates Repository unter `Emcooo` — strikt getrennt von Arbeits- und Kundenprojekten.
