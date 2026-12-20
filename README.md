# AutoCenter

A lightweight, native macOS menu bar utility that automatically centers every new window as soon as it opens—quietly, accurately, and without getting in your way.

## Features

- **Instant, event-driven centering**: Uses macOS `AXObserver` on a dedicated `.userInteractive` background `CFRunLoop` thread—zero polling loops and 0.0% idle CPU.
- **Brings new windows to the front**: Automatically raises newly opened windows (including maximized or already-centered documents opened from Finder) and activates their owning app so they don't stay buried behind the previous window.
- **Ultra-lightweight**: Pure Swift + AppKit, zero third-party dependencies, ~496 KB Release binary, `LSUIElement` menu bar agent (no Dock icon, no Cmd+Tab clutter).
- **Multi-monitor & Dock aware**: Converts AppKit screen coordinates to Quartz/AX top-left coordinates accurately across arbitrary monitor layouts (left/right/above/below primary, notches, left/right/bottom Docks) and clamps oversized windows so titlebars are never hidden behind the menu bar or Dock.
- **Handles real-world app quirks**:
  - Single-IPC batched attribute reads (`AXUIElementCopyMultipleAttributeValues`) with tight 250ms per-element timeouts so hung apps never stall AutoCenter.
  - Delayed-sizing readiness waits for Electron/Chromium/Java apps that spawn `0×0` placeholder windows before laying out.
  - Short bounded post-creation stabilization (~400ms) to catch apps that restore saved off-center bounds or resize right after launch—while aborting immediately if you grab the window.
  - Tab tear-off drag detection so dragging a browser tab into a new window is never hijacked.
  - Pre-existing windows across all Spaces are seeded from `CGWindowListCopyWindowInfo` at startup, so switching Spaces, un-minimizing, or un-hiding apps never moves existing windows.
  - Cross-monitor WindowServer clamp retry and safe `AXEnhancedUserInterface` workaround.
- **Never gets in the way**:
  - Automatically skips sheets, drawers, floating palettes, popovers, tooltips, fullscreen windows, minimized windows, non-normal window layers (PiP, Spotlight, HUDs), and system/launcher overlays.
  - One-click **Pause/Resume**, **Center Current Window**, **Target Display** selection, and **Exclude App** directly from the menu bar.
  - Lazy-loaded Settings window (General, Excluded Apps, Live Activity Log) and native Launch at Login (`SMAppService`).

## Quick Start

1. Build and install to `/Applications`:
   ```bash
   ./scripts/build_app.sh
   ./scripts/install.sh
   open /Applications/AutoCenter.app
   ```
2. On first launch, click **Open Accessibility Settings** and enable **AutoCenter** under **System Settings → Privacy & Security → Accessibility**.
3. AutoCenter activates automatically the moment permission is granted—no restart required.

## Building & Testing

```bash
# Run unit & scenario tests (Swift Testing)
swift test

# Build signed Release app bundle (dist/AutoCenter.app)
./scripts/build_app.sh

# Install to /Applications/AutoCenter.app
./scripts/install.sh
```

## Architecture

- [`Sources/AutoCenterCore/`](Sources/AutoCenterCore): Pure, deterministic Swift engine (`Geometry.swift`, `WindowTypes.swift`, `Preferences.swift`, `Providers.swift`, `WindowLifecycleEngine.swift`).
- [`Sources/AutoCenter/`](Sources/AutoCenter): macOS Accessibility/CoreGraphics/AppKit adapters (`AXWorkerThread.swift`, `AXWindowSystem.swift`, `MacSystemProviders.swift`) and menu bar UI (`StatusBarController.swift`, `SettingsWindowController.swift`, `OnboardingWindowController.swift`, `MenuBarIcon.swift`).
- [`Tests/AutoCenterCoreTests/`](Tests/AutoCenterCoreTests): 45 automated tests covering multi-monitor geometry, filtering, Electron/Chrome delayed sizing & fight-back restores, tab tear-off drags, Space switches, launch race conditions, cross-monitor clamping, permission revocation, and high-volume stress scenarios.
