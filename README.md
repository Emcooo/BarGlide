# BarGlide

**BarGlide** ist ein natives macOS-Dienstprogramm (ab macOS 27) für MacBooks mit Notch (und externe Displays), das versteckte Menüleisten-Icons in einer **horizontal scrollbaren Leiste** zugänglich macht.

## Warum BarGlide?

Seit macOS 27 verwaltet `MenuBarAgent` alle Status-Icons gemeinsam und versteckt überlaufende Icons hinter Apples nativem Doppelpfeil (`«`). Auf kompakten MacBook-Displays reicht der Platz links neben der Notch beim Aufklappen jedoch oft nicht für alle Icons aus.

**BarGlide** löst das genau so:
- **Rechts von der Notch** bleiben deine wichtigsten Icons dauerhaft sichtbar.
- Über den **BarGlide-Pfeil** (oder per Scrollen im oberen Menüleisten-Bereich) öffnest du eine schlanke, scrollbare Icon-Leiste.
- **Mausrad (hoch/runter)** verschiebt die Icons flüssig **nach links und rechts**.
- **Trackpad (links/rechts wischen)** verschiebt die Icons ebenfalls flüssig **nach links und rechts**.
- **Klick auf ein Icon** öffnet direkt das echte Menü der jeweiligen App.

## Voraussetzungen & Berechtigungen

- **macOS 27** (Apple Silicon / Universal)
- **Bedienungshilfen (Accessibility):** Erforderlich, um versteckte Status-Icons in `MenuBarAgent` auszulesen, Klicks weiterzuleiten und Scroll-Gesten im Menüleisten-Bereich abzufangen.
- **Bildschirmaufnahme (optional, empfohlen):** Ermöglicht Live-Retina-Vorschaubilder der echten Menüleisten-Icons über `ScreenCaptureKit`. Ohne diese Berechtigung nutzt BarGlide automatisch die jeweiligen App-Icons mit Tooltip-Namen als Fallback.

## Architektur (Kurzüberblick)

- **MenuBarScanner (`AXUIElement`):** Liest Status-Items und den nativen Overflow-Indikator (`menu-bar-overflow-indicator`) aus `com.apple.MenuBarAgent`, ordnet sie anhand `TrailingItemPreferredPositions` und trennt sichtbare Icons rechts von der Notch von ausgeblendeten Overflow-Icons.
- **IconCaptureService (`ScreenCaptureKit` + App-Icon-Fallback):** Erstellt bei Bedarf hochauflösende Ausschnitte der Status-Icons aus dem `MenuBarAgent`-Fenster.
- **BarGlidePanel & HorizontalScrollStrip (`AppKit`):** Schlanke schwebende Glas-Leiste (wahlweise direkt in der Menüleiste links von der Notch oder knapp unterhalb der Menüleiste) mit Unterstützung für vertikales Mausrad-zu-Horizontal-Scrollen und Trackpad-Gesten.
- **GlobalScrollMonitor (`CGEventTap`):** Erkennt optional direktes Scrollen über der Menüleiste zum schnellen Durchblättern.

## Lokal bauen und testen

```bash
xcodegen generate
xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Debug test
xcodebuild -project BarGlide.xcodeproj -scheme BarGlide -configuration Release build
```
