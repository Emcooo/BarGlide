# BarGlide

**BarGlide** ist ein natives macOS-Werkzeug (ab macOS 27) für MacBooks mit Notch (und externe Bildschirme), das ausgeblendete Menüleisten-Icons in einer **flüssig horizontal scrollbaren Leiste** zugänglich macht.

> **Status:** Lokale macOS-27.3-Prüfung bestanden (siehe [Issue #1](https://github.com/Emcooo/BarGlide/issues/1) und [PR #2](https://github.com/Emcooo/BarGlide/pull/2)) — Build, Unit-Tests und Installation über `./Scripts/install-and-run.sh`.

## Ziel & Verhalten

Seit macOS 27 verwaltet `com.apple.MenuBarAgent` Status-Icons zentral und versteckt überlaufende Icons hinter Apples nativem Überlauf-Pfeil (`«`). Auf MacBooks mit Notch reicht der verfügbare Platz links von der Notch beim Aufklappen jedoch oft nicht für alle versteckten Icons.

**BarGlide** schließt genau diese Lücke — ohne zusätzliches Icon in der Menüleiste und ohne zweite schwebende Leiste darunter:
- **Rechts von der Notch** bleiben die wichtigsten Icons dauerhaft sichtbar.
- **Inline links neben der Notch** (`auxiliaryTopLeftArea`):
  - **Passiv im freien Platz:** Sobald rechts vom letzten Menüpunkt der aktiven App (`Ablage … Hilfe`) freier Platz vor der Notch ist, blendet BarGlide dort dauerhaft weitere ausgeblendete Icons nahtlos im originalen Apple-Menüleisten-Stil ein — ohne jemals App-Menüs zu verdecken.
  - **Aufgeklappt auf voller linker Breite:** Beim Drehen am Mausrad, Wischen auf dem Trackpad, Ziehen mit der Maus oder Klick auf Apples nativen Überlauf-Pfeil (`«` / `menu-bar-overflow-indicator-expanded`) klappt die Leiste nahtlos bis rechts neben ` App-Name` auf, sodass alle versteckten Icons flüssig horizontal gescrollt werden können (ohne Scrollbar, mit sanftem Rand-Fade über dem echten Wallpaper).
- **Mausrad (hoch/runter)** verschiebt die Icons flüssig **nach links und rechts** (120Hz-ProMotion-fähige `CADisplayLink`-Physik, 0 % Idle-Last im Ruhezustand).
- **Trackpad (links/rechts wischen)** und **Klicken & Ziehen mit der Maus** verschieben die Icons 1:1 samt sanfter Trägheit und Rand-Rückprall.
- **Kurzer Klick auf ein Icon** öffnet direkt das jeweilige App-Menü (`AXPress` / `AXShowMenu` über den Button- und Slot-Handle mit sicherem Fallback); **Rechtsklick** bietet Direktaktionen (Sekundärmenü, Anpinnen, App in den Vordergrund, Einstellungen).
- **Einstellungen jederzeit erreichbar:** Da BarGlide standardmäßig kein eigenes Menüleisten-Icon anlegt, öffnen ein erneuter Start von BarGlide (z. B. über Spotlight) oder ein Rechtsklick auf die Scroll-Leiste das Einstellungsfenster.

## Architektur

- **`BarGlideCore`** (`Sources/BarGlideCore/`): Testbare Kernlogik für Koordinatenkonvertierung (AppKit ↔ CoreGraphics über mehrere Displays), Notch-Geometrie (`auxiliaryTopLeftArea` / `auxiliaryTopRightArea`), Passiv- & Vollbreiten-Inline-Layout (`BarLayoutCalculator`), Retina-Crop-Rechtecke, `MenuBarItemClassifier` (inkl. Erkennung von macOS 27 `AssignCollapsedOverflowFramesPass`-Stapeln hinter `<` und `menu-bar-overflow-indicator-expanded`), `ScrollInputMapper`, `ScrollPhysicsEngine` (inkl. Drag-Trägheit), `TrailingItemPositionsParser` und System-Icon-Fallbacks.
- **`BarGlide`** (`Sources/BarGlide/`): Native `LSUIElement`-App für macOS 27 mit:
  - `MenuBarAXService`: Liest die direkten Slots aus `com.apple.MenuBarAgent` für das aktive Display (authoritative Quelle auf macOS 27, ohne in `AXApplication`-Unterbäume abzusteigen und ohne deaktivierte Apps aus `AXExtrasMenuBar` einzuschleusen), erkennt `menu-bar-overflow-indicator` sowie `menu-bar-overflow-indicator-expanded` und misst sowohl ` + App-Name` als auch die gesamte Menübreite der aktiven App.
  - `MenuBarCaptureService` & `MenuBarTemplateIconResolver`: Erfasst den exakten 1:1-Wallpaper-Hintergrund (`windowLayer < 0`) sowie native transparente Menüleisten-Glyphen direkt aus Window Servers `"Menubar"`-Ebene (`layer 24`) per `ScreenCaptureKit`; für noch eingeklappte Überlauf-Icons werden authentische einfarbige Menüleisten-Template-Glyphen (aus App-Bundle-Status-Assets, SF Symbols und kompakten Status-Anzeigen) gerendert statt bunter Dock-Icons.
  - `MenuBarScrollMonitor`: Schlanker `CGEventTap` für `.scrollWheel` und Pass-through-`.leftMouseUp` im Menüleisten-Bereich mit automatischer Wiederaktivierung nach Timeout.
  - `GlideBarPanelController` & `GlideBarStripView`: Randloses Inline-Panel bündig in der Menüleiste links neben der Notch (Passiv-Modus ohne Fokus-Verlust + Vollbreiten-Modus beim Scrollen/Ziehen/`<`-Klick, Hover-Tooltips, Tastaturnavigation `←`/`→`/`⏎`/`Esc`).
  - `SettingsView`: Einstellungen für freien Platz links der Notch, nativen Überlauf, Maus-Ziehen, Scroll-Verhalten, Icon-/Notch-Übersicht inkl. 1-Klick-Diagnose, Anmeldeobjekt (`SMAppService`) und Berechtigungs-Assistent.
- **`BarGlideTests`** (`Tests/BarGlideTests/`): Umfassende Unit-Tests für alle Kernmodule und macOS-27-Edge-Cases.

## Lokal bauen, testen & installieren (macOS 27.3)

Voraussetzungen: macOS 27+, Xcode 27+, `xcodegen`.

```bash
chmod +x Scripts/verify-local.sh Scripts/install-and-run.sh
./Scripts/verify-local.sh      # Projekt erzeugen, bauen & alle Unit-Tests ausführen
./Scripts/install-and-run.sh   # zusätzlich nach /Applications/BarGlide.app installieren, stabil signieren & starten
```

> **Hinweis zur Signatur & Berechtigungen (TCC):** `project.yml` nutzt für generische CLI-Builds Ad-hoc-Signierung (`CODE_SIGN_IDENTITY: "-"`). `Scripts/install-and-run.sh` signiert `/Applications/BarGlide.app` automatisch mit einer vorhandenen lokalen *Apple Development*-Identität aus dem Schlüsselbund, sodass die macOS-Freigaben (*Bedienungshilfen* und *Bildschirmaufnahme*) über spätere Updates hinweg stabil erhalten bleiben.

## Berechtigungen

- **Bedienungshilfen (`Accessibility`, erforderlich):** Liest Status-Items aus `MenuBarAgent` / `AXExtrasMenuBar`, erkennt Scroll-Gesten im Menüleisten-Bereich (`CGEventTap`) und öffnet angeklickte Menüs (`AXPress`).
- **Bildschirmaufnahme (`ScreenCaptureKit`, empfohlen):** Zeigt Live-Retina-Ausschnitte der Menüleisten-Icons an. Ohne diese Berechtigung arbeitet BarGlide direkt im Fallback-Modus mit App-Icons und SF Symbols.

## Regeln für dieses Repository

Siehe [CLAUDE.md](CLAUDE.md) (und [AGENTS.md](AGENTS.md)):
- Alle Builds und Tests lokal ausführen; keine GitHub-Actions-CI-Workflows anlegen.
- Privates Repository unter `Emcooo` — strikt getrennt von Arbeits- und Kundenprojekten.
