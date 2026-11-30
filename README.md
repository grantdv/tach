# Tach

A native macOS menu bar system monitor for Apple Silicon. Replaces iStat Menus
with a single-process, no-helper, reliability-first design.

## Status

| Milestone | State |
|---|---|
| M1 skeleton + CPU/RAM + combined menu bar + ring buffer + watchdog | done |
| M2 dropdown: stats grid + live 60 s graphs (CPU, RAM, Net, Disk) | done |
| M3 Net/Disk samplers + per-interface / per-external-disk rows | done |
| M4 login item (SMAppService) + polish + 48 h soak | done — soak passed |
| v1.1 per-metric menu bar customization (show/hide + color) | done |

Reliability bar: 48 h run < 1 % CPU, no stale state after display/sleep
changes, self-recovery via watchdog. Verified so far:
- RAM matches Activity Monitor's "Memory Used".
- GPU live (IOAccelerator `PerformanceStatistics`).
- Network aggregates all `en*` interfaces; per-interface rows, names included.
- Disk aggregates all disks; rows show external (USB/Thunderbolt) drives only.
- Sleep/wake: process survives lid close; values resume live (verified).
- Login item registers and reports `.enabled` (verified with checkmark).
- 48 h soak: 0 crashes, 0 watchdog restarts, ~0.9 % of one core average,
  RSS flat (~153 MB). Survived sleep cycles and hub unplug/replug.

## What it shows

Menu bar: `CPU  xx  RAM  xx` (combined, fixed-width monospace).

Menu bar customization: the **Menu Bar** submenu toggles which of CPU/GPU/RAM
show and picks a color per metric (Default, Red, Orange, Green, Blue, Purple
— fixed palette, chosen to read on light and dark bars). All-Default keeps
the v1.0 system-tinted look. Settings persist across launches; the last
visible metric can't be hidden.

Dropdown:
- Two-column grid: CPU, GPU, Net, Disk (left); RAM, Swap (right).
- Four 60 s graphs: CPU/RAM on a fixed 0–100 % scale; Net/Disk autoscaled
  to the 60 s window max (floored at 1 MB/s).
- Per-interface network rows (all `en*`), then per-disk rows — every
  physical disk, internal and external, idle or busy — identified by
  name+serial+port, re-ranked every 5 s, no row cap.
- "Menu Bar" customization submenu, About, "Launch at Login" toggle, Quit.

## Documentation

- [docs/DESIGN.md](docs/DESIGN.md) — full design rationale, per-metric API
  choices, Apple Silicon IOKit details, SDK gotchas log, and verification log.

## Architecture (why it's reliable)

- **Single process, no helper** — no IPC seam to wedge.
- **AppKit, not SwiftUI, in the status item** — no view diffing in the tray.
- **One 1 Hz sampler queue** owns all state, including the 60-sample ring
  buffer; the main thread only assigns a pre-rendered `NSImage` and menu
  titles. Never blocks.
- **NSMenu item views are pure fixed-frame** — no Auto Layout (menu item
  views size from their frame, not constraints).
- **No menu restructuring while the menu is open** — in-place text updates
  only; a mid-gesture reflow once moved rows out from under the cursor.
- **Stale-sample guard** — menu bar shows `—` if a sample is older than 3 s,
  rather than a misleading number.
- **Watchdog** — main-queue heartbeat at 10 Hz; restarts the app if the main
  thread is silent for > 5 s.
- **Build hard-fails** — `scripts/make_app.sh` exits 1 on any compile error;
  a stale binary is worse than no binary.

## Build & run

```sh
./scripts/make_app.sh        # builds .build/release/tach → dist/Tach.app
open dist/Tach.app
```

Requires ad-hoc code signing (done by the script) for the SMAppService
login item to work.

## Soak test protocol (started at first run of the M4 build)

Baseline: commit of the running `dist/Tach.app`, PID, and start time.
During the 48 h window, verify on contact:
- `ps -axo pid,etime,pcpu,comm | grep [t]ach` — same PID (no crashes),
  < 1 % CPU, RSS stable (~50–80 MB).
- Menu bar never frozen/stale after sleep, display change, or reboot.
- Login item survives a reboot (app returns at login without action).
