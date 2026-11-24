import Foundation
import IOKit

/// GPU busy % from the IOAccelerator's IOKit "PerformanceStatistics"
/// dictionary — the same source Activity Monitor's GPU tab uses.
///
/// Deliberately the cheap design: public IOKit only, no private frameworks
/// (IOReport is not even present on this OS), no subscriptions, no
/// fork/exec of ioreport. We re-read the registry dictionary once per tick
/// (one small CFDictionary copy — microseconds).
final class GPUSampler {
    func sample() -> Double? {
        var it = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }

        var best: Double?
        while true {
            let svc = IOIteratorNext(it)
            if svc == 0 { break }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let cf = props?.takeRetainedValue() {
                let d = cf as NSDictionary
                if let ps = d["PerformanceStatistics"] as? [String: Any],
                   let v = ps["Device Utilization %"] as? Double {
                    best = max(best ?? 0, v)
                }
            }
            IOObjectRelease(svc)
        }
        return best
    }
}
