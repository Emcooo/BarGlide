# BarGlide

**BarGlide** ist ein geplantes natives macOS-Werkzeug (ab macOS 27) für MacBooks mit Notch, das ausgeblendete Menüleisten-Icons in einer **horizontal scrollbaren Leiste** zugänglich macht.

> **Status:** Repository eingerichtet — die Umsetzung der App erfolgt in einer separaten Entwicklungssitzung (siehe [Issue #1](https://github.com/Emcooo/BarGlide/issues/1)).

## Ziel & gewünschtes Verhalten

Seit macOS 27 verwaltet `MenuBarAgent` Status-Icons zentral und versteckt überlaufende Icons hinter Apples nativem Überlauf-Pfeil (`«`). Auf MacBooks mit Notch reicht der verfügbare Platz links von der Notch beim Aufklappen jedoch oft nicht für alle versteckten Icons.

**BarGlide** soll genau diese Lücke schließen:
- **Rechts von der Notch** bleiben die wichtigsten Icons dauerhaft sichtbar.
- Über einen **Pfeil** (bzw. direktes Scrollen im oberen Menüleisten-Bereich) lassen sich die übrigen Icons öffnen.
- **Mausrad (hoch/runter)** verschiebt die Icons flüssig **nach links und rechts**.
- **Trackpad (links/rechts wischen)** verschiebt die Icons ebenfalls flüssig **nach links und rechts**.
- **Klick auf ein Icon** öffnet direkt das jeweilige App-Menü.

## Geprüfte Ausgangslage (macOS 27.3 auf diesem Mac)

- **System:** macOS 27.3 (`arm64`), Xcode 27.2 / Swift 6.4.2, `xcodegen` installiert.
- **Menüleisten-Prozess:** Status-Items laufen unter `com.apple.MenuBarAgent` (`layer=25`), inklusive nativem Überlauf-Button (`AXButton` mit Identifier `menu-bar-overflow-indicator`) und Sortierpräferenz `TrailingItemPreferredPositions` in `com.apple.MenuBarAgent`.
- **Rechte für die geplante Umsetzung:**
  - `AXUIElement` (Bedienungshilfen) liest alle Status-Items inklusive zugehöriger App-Namen, Positionen und `AXPress`-Aktion aus.
  - `ScreenCaptureKit` (`SCScreenshotManager.captureImage` auf dem `MenuBarAgent`-Fenster) kann Live-Ausschnitte der Icons erfassen.
  - `NSScreen.auxiliaryTopLeftArea` und `auxiliaryTopRightArea` liefern die exakten Notch-Grenzen.

## Regeln für dieses Repository

Siehe [CLAUDE.md](CLAUDE.md) (und [AGENTS.md](AGENTS.md)):
- Alle Builds und Tests lokal ausführen; keine GitHub-Actions-CI-Workflows anlegen.
- Privates Repository unter `Emcooo` — strikt getrennt von Arbeits- und Kundenprojekten.
