import Foundation
import IOKit

struct DiskStat: Equatable {
    var readBps: Double     // bytes/sec, all physical volumes
    var writeBps: Double
}

/// Aggregate disk throughput from the IOBlockStorageDriver "Statistics"
/// registry dictionary — the same source Disk Arbitration tools use.
/// Public IOKit only; one registry pass per tick.
final class DiskSampler {
    private var prev: (reads: UInt64, writes: UInt64, time: Date)?

    func sample() -> DiskStat? {
        var it = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }

        var reads: UInt64 = 0, writes: UInt64 = 0
        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let cf = props?.takeRetainedValue() {
                let d = cf as NSDictionary
                if let s = d["Statistics"] as? [String: Any] {
                    reads  += (s["Bytes (Read)"]  as? UInt64) ?? 0
                    writes += (s["Bytes (Written)"] as? UInt64) ?? 0
                }
            }
            IOObjectRelease(svc)
        }

        let now = Date()
        defer { prev = (reads, writes, now) }

        guard let p = prev, now.timeIntervalSince(p.time) > 0,
              reads >= p.reads, writes >= p.writes else { return nil }
        let dt = now.timeIntervalSince(p.time)
        return DiskStat(readBps: Double(reads - p.reads) / dt,
                        writeBps: Double(writes - p.writes) / dt)
    }
}
