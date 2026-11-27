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
    var slices: [DiskSlice]      // per-disk breakdown (internal + external)
}

/// Per-physical-disk identity: name + short serial + port position.
/// The serial distinguishes two identical enclosures; the port (USB
/// locationID or PCIe bus name) is the last-resort disambiguator for
/// cloned drives that report the same serial.
private struct DiskKey: Hashable {
    var name: String
    var serial: String          // already shortened
    var port: String
    var display: String { serial.isEmpty ? name : "\(name) (\(serial))" }
}

/// Disk throughput from the IOBlockStorageDriver "Statistics" registry dict.
///
/// Each driver's provider (the IOBlockStorageDevice) is the physical disk.
/// Display label: product name plus short serial (NVMe "Device
/// Characteristics" or the USB device descriptor — USB's "MassStorageClass"
/// SCSI name is generic, the real name is the USB Product Name). Every
/// disk gets a row — internal and external, idle or busy — so the menu
/// shows where all the IO is going. Public IOKit only.
final class DiskSampler {
    private var prev: [UInt64: (reads: UInt64, writes: UInt64, time: Date)] = [:]
    // Identity never changes while a disk is attached — cache the expensive
    // chain walk per provider ID so steady-state ticks are iterator +
    // counters only. (Profile: the per-tick walk was ~64% of tick CPU.)
    private var identityCache: [UInt64: DiskKey] = [:]
        // keyed by the provider's registry entry ID
    private var lastSort = Date.distantPast
    private var lastOrder: [String] = []   // names, current display order

    func sample() -> DiskStat? {
        var it = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }

        // Accumulate raw counters per physical disk.
        var perDisk: [UInt64: (key: DiskKey, reads: UInt64, writes: UInt64)] = [:]
        var seenIDs = Set<UInt64>()

        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            guard let stats = statistics(for: svc) else { continue }

            var provider: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(svc, kIOServicePlane, &provider) == KERN_SUCCESS,
                  provider != 0 else { continue }
            defer { IOObjectRelease(provider) }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(provider, &id)
            seenIDs.insert(id)

            guard let key = identityCache[id] ?? identity(for: provider) else { continue }
            if identityCache[id] == nil { identityCache[id] = key }

            let e = perDisk[id] ?? (key, 0, 0)
            perDisk[id] = (key, e.reads + stats.reads, e.writes + stats.writes)
        }

        // Drop cache entries for disks that are no longer present.
        for id in identityCache.keys where !seenIDs.contains(id) {
            identityCache.removeValue(forKey: id)
        }

        let now = Date()
        defer {
            for (id, v) in perDisk { prev[id] = (v.reads, v.writes, now) }
        }

        // Delta per provider, collapsing entries with identical identity
        // (a phantom duplicate driver sometimes registers twice for one
        // USB disk — same name, serial and port, so it folds here).
        var byKey: [DiskKey: (r: Double, w: Double)] = [:]
        for (id, v) in perDisk {
            guard let p = prev[id], now.timeIntervalSince(p.time) > 0,
                  v.reads >= p.reads, v.writes >= p.writes else { continue }
            let dt = now.timeIntervalSince(p.time)
            let r = Double(v.reads - p.reads) / dt
            let w = Double(v.writes - p.writes) / dt
            let e = byKey[v.key] ?? (0.0, 0.0)
            byKey[v.key] = (e.r + r, e.w + w)
        }

        // Every disk gets a row — internal and external, idle or busy.
        var totalR = 0.0, totalW = 0.0
        var entries: [(key: DiskKey, r: Double, w: Double)] = []
        for (key, v) in byKey {
            totalR += v.r
            totalW += v.w
            entries.append((key, v.r, v.w))
        }
        // Cloned drives can share name and serial; if two rows would be
        // indistinguishable, disambiguate by port position.
        var counts: [String: Int] = [:]
        for e in entries { counts[e.key.display, default: 0] += 1 }
        var slices: [DiskSlice] = entries.map { e in
            let name = counts[e.key.display]! > 1 ? "\(e.key.display) [\(e.key.port)]" : e.key.display
            return DiskSlice(name: name, readBps: e.r, writeBps: e.w)
        }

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

    /// Full identity for a disk provider. One chain walk collects the USB
    /// device identity (real product name + serial — the SCSI layer only sees
    /// the generic "MassStorageClass") and the PCIe port position. Expensive
    /// — call only when a provider ID appears for the first time.
    private func identity(for provider: io_registry_entry_t) -> DiskKey? {
        var name = "Disk"
        var serial = ""
        if let dc = registryProps(provider)["Device Characteristics"] as? [String: Any] {
            if let pn = dc["Product Name"] as? String, !pn.isEmpty { name = pn }
            if let sn = dc["Serial Number"] as? String { serial = Self.shortenSerial(sn) }
        }

        var port = ""
        var node = provider
        var owns = false
        for _ in 0..<16 {
            let cls = Self.className(node)
            if cls == "IOUSBHostDevice", port.isEmpty {
                let p = registryProps(node)
                if let pn = p["USB Product Name"] as? String, !pn.isEmpty { name = pn }
                if let sn = p["USB Serial Number"] as? String, !sn.isEmpty { serial = Self.shortenSerial(sn) }
                if let loc = (p["locationID"] as? NSNumber)?.uint64Value {
                    port = "usb-\(loc)"
                }
            }
            if cls == "IOPCIDevice", port.isEmpty {
                // Bus names like "pcie1987,5012" encode the TB port;
                // the "pcie-bridge" ones are generic — only take a comma.
                if let n = registryProps(node)["name"] {
                    let s = (n as? String)
                        ?? (n as? Data).flatMap { String(data: $0, encoding: .ascii) }
                        ?? ""
                    if s.contains(",") { port = s }
                }
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { break }
            if owns { IOObjectRelease(node) }
            node = parent
            owns = true
        }
        if owns { IOObjectRelease(node) }

        return DiskKey(name: name, serial: serial, port: port)
    }

    private static func className(_ node: io_registry_entry_t) -> String {
        var buf = [CChar](repeating: 0, count: 64)
        guard IOObjectGetClass(node, &buf) == KERN_SUCCESS else { return "" }
        return String(cString: buf)
    }

    private func registryProps(_ node: io_registry_entry_t) -> [String: Any] {
        var p: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(node, &p, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let cf = p?.takeRetainedValue() else { return [:] }
        return cf as NSDictionary as? [String: Any] ?? [:]
    }

    /// "20072851201346" → "51201346"; "000000001539" → "1539".
    private static func shortenSerial(_ s: String) -> String {
        var t = s
        while t.hasPrefix("0") && t.count > 1 { t.removeFirst() }
        if t.count > 8 { t = String(t.suffix(8)) }
        return t
    }
}
