<div align="center">
  <img src="docs/assets/app-icon.png" alt="BarGlide App-Icon" width="116" height="116" />

  <h1>BarGlide</h1>

  <p>
    <strong>Die nahtlos scrollbare Menüleiste für macOS 27 — direkt links neben der Notch.</strong><br />
    Scrollt alle versteckten Menüleisten-Icons flüssig per Mausrad, Logitech-Daumenrad oder Trackpad, während die originale Apple-Menüleiste im Ruhezustand komplett sauber bleibt.
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-27%2B-0ea5e9?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 27+" />
    <img src="https://img.shields.io/badge/Swift-6.0-f05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6.0" />
    <img src="https://img.shields.io/badge/ProMotion-120%20Hz-6366f1?style=for-the-badge" alt="120 Hz ProMotion" />
    <img src="https://img.shields.io/badge/Lizenz-Apache--2.0-10b981?style=for-the-badge" alt="Apache-2.0 Lizenz" />
    <img src="https://img.shields.io/badge/Datenschutz-100%25%20Lokal-1e293b?style=for-the-badge" alt="100% Lokal" />
  </p>
</div>

<br />

<p align="center">
  <img src="docs/assets/hero-showcase.png" alt="BarGlide Vorschau: Eingeklappte Original-Apple-Menüleiste vs. aufgeklappte, flüssig scrollbare Leiste links neben der Notch" width="100%" />
</p>

---

## Warum BarGlide?

Seit **macOS 27** verwaltet `com.apple.MenuBarAgent` Status-Icons zentral und sammelt überlaufende Symbole hinter Apples Überlauf-Pfeil (`«`). Wer viele Werkzeuge in der Menüleiste nutzt, stößt auf MacBooks mit **Notch** schnell an die Grenzen: Selbst beim Aufklappen reicht der Platz links von der Notch nicht für alle Symbole — die äußersten Icons verschwinden komplett.

**BarGlide** löst genau dieses Problem im originalen macOS-Look:

- **Im Ruhezustand 100 % unsichtbar:** Kein eigenes BarGlide-Icon, keine überladenen Symbole neben *Hilfe*, keine störende zweite Leiste unter der Menüleiste.
- **Beim Scrollen sofort bereit:** Sobald du oben in der Menüleiste scrollst oder auf `«` klickst, öffnet sich die Leiste bündig zwischen dem Apple-Logo (``) und der Notch — auf dem echten 1:1-Wallpaper deiner Menüleiste.
- **Deine wichtigsten Icons bleiben immer rechts:** Alles, was du rechts von der Notch behalten willst, bleibt jederzeit sichtbar; alles andere gleitet links davon nahtlos vorbei.

---

## Bedienung & Highlights

<p align="center">
  <img src="docs/assets/interaction-modes.png" alt="Bedienung: Mausrad & Logitech-Daumenrad, 120 Hz Trackpad & Klick-Ziehen, Bleibt offen & öffnet vor Ort" width="100%" />
</p>

### Steuerung auf einen Blick

| Geste / Eingabe | Aktion in BarGlide |
| :--- | :--- |
| **Mausrad (hoch / runter)** oben in der Menüleiste | Öffnet BarGlide und verschiebt die Icons flüssig nach links & rechts |
| **Logitech-Daumenrad** (`Logi Options+`) oder **Shift + Mausrad** | Seitliches Scrollen funktioniert direkt — inklusive feiner Sub-Pixel-Schritte |
| **Trackpad (2 Finger links / rechts)** | 1:1-Gleiten mit natürlicher macOS-Trägheit und sanftem Rand-Rückprall |
| **Klicken & Ziehen** in der Leiste | Direktes Verschieben per Maus mit weichem Auslauf |
| **Klick auf ein Icon** | Hält die gescrollte Position offen und öffnet das Menü/Popover direkt darunter |
| **Rechtsklick** auf ein Icon | Sekundärmenü, Favoriten-Markierung, App aktivieren oder BarGlide-Einstellungen |
| **Klick außerhalb** oder **`Esc`** | Schließt die scrollbare Leiste wieder sauber zurück in den Originalzustand |

> **Tipp:** Weil BarGlide standardmäßig kein eigenes Symbol in deiner Menüleiste belegt, öffnest du die Einstellungen jederzeit per **Rechtsklick auf die Scroll-Leiste** oder durch erneutes Öffnen von **BarGlide** über Spotlight.

---

## Multi-Monitor-Intelligenz

<p align="center">
  <img src="docs/assets/multi-monitor-flow.png" alt="Multi-Monitor-Unterstützung zwischen externem Breitbild-Monitor und MacBook Pro mit Notch" width="100%" />
</p>

Auf schmaleren MacBook-Displays lässt `MenuBarAgent` besonders weit links liegende Drittanbieter-Icons oft komplett weg, während sie auf einem angeschlossenen Breitbild-Monitor noch alle sichtbar sind. BarGlide erkennt diese Icons automatisch, erfasst ihre echten 1:1-Menüleisten-Symbole und sorgt dafür, dass **Menüs und Popovers beim Anklicken direkt auf deinem MacBook-Bildschirm unter dem gewählten Icon erscheinen** — statt auf den anderen Monitor zu springen.

---

## Installation & Lokal bauen

**Voraussetzungen:** macOS 27+, Xcode 27+, [`xcodegen`](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/Emcooo/BarGlide.git
cd BarGlide
chmod +x Scripts/verify-local.sh Scripts/install-and-run.sh

# Projekt erzeugen, bauen, testen, nach /Applications/BarGlide.app installieren & starten
./Scripts/install-and-run.sh
```

> **Nur bauen & Unit-Tests ausführen (ohne Installation):** `./Scripts/verify-local.sh`

### Benötigte macOS-Berechtigungen (100 % lokal)

BarGlide arbeitet vollständig offline auf deinem Mac und sendet keinerlei Daten ins Netzwerk.

1. **Bedienungshilfen (Erforderlich):** Liest die Status-Icons aus `com.apple.MenuBarAgent`, erkennt Scroll-Gesten im Menüleisten-Bereich (`CGEventTap`) und öffnet angeklickte App-Menüs.
2. **Bildschirmaufnahme (Empfohlen):** Erfasst per `ScreenCaptureKit` die echten 1:1-Retina-Icons sowie den originalen Wallpaper-Hintergrund deiner Menüleiste. Ohne diese Freigabe nutzt BarGlide automatisch schlanke System- und App-Symbole.

> **Hinweis zur Code-Signatur:** `Scripts/install-and-run.sh` signiert `/Applications/BarGlide.app` automatisch mit einer vorhandenen lokalen *Apple Development*-Identität, damit deine macOS-Berechtigungen über spätere Updates hinweg erhalten bleiben.

---

## Architektur

```mermaid
flowchart LR
    A["com.apple.MenuBarAgent\n& AXExtrasMenuBar"] --> B["MenuBarAXService\n& SlotMetadataMatcher"]
    C["ScreenCaptureKit\n1:1 Icons & Wallpaper"] --> D["MenuBarCaptureService"]
    E["Mausrad · Logi-Daumenrad\nTrackpad (CGEventTap)"] --> F["ScrollInputMapper\n& ScrollPhysicsEngine"]
    B --> G["BarGlideCoordinator"]
    D --> G
    F --> G
    G --> H["GlideBarPanelController\n& GlideBarStripView (120 Hz)"]
    H --> I["MenuBarActionExecutor\nAXPress · Popover-Anker · NSMenu-Spiegelung"]
```

- **`Sources/BarGlideCore/`** — Vollständig isoliert getestete Kernlogik (Koordinatenkonvertierung über mehrere Displays, Notch-Geometrie, Layout-Berechnung, Icon-Klassifizierung, Scroll-Mapping & 120-Hz-Federphysik).
- **`Sources/BarGlide/`** — Native macOS-27-`LSUIElement`-App mit `MenuBarAXService`, `MenuBarCaptureService`, `MenuBarScrollMonitor`, `MenuBarActionExecutor`, `GlideBarPanelController`, `GlideBarStripView` und SwiftUI-`SettingsView`.
- **`Tests/BarGlideTests/`** — Umfassende lokale Unit-Test-Suite für sämtliche Kernmodule.

---

## Lizenz & Urheberhinweis (Attribution)

**BarGlide** steht unter der **[Apache License, Version 2.0](LICENSE)** (inklusive **[NOTICE](NOTICE)**).

- **Du darfst** BarGlide frei nutzen, verändern, erweitern und weiterverbreiten (privat wie gewerblich).
- **Pflicht zur Namensnennung:** Bei jeder Weitergabe oder abgeleiteten Version — im Quellcode ebenso wie in kompilierten Apps oder Dokumentationen — **müssen die Lizenz ([LICENSE](LICENSE)) sowie der Urheberhinweis aus [NOTICE](NOTICE) erhalten bleiben** (*„BarGlide — Originally created and developed by Emir Muminović — https://github.com/Emcooo/BarGlide“*), und geänderte Dateien müssen entsprechend kenntlich gemacht werden.

---

<div align="center">
  <sub>Entwickelt von <strong>Emir Muminović</strong> · Lizenziert unter der <a href="LICENSE">Apache License 2.0</a></sub>
</div>
