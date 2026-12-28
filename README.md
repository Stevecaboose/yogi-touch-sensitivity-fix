# Pixel 11 Pro Fold (`yogi`) Touch Sensitivity Fix — BakaSU Module

**Author:** Stevecaboose

Fixes the upstream Pixel 11 Pro Fold (`yogi`) cover-display touch sensitivity regression ([Google Issue Tracker #553380906](https://issuetracker.google.com/issues/553380906)) where enabling **Settings -> Display -> Touch sensitivity -> Screen protector mode** silently resets in the `gti.1` touch driver after cover-display sleep/wake, fold transitions, or reboot.

## How It Works

- Runs a lightweight, **event-driven** background daemon (no polling loops, no wakelocks, zero `/system` overlay required — works with or without a metamodule).
- Watches two blocking event sources simultaneously:
  1. **Android `logcat` (`system` + `events` buffers):** detects `DisplayManagerService` display power `ON` transitions, `screen_toggled`, `power_screen_state`, `PowerManagerService` wake events, and `DeviceStateManagerService` fold transitions (including folding back to the cover display while the screen remains on).
  2. **Kernel `/dev/kmsg`:** detects `gti.1` resume events directly from `goog_touch_interface`.
- Whenever Screen protector mode is enabled (`persist.vendor.touch_sensitivity_mode=1`, fallback to `settings get secure touch_sensitivity_enabled`, or **Always Force ON** is enabled in the WebUI), the daemon runs a coalesced multi-stage apply (`+0.20s`, `+0.75s`, and `+2.00s` verify) writing `1` to:
  ```text
  /sys/devices/virtual/goog_touch_interface/gti.1/screen_protector_mode_enabled
  ```
- Properly parses Google Touch Interface (GTI) sysfs responses (`result: 1` / `result: 0` as well as bare `1` / `0`), verifies writes succeeded, and runs a lightweight zero-wakelock **Drift Guard** (pauses during deep sleep) to catch any unlogged firmware resets.
- **Always Force ON** mode (enabled via the WebUI toggle or tapping **Write 1 (Force ON)**) persists across reboots and upgrades (`config/force_on`), keeping `gti.1` forced to `1` even if Android Settings or the vendor prop is unset or off. Turn the toggle off to follow Android Settings instead.
- Supports BakaSU / KernelSU **hot install** (activates immediately without a reboot), **soft reboot** cleanup (`emulated-soft-reboot.sh`), **dynamic status description** via `ksud module config`, an **Action** button for quick CLI diagnostics, and a built-in **Module WebUI** (`webroot/index.html`).

## Module WebUI

Tap **Open** (WebUI) on the module card in BakaSU Manager to inspect live root-filesystem values and telemetry:
- **Cover Display Sync Status & Always Force ON:** compares `gti.1/screen_protector_mode_enabled` (handling `result: 1` / `result: 0` cleanly), `persist.vendor.touch_sensitivity_mode`, and `secure/touch_sensitivity_enabled` side-by-side, with an **Always Force ON** switch to lock `gti.1` to `1` permanently.
- **Fix Statistics & Telemetry (`This Boot` / `Lifetime`):**
  - **Resets Caught (`0 -> 1`)** & recovery rate vs. already-active verifications
  - **Total Re-Applies** & hourly rate / lifetime starts (preserved across module upgrades)
  - **Bursts Coalesced** (duplicate wake/fold/kmsg triggers absorbed) and **Late Settle Saves** (Pass-2/3 catches)
  - **Trigger Source Breakdown** bar chart (Screen Wake, Kernel `gti.1` Resume, Fold Transitions, Drift Guard Recovery, Boot/Startup, Manual/WebUI)
  - **Daemon Uptime**, time since last fix, live **RAM (RSS) / CPU time** footprint, `logcat`/`kmsg`/Drift Guard health, write failures, and skipped-off count
  - **Recent Recovery Events** timeline showing timestamp, trigger, `before -> after`, and outcome badge
- **Root Filesystem Sysfs Nodes:** displays every safe, readable touch-sensitivity / mode sysfs node under `/sys/devices/virtual/goog_touch_interface/gti.1/` (cover display) and `gti.0/` (inner display) with full paths and live values.
- **Android Properties & Settings:** shows touch sensitivity system properties (`getprop`) and secure settings (`settings get`).
- **Live Controls & Logs:** manual **Refresh**, **Auto (2s)** live polling toggle, **Always Force ON** switch, **Write 1 (Force ON)**, **Write 0 (Test Reset)**, **Restart Daemon**, **Reset Boot / Lifetime Stats**, and the live daemon log.

## Installation & In-App Updates

1. Download `yogi_touch_sensitivity_fix-v1.3.4.zip` from [GitHub Releases](https://github.com/Stevecaboose/yogi-touch-sensitivity-fix/releases/latest) to your Pixel 11 Pro Fold.
2. Open **BakaSU Manager** (or **KernelSU Manager**) -> **Modules** -> **Install from storage** -> select the ZIP.
3. If your manager supports hot install, the daemon and WebUI activate immediately (otherwise reboot once). Existing lifetime statistics and configuration are preserved across upgrades.
4. Ensure **Settings -> Display -> Touch sensitivity -> Screen protector mode** is turned **On**, or enable **Always Force ON** in the module WebUI.
5. **Future updates:** Starting with `v1.3.4`, `module.prop` includes `updateJson`, so BakaSU / KernelSU Manager automatically detects new GitHub releases and displays the changelog and **Update** button directly on the module card.

## Verification

- Tap **Open** on the module card in BakaSU Manager to view the live root-filesystem WebUI, or tap **Action** for quick terminal diagnostics.
- Or via ADB root shell:
  ```sh
  adb shell su -c "/data/adb/modules/yogi_touch_sensitivity_fix/bin/touch_fix_daemon.sh status"
  ```
- Lock & wake the cover screen, or unfold & fold back to the outer display, then confirm `Applied count` increments and `/sys/devices/virtual/goog_touch_interface/gti.1/screen_protector_mode_enabled` stays `1` (`result: 1`).
