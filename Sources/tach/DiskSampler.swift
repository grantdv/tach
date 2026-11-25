import Foundation
import IOKit

struct DiskSlice: Equatable {
    var name: String             // e.g. "Samsung T7"
    var readBps: Double          // bytes/sec
    var writeBps: Double
}

struct DiskStat: Equatable {
    var readBps: Double          // summed across all physical disks
    var writeBps: Double
    var slices: [DiskSlice]      // per-external-disk breakdown
}

/// Disk throughput from the IOBlockStorageDriver "Statistics" registry dict.
///
/// Each driver's provider (the IOBlockStorageDevice) is the physical disk;
/// its "Device Characteristics" dictionary carries a "Product Name" we use
/// as the display label. The aggregate covers every disk; the breakdown
/// rows list external drives only (USB / Thunderbolt topology), which is
/// what a user plugging in media drives cares about. Public IOKit only.
final class DiskSampler {
    private var prev: [UInt64: (reads: UInt64, writes: UInt64, time: Date)] = [:]
        // keyed by the provider's registry entry ID
    private var lastSort = Date.distantPast
    private var lastOrder: [String] = []   // names, current display order
    private var lastActive: [String: Date] = [:]   // name → last nonzero tick
    private let inactiveGrace: TimeInterval = 10   // keep a row 10 s after it goes quiet

    func sample() -> DiskStat? {
        var it = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }

        // Accumulate raw counters per physical disk.
        var perDisk: [UInt64: (name: String, external: Bool, reads: UInt64, writes: UInt64)] = [:]

        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            guard let stats = statistics(for: svc),
                  let disk = physicalDisk(for: svc) else { continue }
            let e = perDisk[disk.id] ?? (disk.name, disk.external, 0, 0)
            perDisk[disk.id] = (e.name, e.external, e.reads + stats.reads, e.writes + stats.writes)
        }

        let now = Date()
        defer {
            for (id, v) in perDisk { prev[id] = (v.reads, v.writes, now) }
        }

        // Delta per provider, collapsing entries with identical names (a
        // phantom duplicate driver sometimes registers twice for one USB disk).
        var byName: [String: (external: Bool, r: Double, w: Double)] = [:]
        for (id, v) in perDisk {
            guard let p = prev[id], now.timeIntervalSince(p.time) > 0,
                  v.reads >= p.reads, v.writes >= p.writes else { continue }
            let dt = now.timeIntervalSince(p.time)
            let r = Double(v.reads - p.reads) / dt
            let w = Double(v.writes - p.writes) / dt
            let e = byName[v.name] ?? (v.external, 0.0, 0.0)
            byName[v.name] = (e.external || v.external, e.r + r, e.w + w)
        }

        // Aggregate covers all disks; rows are external-only.
        var totalR = 0.0, totalW = 0.0
        var slices: [DiskSlice] = []
        for (name, v) in byName {
            totalR += v.r
            totalW += v.w
            if v.external {
                slices.append(DiskSlice(name: name, readBps: v.r, writeBps: v.w))
            }
        }

        // Show every active external disk — no cap. A row lingers for a
        // short grace period after going quiet so intermittent traffic
        // doesn't make rows flicker.
        for s in slices where s.readBps > 0 || s.writeBps > 0 {
            lastActive[s.name] = now
        }
        slices = slices.filter { s in
            if s.readBps > 0 || s.writeBps > 0 { return true }
            guard let t = lastActive[s.name] else { return false }
            return now.timeIntervalSince(t) <= inactiveGrace
        }
        // No external rows right now is a normal state (nothing plugged in
        // or all quiet past the grace period) — still return the aggregate.

        // Most active first, re-ranked every 5 s so rows don't shuffle.
        if now.timeIntervalSince(lastSort) >= 5 {
            slices.sort { $0.readBps + $0.writeBps > $1.readBps + $1.writeBps }
            lastSort = now
        } else if !lastOrder.isEmpty {
            slices.sort {
                (lastOrder.firstIndex(of: $0.name) ?? .max)
                    < (lastOrder.firstIndex(of: $1.name) ?? .max)
            }
        }
        lastOrder = slices.map(\.name)
        return DiskStat(readBps: totalR, writeBps: totalW, slices: slices)
    }

    private func statistics(for svc: io_registry_entry_t) -> (reads: UInt64, writes: UInt64)? {
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let cf = props?.takeRetainedValue(),
              let s = (cf as NSDictionary)["Statistics"] as? [String: Any] else { return nil }
        return ((s["Bytes (Read)"] as? UInt64) ?? 0,
                (s["Bytes (Written)"] as? UInt64) ?? 0)
    }

    /// The physical disk behind a driver: its provider in the service plane.
    private func physicalDisk(for svc: io_registry_entry_t) -> (id: UInt64, name: String, external: Bool)? {
        var provider: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(svc, kIOServicePlane, &provider) == KERN_SUCCESS,
              provider != 0 else { return nil }
        defer { IOObjectRelease(provider) }

        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(provider, &id)
        guard id != 0 else { return nil }

        var name = "Disk"
        var props: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(provider, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let cf = props?.takeRetainedValue(),
           let dc = (cf as NSDictionary)["Device Characteristics"] as? [String: Any],
           let pn = dc["Product Name"] as? String, !pn.isEmpty {
            name = pn
        }
        return (id, name, isExternal(provider))
    }

    /// External if any service-plane ancestor is a USB host device/interface
    /// (Apple Silicon XHCI ports expose no IOUSBHostController class), or is
    /// Thunderbolt-attached. TB NVMe enclosures present as plain PCIe devices
    /// with no "Thunderbolt" class in the chain — the marker is
    /// ApplePCIECHostBridge (the TB3 PCIe host bridge, under
    /// AppleT8122PCIeC), which built-in disks never see: the internal NVMe
    /// and SD slot hang off AppleT6030PCIe / ApplePCIEHostBridge instead.
    private func isExternal(_ start: io_registry_entry_t) -> Bool {
        var node = start
        var owns = false
        for _ in 0..<16 {
            var buf = [CChar](repeating: 0, count: 64)
            if IOObjectGetClass(node, &buf) == KERN_SUCCESS {
                let cls = String(cString: buf)
                if cls.contains("IOUSBHostDevice") || cls.contains("IOUSBHostInterface")
                    || cls.contains("Thunderbolt") || cls.contains("ApplePCIECHostBridge") { return true }
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { break }
            if owns { IOObjectRelease(node) }
            node = parent
            owns = true
        }
        if owns { IOObjectRelease(node) }
        return false
    }
}
