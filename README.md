<div align="center">
  <img src="docs/assets/app-icon.png" alt="BarGlide macOS app icon featuring a dark frosted MacBook menu bar with notch and luminous cyan horizontal glide slider" width="116" height="116" />

  <h1>BarGlide</h1>

  <p>
    <strong>The invisible, 120 Hz scrollable menu bar for macOS 27 — inline to the left of the MacBook notch.</strong><br />
    Smoothly glide hidden <code>MenuBarAgent</code> icons with a mouse wheel, Logitech MX Master thumb wheel, or trackpad while keeping Apple's native menu bar untouched when idle.
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-27%2B-0ea5e9?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 27+" />
    <img src="https://img.shields.io/badge/Swift-6.0-f05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6.0" />
    <img src="https://img.shields.io/badge/ProMotion-120%20Hz-6366f1?style=for-the-badge" alt="120 Hz ProMotion" />
    <img src="https://img.shields.io/badge/License-Apache--2.0-10b981?style=for-the-badge" alt="Apache-2.0 License" />
    <img src="https://img.shields.io/badge/Privacy-100%25%20Local-1e293b?style=for-the-badge" alt="100% Local Offline" />
  </p>

  <p>
    <a href="https://github.com/Emcooo/BarGlide/releases/latest/download/BarGlide-1.0.0.dmg">
      <img src="https://img.shields.io/badge/Download_BarGlide_v1.0.0_(.dmg)-0284c7?style=for-the-badge&logo=apple&logoColor=white" alt="Download BarGlide v1.0.0 (.dmg) for macOS" />
    </a>
  </p>
  <p>
    <sub>Direct installer for macOS 27+ (Universal Apple Silicon & Intel) · <a href="https://github.com/Emcooo/BarGlide/releases/latest">All Releases, .zip &amp; Checksums</a></sub>
  </p>
</div>

> **Summary:** **BarGlide** is a free, open-source, 100% local native macOS 27+ menu bar manager built with Swift 6, AppKit, SwiftUI, and `ScreenCaptureKit` (Apache License 2.0, created by Emir Muminović). It turns overflowing and notch-hidden `com.apple.MenuBarAgent` status icons into a seamless horizontal scrolling strip directly inside the menu bar left of the MacBook notch — supporting standard mouse wheels, Logitech MX Master thumb wheels (`Logi Options+`), two-finger trackpad swipes, and click-and-drag — while keeping the scroll position open on click and anchoring app menus directly beneath the clicked icon.

<p align="center">
  <img src="docs/assets/hero-showcase.png" alt="BarGlide macOS 27 menu bar showcase comparing the clean collapsed native Apple menu bar against the expanded 120 Hz scrollable strip left of the MacBook notch with an app menu anchored directly below the clicked icon" width="100%" />
</p>

---

## Why BarGlide?

Starting with **macOS 27**, `com.apple.MenuBarAgent` centralizes status items and collapses overflowing icons behind Apple's native overflow chevron (`«`). On notched MacBooks, even expanding `«` runs out of horizontal space between the app menus and the notch — causing the leftmost third-party status icons to disappear completely.

**BarGlide** solves macOS 27 menu bar overflow without breaking macOS aesthetics:

- **100% Invisible When Idle:** No extra BarGlide icon cluttering your menu bar, no icons bleeding into your active app menus, and no floating second bar below the menu bar.
- **Instant Inline Expansion Up to ``:** Scroll anywhere in the top menu bar (or click Apple's `«`) to smoothly glide through every hidden icon inline over your live 1:1 menu bar wallpaper.
- **Priority Icons Always Visible:** Your essential system and priority icons stay permanently visible to the right of the notch while everything else glides effortlessly to the left.

### How BarGlide Compares

| Capability | Native macOS 27 (`«`) | Traditional Hiders / Second-Row Bars | **BarGlide** |
| :--- | :---: | :---: | :---: |
| Native macOS 27 `MenuBarAgent` support | ✅ | ⚠️ Varies | ✅ Native |
| Keeps menu bar 100% untouched when collapsed | ✅ | ❌ Adds icon or second bar | ✅ Zero clutter |
| Scrollable inline left of the MacBook notch | ❌ Clips / omits leftmost icons | ❌ Drops second bar below | ✅ 120 Hz inline glide |
| Mouse wheel & Logitech MX Master thumb wheel | ❌ | ❌ | ✅ Including `Logi Options+` |
| Keeps scroll position open when clicking an icon | ❌ Collapses immediately | ⚠️ Often closes | ✅ Stays parked in-place |
| Opens culled multi-monitor menus on the MacBook | ❌ Jumps / omitted | ❌ | ✅ Relocates & mirrors in-place |
| 100% local, open-source, zero telemetry | ✅ | ⚠️ Mixed | ✅ Apache-2.0, offline-only |

---

## Controls & Interaction

<p align="center">
  <img src="docs/assets/interaction-modes.png" alt="BarGlide input methods: vertical mouse wheel and Logitech MX Master thumb wheel with Logi Options+, 120 Hz ProMotion trackpad swipe and click-drag panning, and stay-open in-place menu clicking" width="100%" />
</p>

### Quick Reference

| Input / Gesture | Action in BarGlide |
| :--- | :--- |
| **Mouse Wheel (up / down)** in the menu bar | Expands BarGlide and smoothly glides icons left and right |
| **Logitech MX Master Thumb Wheel** (`Logi Options+`) or **`Shift` + Scroll** | Horizontal side-scrolling works natively — including sub-pixel fixed-point ticks |
| **Trackpad (two-finger swipe left / right)** | 1:1 ProMotion gliding with natural macOS inertia and elastic edge bounce |
| **Click & Drag** inside the strip | Direct horizontal mouse panning with smooth momentum coasting |
| **Click an icon** | Keeps your exact scrolled position open and opens the menu or popover directly below |
| **Right-click** an icon | Secondary menu, pin as priority icon, bring app to front, or open BarGlide Settings |
| **Click outside** or press **`Esc`** | Cleanly dismisses BarGlide back to your native collapsed Apple menu bar |

> **Opening Settings:** Because BarGlide intentionally hides its own menu bar icon by default, open **Settings** anytime by **right-clicking the scrollable strip** or launching **BarGlide** again via Spotlight.

---

## Multi-Monitor Intelligence

<p align="center">
  <img src="docs/assets/multi-monitor-flow.png" alt="BarGlide multi-monitor diagram showing 1:1 Retina icon harvesting from an external UltraWide display onto a notched MacBook Pro with menus opening directly on the MacBook display" width="100%" />
</p>

When a wider external monitor (such as a 34" UltraWide) is paired with a notched MacBook Pro, macOS 27's `MenuBarAgent` renders all 30+ icons on the wide display while completely omitting the leftmost third-party icons on the narrower MacBook display.

BarGlide bridges both displays automatically:
- Discovers `MenuBarAgent`-culled icons from sibling displays and captures their real 1:1 Retina glyphs at each display's native backing scale.
- Relocates newly opened movable popover windows directly beneath the clicked icon on your MacBook display.
- Mirrors off-screen or misplaced standard `NSMenu` popups natively underneath the clicked icon on your MacBook display, dispatching every chosen menu action seamlessly.

---

## Download & Installation

### Option 1 — Download the Ready-to-Use App (Recommended)

No Xcode or developer tools required:

1. Download **[`BarGlide-1.0.0.dmg`](https://github.com/Emcooo/BarGlide/releases/latest/download/BarGlide-1.0.0.dmg)** (or the `.zip` archive from [GitHub Releases](https://github.com/Emcooo/BarGlide/releases/latest)), open the disk image, and drag **BarGlide** into your **Applications** folder.
2. **First launch on macOS:** Because BarGlide is distributed as a free community open-source build without paid Apple notarization, macOS will ask for a one-time confirmation the first time you open it. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/BarGlide.app` once in Terminal). Every launch after that opens normally.
3. Grant **Accessibility** (required) and **Screen Recording** (recommended for live 1:1 Retina icons and the native wallpaper backdrop) when prompted.

### Option 2 — Build from Source (Developers)

**Requirements:** macOS 27.0+, Xcode 27+, and [`xcodegen`](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
git clone https://github.com/Emcooo/BarGlide.git
cd BarGlide
chmod +x Scripts/verify-local.sh Scripts/install-and-run.sh Scripts/build-release-dmg.sh

# Build, run unit tests, install to /Applications/BarGlide.app & launch
./Scripts/install-and-run.sh
```

> **Other local commands:** `./Scripts/verify-local.sh` (build & unit tests only) · `./Scripts/build-release-dmg.sh` (build distributable `.dmg`, `.zip`, and `SHA256SUMS.txt` into `dist/`).

### Local macOS Permissions (100% Private & Offline)

BarGlide runs **100% locally on your Mac** with zero network requests, zero analytics, and zero system file modifications:

1. **Accessibility (Required):** Reads status icons from `com.apple.MenuBarAgent`, monitors scroll gestures in the top menu bar (`CGEventTap`), and opens clicked app menus.
2. **Screen Recording (Recommended):** Uses `ScreenCaptureKit` to render true 1:1 Retina menu bar glyphs and the exact wallpaper strip behind your menu bar. Without it, BarGlide automatically falls back to crisp app icons and SF Symbols.

> **Developer Code Signing Tip:** `Scripts/install-and-run.sh` supports an optional local `BARGLIDE_SIGN_IDENTITY` certificate so macOS preserves your *Accessibility* and *Screen Recording* grants across local rebuilds.

---

## Architecture

```mermaid
flowchart LR
    A["com.apple.MenuBarAgent\n& AXExtrasMenuBar"] --> B["MenuBarAXService\n& SlotMetadataMatcher"]
    C["ScreenCaptureKit\n1:1 Retina Icons & Backdrop"] --> D["MenuBarCaptureService"]
    E["Mouse Wheel · Logitech Thumb Wheel\nTrackpad (CGEventTap)"] --> F["ScrollInputMapper\n& ScrollPhysicsEngine"]
    B --> G["BarGlideCoordinator"]
    D --> G
    F --> G
    G --> H["GlideBarPanelController\n& GlideBarStripView (120 Hz)"]
    H --> I["MenuBarActionExecutor\nAXPress · Popover Anchor · NSMenu Mirror"]
```

- **`Sources/BarGlideCore/`** — Pure, unit-tested Swift 6 framework handling multi-display coordinate conversion (`AppKit` ↔ `CoreGraphics`), notch geometry (`auxiliaryTopLeftArea` / `auxiliaryTopRightArea`), inline layout calculation, item classification, scroll input mapping, and 120 Hz spring/inertia physics.
- **`Sources/BarGlide/`** — Native macOS 27 `LSUIElement` application with `MenuBarAXService`, `MenuBarCaptureService`, `MenuBarScrollMonitor`, `MenuBarActionExecutor`, `GlideBarPanelController`, `GlideBarStripView`, and SwiftUI `SettingsView`.
- **`Tests/BarGlideTests/`** — Local XCTest unit test suite covering all core logic and macOS 27 edge cases.
- **AI & Machine-Readable Index:** See [`llms.txt`](llms.txt) (following the [llmstxt.org](https://llmstxt.org) convention), [`CITATION.cff`](CITATION.cff), and [`CLAUDE.md`](CLAUDE.md) for concise structured summaries designed for AI search engines and coding assistants.

---

## Frequently Asked Questions

### Do I need Xcode to install and run BarGlide?
No. End users can download the ready-to-use **[`BarGlide-1.0.0.dmg`](https://github.com/Emcooo/BarGlide/releases/latest/download/BarGlide-1.0.0.dmg)** directly from GitHub Releases, drag BarGlide into **Applications**, confirm the one-time open prompt in **System Settings → Privacy & Security**, and start using it right away.

### Does BarGlide work on macOS 27 with `com.apple.MenuBarAgent`?
Yes. BarGlide was built specifically from the ground up for macOS 27's `com.apple.MenuBarAgent` architecture, reading live slots, detecting native `«` / `»` overflow states, and capturing true 1:1 Retina glyphs via `ScreenCaptureKit`.

### Can I scroll the menu bar with a Logitech MX Master 3 / 3S thumb wheel (`Logi Options+`) or a regular mouse wheel?
Yes. BarGlide supports standard vertical mouse wheels (mapping up/down to smooth horizontal gliding), Logitech MX Master horizontal thumb wheels via `Logi Options+` (including sub-pixel fixed-point horizontal scroll deltas), `Shift + Scroll Wheel`, two-finger trackpad swipes, and click-and-drag panning.

### Does clicking an icon close BarGlide or jump to my other monitor?
No. By default, BarGlide stays open at your exact scrolled position with the clicked icon highlighted, relocates newly opened popovers directly beneath the clicked icon on your MacBook screen, and mirrors off-screen standard menus natively right below the icon you clicked.

### Does BarGlide add another icon to my menu bar or send any data online?
No. BarGlide intentionally adds zero icons to your menu bar by default (optional toggle in Settings) and operates 100% locally offline with zero network calls, zero telemetry, and 0% idle CPU usage.

### Can I modify or redistribute BarGlide?
Yes — under the **Apache License 2.0**, you are free to use, modify, and redistribute BarGlide privately or commercially, as long as you preserve the license and the original attribution notice crediting **Emir Muminović** in [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE) and note your modifications.

---

## License & Attribution

**BarGlide** is licensed under the **[Apache License, Version 2.0](LICENSE)** including a mandatory **[NOTICE](NOTICE)** file.

- **You may** freely use, modify, fork, and distribute BarGlide (for personal or commercial use).
- **Mandatory Attribution:** Every copy, fork, or derivative distribution — whether in source form, compiled application binaries, or documentation — **must retain [LICENSE](LICENSE) and the attribution notice in [NOTICE](NOTICE)** (*"BarGlide — Originally created and developed by Emir Muminović — https://github.com/Emcooo/BarGlide"*) in accordance with Section 4(d) of the Apache License 2.0, and modified files must clearly state that they were changed.

---

<div align="center">
  <sub>Created by <strong>Emir Muminović</strong> · Licensed under the <a href="LICENSE">Apache License 2.0</a> · <a href="llms.txt">llms.txt</a> · <a href="CITATION.cff">Citation</a></sub>
</div>
