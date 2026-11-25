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
/// SCSI name is generic, the real name is the USB Product Name). The
/// aggregate covers every disk; the breakdown rows list external drives
/// only (USB / Thunderbolt topology). Public IOKit only.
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
        var perDisk: [UInt64: (key: DiskKey, external: Bool, reads: UInt64, writes: UInt64)] = [:]

        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            guard let stats = statistics(for: svc),
                  let disk = physicalDisk(for: svc) else { continue }
            let e = perDisk[disk.id] ?? (disk.key, disk.external, 0, 0)
            perDisk[disk.id] = (e.key, e.external, e.reads + stats.reads, e.writes + stats.writes)
        }

        let now = Date()
        defer {
            for (id, v) in perDisk { prev[id] = (v.reads, v.writes, now) }
        }

        // Delta per provider, collapsing entries with identical identity
        // (a phantom duplicate driver sometimes registers twice for one
        // USB disk — same name, serial and port, so it folds here).
        var byKey: [DiskKey: (external: Bool, r: Double, w: Double)] = [:]
        for (id, v) in perDisk {
            guard let p = prev[id], now.timeIntervalSince(p.time) > 0,
                  v.reads >= p.reads, v.writes >= p.writes else { continue }
            let dt = now.timeIntervalSince(p.time)
            let r = Double(v.reads - p.reads) / dt
            let w = Double(v.writes - p.writes) / dt
            let e = byKey[v.key] ?? (v.external, 0.0, 0.0)
            byKey[v.key] = (e.external || v.external, e.r + r, e.w + w)
        }

        // Aggregate covers all disks; rows are external-only.
        var totalR = 0.0, totalW = 0.0
        var ext: [(key: DiskKey, r: Double, w: Double)] = []
        for (key, v) in byKey {
            totalR += v.r
            totalW += v.w
            if v.external { ext.append((key, v.r, v.w)) }
        }
        // Cloned drives can share name and serial; if two rows would be
        // indistinguishable, disambiguate by port position.
        var counts: [String: Int] = [:]
        for e in ext { counts[e.key.display, default: 0] += 1 }
        var slices: [DiskSlice] = ext.map { e in
            let name = counts[e.key.display]! > 1 ? "\(e.key.display) [\(e.key.port)]" : e.key.display
            return DiskSlice(name: name, readBps: e.r, writeBps: e.w)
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

    /// The physical disk behind a driver: its provider in the service plane,
    /// with full identity. One chain walk collects the external markers,
    /// the USB device identity (real product name + serial — the SCSI layer
    /// only sees the generic "MassStorageClass"), and the PCIe port position.
    private func physicalDisk(for svc: io_registry_entry_t) -> (id: UInt64, key: DiskKey, external: Bool)? {
        var provider: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(svc, kIOServicePlane, &provider) == KERN_SUCCESS,
              provider != 0 else { return nil }
        defer { IOObjectRelease(provider) }

        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(provider, &id)
        guard id != 0 else { return nil }

        var name = "Disk"
        var serial = ""
        if let dc = registryProps(provider)["Device Characteristics"] as? [String: Any] {
            if let pn = dc["Product Name"] as? String, !pn.isEmpty { name = pn }
            if let sn = dc["Serial Number"] as? String { serial = Self.shortenSerial(sn) }
        }

        var external = false
        var port = ""
        var node = provider
        var owns = false
        for _ in 0..<16 {
            let cls = Self.className(node)
            if cls.contains("IOUSBHostDevice") || cls.contains("IOUSBHostInterface")
                || cls.contains("Thunderbolt") || cls.contains("ApplePCIECHostBridge") {
                // External: USB host device/interface (Apple Silicon XHCI
                // ports expose no IOUSBHostController class), or
                // Thunderbolt — TB NVMe enclosures present as plain PCIe
                // with no "Thunderbolt" class; the marker is
                // ApplePCIECHostBridge (TB3 PCIe host bridge under
                // AppleT8122PCIeC), which built-in disks never see.
                external = true
            }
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

        return (id, DiskKey(name: name, serial: serial, port: port), external)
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
