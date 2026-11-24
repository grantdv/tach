# Tach

A light, reliable system monitor for the macOS menu bar. Apple Silicon only.

Why this exists: iStat Menus — the incumbent — has menu bar displays that go
stale or garbled and occasionally wedge until force-quit. Tach is designed so
that class of failure is structurally impossible, not just patched.

## Reliability rules (the whole point)

1. **One process. No helper daemon.** No IPC seam that can wedge.
2. **Menu bar renders pre-rendered bitmaps.** Each tick is one pure function
   `(Sample) -> NSImage`. No layout engine, no diffing — nothing to "garble".
3. **Fixed-width monospaced text.** Never reflows, so menu bar relayout
   (display plug/unplug, sleep/wake, Mission Control) can't perturb it.
4. **Main thread does one thing per tick:** assign the finished image.
   Everything else (sampling, bitmap rendering) is off-main.
5. **Stale guard:** if a sampler produces nothing, we keep the last known
   sample — we never show partial or fabricated numbers.
6. **Self-watchdog:** 10 Hz main-runloop heartbeat; silent >5 s → re-exec
   ourselves. Worst case is a ~2 s blank, never a user force-quit.

## Architecture

```
sampler queue (1 thread, 1 Hz tick)
  ├─ CPUSampler     host_processor_info / host_statistics64
  ├─ MemorySampler  host_statistics64 (HOST_VM_INFO64) + swap
  ├─ (M3) NetworkSampler  getifaddrs/if_data per-interface
  └─ (M3) DiskSampler     IOKit IOMedia per-volume
        ↓
  RingBuffer (60 s @ 1 Hz)  +  latest Sample
        ↓
  MenuBarRenderer  (Sample) -> NSImage   [off-main, thread-safe bitmap rep]
        ↓
  main thread: statusItem.button.image = img  (µs)
        ↓
  Watchdog: 10 Hz heartbeat, 5 s deadline → re-exec
```

## Build & run

```sh
./scripts/make_app.sh          # → dist/Tach.app (signed ad-hoc)
open dist/Tach.app             # appears in menu bar: CPU xxx  RAM xxx
```

Quit from the menu bar item. Login item lands in M4.

## Scope (v1)

In: CPU, GPU, RAM, network per-interface (Wi-Fi / Ethernet, most-recently-
active focused in dropdown), disk I/O per-volume (most-recently-active
focused), 60 s live graphs in the dropdown, combined compact menu bar display.

Out (deliberately): fans, temps/sensors, S.M.A.R.T., weather, time/calendar,
Bluetooth, per-app bandwidth, long-term history, notifications, Intel.

## Milestones

- [x] **M1** skeleton + CPU/RAM samplers + combined menu bar display,
      ring buffer, off-main render, watchdog
- [ ] **M2** dropdown window + live 60 s graphs (CPU w/ E-P split, RAM+swap)
- [ ] **M3** network (per-interface) + disk (per-volume) samplers with
      most-recently-active focus
- [ ] **M4** GPU sampler, login item, polish

## Acceptance bar

48 h soak: <1 % CPU cost, no stale/garbled display across external-monitor
plug/unplug, sleep/wake, and Dark Mode flips, and any wedge self-recovers
without user action.
