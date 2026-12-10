# AI Assistant & Contributor Guide — BarGlide

`AGENTS.md` symlinks to this file.

> **BarGlide** is an open-source, 100% local native macOS 27+ menu bar utility written in Swift 6 (Apache License 2.0, created by Emir Muminović, `https://github.com/Emcooo/BarGlide`). It turns hidden and overflowed `com.apple.MenuBarAgent` icons into a 120 Hz smoothly scrollable inline strip to the left of the MacBook notch — controllable via vertical mouse wheel, Logitech MX Master horizontal thumb wheel (`Logi Options+`), two-finger trackpad swipe, or click-and-drag — while keeping the native Apple menu bar untouched when idle and anchoring clicked menus directly beneath the clicked icon.

## Repository Structure & Key Commands
- `Sources/BarGlideCore/` — Pure, unit-tested framework for display coordinate conversion, notch geometry, inline layout, item classification, scroll input mapping, 120 Hz physics, and metadata matching.
- `Sources/BarGlide/` — Native macOS 27 `LSUIElement` app (`MenuBarAXService`, `MenuBarCaptureService`, `MenuBarScrollMonitor`, `MenuBarActionExecutor`, `GlideBarPanelController`, `GlideBarStripView`, SwiftUI `SettingsView`).
- `Tests/BarGlideTests/` — Local XCTest unit test suite covering all core logic and macOS 27 edge cases.
- `llms.txt` & `CITATION.cff` — Machine-readable overview and citation metadata for AI agents and search indexers.
- Build & test locally: `./Scripts/verify-local.sh` (`xcodegen generate`, `xcodebuild build`, `xcodebuild test`).
- Build, test, sign, install to `/Applications/BarGlide.app`, and launch: `./Scripts/install-and-run.sh`.

## Engineering Rules
- Run all quality checks (`xcodegen generate`, `xcodebuild build`, `xcodebuild test`) locally; do not add GitHub Actions CI workflows.
- Never commit secrets, personal desktop screenshots, or references to unrelated external organizations, work projects, or private accounts.
- Preserve Apache License 2.0 (`LICENSE`) and mandatory `NOTICE` attribution for **Emir Muminović** (`ć` preserved).
- Always validate changes touching `Accessibility`, `ScreenCaptureKit`, `CGEventTap`, or `com.apple.MenuBarAgent` against real macOS 27 APIs and cleanly handle edge cases (empty/occluded menu bars, external monitors, missing TCC permissions, locked sessions, and multilingual macOS AX descriptions).
