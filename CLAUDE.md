# Hinweise für KI-Werkzeuge — BarGlide

`AGENTS.md` verweist auf diese Datei.

## Kontext & Ziel
- macOS-Werkzeug im Konto `Emcooo` (`Emcooo/BarGlide`, Apache License 2.0 mit `NOTICE`-Urheberhinweis für Emir Muminović).
- Ziel: Versteckte Menüleisten-Icons unter macOS 27 (`MenuBarAgent`) in einer flüssig horizontal scrollbaren Leiste per Mausrad (hoch/runter → links/rechts) und Trackpad (links/rechts) zugänglich machen, während die wichtigsten Icons rechts von der Notch sichtbar bleiben.

## Regeln
- Alle Qualitätsprüfungen (`xcodegen generate`, `xcodebuild build`, `xcodebuild test`) lokal ausführen; keine GitHub-Actions-CI-Workflows anlegen.
- Keine Secrets oder fremde Projektbezüge aus anderen Organisationen, Arbeits- oder Kundenprojekten in dieses Repository übernehmen.
- Bei Änderungen an Berechtigungen (`Accessibility`, `ScreenCaptureKit`), `CGEventTap` oder `MenuBarAgent`-Interaktion immer gegen reale macOS-27-APIs prüfen und Edge Cases (leere/verdeckte Leisten, externe Bildschirme, fehlende Rechte) sauber abfangen.
