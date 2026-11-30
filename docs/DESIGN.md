# Tach — Design & Implementation Notes

This document records the decisions that make Tach reliable, the APIs behind
each metric, and the macOS SDK gotchas we hit. It exists so the project can be
rebuilt or extended without re-discovering any of this.

## Why this design (the iStat post-mortem)

iStat Menus' recurring failure modes and the countermeasure in Tach:

| iStat failure mode | Root cause | Tach countermeasure |
|---|---|---|
| Stale/garbled menu bar values | SwiftUI view diffing inside `NSStatusItem` | Pre-rendered fixed-width `NSImage` bitmaps; no view diffing in the tray |
| Total UI blackout after a while | Helper process + IPC; a wedged pipe blackholes all data | Single process, no helper, no IPC seam |
| Menu bar items jump/duplicate after display changes | Multiple draggable status items + relayout | One combined status item, frame-based rendering |
| Requires force-quit | Run loop wedge with no recovery | Stale-sample guard ("—") + self-watchdog restart |

Consequences that follow from that table:

- **AppKit, not SwiftUI**, anywhere the user touches.
- **One 1 Hz sampler queue** owns all state and the 60-sample ring buffer.
  The main thread only (a) assigns the finished `NSImage`, (b) updates menu
  titles, (c) beats the watchdog. Nothing on main can block.
- **NSMenu item views are pure fixed-frame.** No Auto Layout: menu item
  views size from their frame, and constraints resolve to zero inside menus.
- **No menu restructuring while the menu is open.** While tracking, breakdown
  rows get in-place text updates only; inserts/removals wait for
  `menuDidClose`. A mid-gesture reflow once moved rows out from under the
  cursor and turned a click on "Launch at Login" into Quit.
- **Builds hard-fail.** A stale binary is worse than no binary.

## Threading model

```
sampler queue (utility QoS, 1 Hz)          main queue
─────────────────────────────────          ─────────────────────────────
run all samplers sequentially              receive finished image + values
own the RingBuffer (no shared state)       assign statusItem.button.image
build 60-point graph arrays from ring      update grid/row titles (in place
                                           while menu open)
```

Only value-type snapshots cross queues. The ring buffer is never touched off
the sampler queue. GCD main-queue blocks run even during menu event
tracking, so graphs animate live while the dropdown is open.

## APIs per metric

| Metric | API | Notes |
|---|---|---|
| CPU % | `host_statistics64(HOST_CPU_LOAD_INFO)` + `host_processor_info` | `cpu_ticks` order is user(0), system(1), idle(2), nice(3) |
| GPU % | IOKit `IOAccelerator` → `PerformanceStatistics["Device Utilization %"]` | Public IOKit only; no IOReport (absent on 26.x), no subscriptions. One registry dict read per tick. Verified on AGXAcceleratorG15X (M-series). |
| RAM "used" | `host_statistics64(HOST_VM_INFO64)` | Must match Activity Monitor: `internal_page_count + wire_count + compressor_page_count` × page size. NOT `total − free`. |
| Swap | raw sysctl `CTL_VM/5` → `xsw_usage` | Fields are `xsu_*`, in bytes. `sysctlvm()` is gone from the SDK. |
| Network | `getifaddrs` / `if_data` + `SCNetworkInterfaceCopyAll()` for names | Aggregate = sum of physical `en*` interfaces only (utun/bridge excluded). |
| Disk | IOKit `IOBlockStorageDriver` → `Statistics` dict | Provider = driver's service-plane parent (`IOBlockStorageDevice`); its `Device Characteristics["Product Name"]` is the label. Registry entry ID is the dedup key. |
| Login item | `SMAppService.mainApp` | Requires a signed bundle (ad-hoc is fine). Status read back after register; only `.enabled` earns the checkmark. |

### Disk identification details

- Walk `IOBlockStorageDriver` nodes; each driver's **service-plane parent**
  is the physical disk (`IOBlockStorageDevice`).
- **Disk identity** = (name, short serial, port). Display label is
  `name (serial)`. NVMe name/serial come from the provider's "Device
  Characteristics"; USB disks report the generic SCSI name
  "MassStorageClass" — the real name and serial are `USB Product Name` /
  `USB Serial Number` on the `IOUSBHostDevice` in the chain. The port is
  the `IOUSBHostDevice` locationID (USB) or the first comma-bearing
  `IOPCIDevice` bus name (TB, e.g. "pci1987,5012"). Serials are shortened
  (leading zeros trimmed, last 8 kept). Two identical enclosures get
  distinct labels because their drives' serials differ.
- Multiple drivers can hang off one USB disk — collapse by full identity
  (same name + serial + port = same physical disk; sum the counters, then
  delta) or rows duplicate. If two rows would still collide (cloned drives
  sharing a serial), the port token is appended.
- **External detection** (reference — rows now show *all* disks, but this
  is how you tell internal from external if it's ever needed): walk the
  IOKit *class chain* of the provider looking for `IOUSBHostDevice` /
  `IOUSBHostInterface` (USB), any class containing `Thunderbolt`, or
  `ApplePCIECHostBridge` (Thunderbolt NVMe, see below). Internal NVMe hangs
  off `AppleANS3CGv2Controller`; the SD slot off `IOPCIDevice`/
  `ApplePCIEHostBridge` (note: `ApplePCIEHostBridge` is the *internal* PCIe
  host bridge — the TB one has an extra `C`: `ApplePCIECHostBridge`) —
  neither matches.
- **Gotcha (Apple Silicon M4):** `IOUSBHostController` does NOT appear in the
  IOKit class chain. XHCI ports are `AppleUSB30XHCIARMPort`. Key on
  `IOUSBHostDevice`/`IOUSBHostInterface` instead.
- **Identity is cached per provider ID** (perf): the chain walk + property
  dumps are only run when a provider ID appears for the first time; steady
  state is iterator + `Statistics` read per driver. A 5 s `sample` profile
  showed the per-tick walk was ~64% of tick CPU (21 of 33 tick samples in
  `IORegistryEntryCreateCFProperties`); after the cache, disk is 4 of ~16.
  Cache is pruned against the IDs seen each tick. Provider IDs are
  stable for a device's attached lifetime, so a re-plug re-walks.
- **Gotcha (Thunderbolt NVMe):** a TB3 NVMe enclosure presents as a plain
  PCIe device — `IONVMeBlockStorageDevice → IONVMeController → IOPCIDevice →
  IOPCI2PCIBridge → … → ApplePCIECHostBridge → AppleT8122PCIeC`. No
  `Thunderbolt` class appears anywhere in the service-plane chain, so the
  first gotcha's markers miss it entirely. `ApplePCIECHostBridge` is the
  reliable TB marker: built-in disks never sit under it. Caught live: a new
  TB NVMe drive (registry Product Name "PCIe SSD") was classified internal
  and showed only in the aggregate; adding the marker fixed it.
- `IODiskName` does not exist on this OS.
- A row list with only the internal disk is a **normal state** (nothing
  external plugged in). Only a genuine IOKit failure returns nil.

## Menu layout (fixed-frame, no Auto Layout)

```
[grid:  CPU xx | RAM xx]        CPU, GPU, Net, Disk (left col)
           GPU xx | Swap xx     RAM, Swap (right col)
[graphs: CPU / RAM / Net / Disk]  4 × 28 pt, 60 s window
[net rows]  per en* interface
[disk rows] per disk (internal + external)
[—]
Launch at Login
Quit Tach
```

- Graphs: CPU/RAM fixed 0–100 %; Net/Disk autoscale to the 60 s max,
  floored at 1 MB/s so quiet traffic doesn't amplify noise.
- Detail rows: monospaced 11 pt, `isEnabled = false`, right-aligned padded
  titles so widths are constant. Every disk gets a row — internal and
  external, idle or busy — so the menu shows where all the IO is going.
  Re-ranked every 5 s so rows don't dance
  at 1 Hz. No row cap.
- Menu bar: `CPU  xx  RAM  xx`, zero-padded monospace; "—" if the sample is
  > 3 s stale.

### Menu bar customization (v0.2.0, issue #1)

- `BarConfig` (Codable, UserDefaults key `barConfig`): per-metric visibility
  (CPU on, GPU off, RAM on by default) and a color per metric from a fixed
  palette. Mutated on main (menu actions), read on the sampler queue (tick)
  — `NSLock`-guarded.
- Template vs. non-template: while every color is "default" the image stays a
  template (the system tints it — byte-identical v1.0 behavior). The first
  custom color flips `isTemplate` off and bakes the palette hues into the
  bitmap; those hues are picked to stay legible on both light and dark bars
  since we own both modes ourselves from that point.
- The **Menu Bar** submenu is static structure built once at launch. Only
  checkmark states ever change, which is safe while the menu is open (the
  no-restructure-while-open rule constrains inserts/removes, not state).
- The last visible metric cannot be hidden — an empty status item is a worse
  failure mode than a stubborn checkbox.
- The unchanged-render skip (`lastShownStrings`) now also compares
  `lastShownConfig`, so a visibility/color change re-renders even when every
  displayed string is identical.

## Watchdog

Main-queue heartbeat at 10 Hz. If no beat lands for > 5 s, the app
re-launches itself. A wedged main thread should self-recover within ~5 s,
never require a force-quit.

## Build & run

```sh
./scripts/make_app.sh     # swift build -c release → dist/Tach.app (ad-hoc signed)
open dist/Tach.app
```

- Apple Silicon only, no Intel code paths.
- `.accessory` activation policy / `LSUIElement` — menu bar only, no Dock icon.
- Ad-hoc signing (`codesign --force --sign -`) is required for SMAppService.

## SDK gotchas log (macOS 26.6.2, SDK 27.2)

1. `sysctlvm()` removed — raw sysctl for swap.
2. `xsw_usage` fields are `xsu_*`, bytes.
3. `cpu_ticks` order: user(0), system(1), idle(2), nice(3).
4. `IORegistryEntryCreateCFProperties` wants `&Unmanaged<CFMutableDictionary>?`.
5. NSMenu item views size from frame, not constraints.
6. `[NSTextField?]` IUO arrays are non-optional elements in practice.
7. `SCDynamicStoreCopyInterfaceNames` doesn't exist in this SDK.
8. `SCNetworkInterfaceCopyAll()` returns non-optional CFArray.
9. Swift: `&` and `>>` bind looser than `>=` — parenthesize bit math.
10. `ifa_name` is IUO.
11. `NSMenu.items` is non-optional.
12. `IOObjectGetClass` needs the 2-param out-param form.
13. `IOObjectGetParent` / `IOObjectGetRegistryEntryID` aren't in Swift IOKit —
    use `IORegistryEntryGetParentEntry` / `IORegistryEntryGetRegistryEntryID`.
14. `IODiskName` absent.
15. Swift tuple `+=` doesn't exist.
16. `IOUSBHostController` absent from class chains on Apple Silicon — see disk
    section.
17. `NSBezierPath.init(cgPath:)` needs macOS 14 — build with plain
    NSBezierPath.
18. `NSMenu.isTracking` not available in this SDK — use
    `NSMenuDelegate.menuWillOpen`/`menuDidClose`.
19. Git: with a gh-managed token, `gh auth setup-git` is required for HTTPS
    push.
20. Status items are not reachable via System Events/AX on this OS —
    login-item verification must read `SMAppService` status in-app.

## Verification log

- RAM matches Activity Monitor's "Memory Used". ✅
- GPU live on M-series (AGXAcceleratorG15X). ✅
- Net aggregate = sum of `en*`; per-interface rows with real names. ✅
- Disk aggregate covers all disks; every disk gets a row (internal +
  external, idle or busy). ✅
- Duplicate USB drivers collapse correctly. ✅
- Sleep/wake: process survives lid close; values resume live. ✅
- Login item registers; OS reports `.enabled` (checkmark). ✅
- No menu reflow while open (regression: misclick on Quit). ✅
- 48 h soak: in progress from the first run of the M4 build.
