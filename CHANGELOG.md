# Changelog

## v1.3.4
- Added `updateJson` support in `module.prop` plus `update.json` and `CHANGELOG.md` so BakaSU / KernelSU Manager automatically detects new updates and supports one-tap in-app upgrading.
- Updated GitHub Actions release pipeline to automatically keep `update.json` synced on every new `v*` tag release.
- WebUI footer now reads the installed module version dynamically from `module.prop`.

## v1.3.3
- Credited **Stevecaboose** across `module.prop`, WebUI, installer banner, and README.

## v1.3.2
- Eliminated multi-second UI freezes on WebUI button taps by replacing forked shell sanitizers with zero-fork POSIX shell helpers, caching static device/settings queries, running `ksud` description updates asynchronously, and combining button actions with fast inspect into a single roundtrip.

## v1.3.1
- Fixed Auto-refresh button visual delay by scheduling `ksu.exec` calls after browser paint (`requestAnimationFrame` + `setTimeout`) and switching to a non-overlapping auto-refresh timer.

## v1.3.0
- Fixed false "Out of Sync" status caused by Google Touch Interface (`gti.1`) outputting `result: 1` / `result: 0`.
- Added persistent **Always Force ON** mode (`Write 1 (Force ON)` / toggle switch) and a lightweight zero-wakelock **Drift Guard**.
- Fixed RAM (RSS) / CPU footprint reporting on Android `mksh`/Toybox and added native `grep --line-buffered` pre-filtering for `/dev/kmsg`.

## v1.2.1
- Fixed blank WebUI screen on BakaSU by removing render-blocking `/internal/*.css` stylesheet links and hardening `ksu.exec` bridge handling.

## v1.2.0
- Added WebUI statistics & telemetry dashboard (boot/lifetime counters, trigger source breakdown, watcher health, footprint, and event timeline).

## v1.1.0
- Added BakaSU / KernelSU Module WebUI (`webroot/index.html`) showing live root-filesystem GTI sysfs nodes, system properties, and Android secure settings.

## v1.0.0
- Initial event-driven daemon fixing Pixel 11 Pro Fold (`yogi`) cover-display Screen protector mode reset (Google Issue #553380906).
