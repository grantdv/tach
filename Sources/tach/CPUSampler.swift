import Foundation

/// Samples CPU usage from kernel tick counters (host_processor_info).
/// One cheap syscall per tick — this is the same counter Activity Monitor reads.
///
/// The first call establishes a baseline and returns nil; the sampler is
/// stateful (needs the previous tick to compute a rate).
final class CPUSampler {
    private var lastTicks: [(busy: UInt64, idle: UInt64)] = []

    func sample() -> CPUStat? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount = mach_msg_type_number_t(0)
        let kr = host_processor_info(
            mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount
        )
        guard kr == KERN_SUCCESS, let ptr = info else { return nil }
        defer {
            let bytes = Int(infoCount) * MemoryLayout<host_cpu_load_info>.stride
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: ptr)), vm_size_t(bytes))
        }

        // processor_info_array_t is a raw integer_t*; reinterpret as the struct.
        let typed = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: host_cpu_load_info.self)
        let ticks: [(busy: UInt64, idle: UInt64)] = (0..<Int(cpuCount)).map { i in
            let t = typed[i]
            // cpu_ticks order (CPU_STATE_* in mach/machine.h):
            // user(0), system(1), idle(2), nice(3)
            let busy = UInt64(t.cpu_ticks.0) + UInt64(t.cpu_ticks.1) + UInt64(t.cpu_ticks.3)
            return (busy, UInt64(t.cpu_ticks.2))
        }
        defer { lastTicks = ticks }

        // Need a baseline before we can report anything — never show a stale/first tick.
        guard lastTicks.count == ticks.count, !lastTicks.isEmpty else { return nil }

        var perCore: [Double] = []
        perCore.reserveCapacity(ticks.count)
        var busySum = 0.0
        var idleSum = 0.0
        for (a, b) in zip(lastTicks, ticks) {
            let busy = Double(b.busy &- a.busy)
            let idle = Double(b.idle &- a.idle)
            let total = busy + idle
            perCore.append(total > 0 ? 100.0 * busy / total : 0)
            busySum += busy
            idleSum += idle
        }
        let total = busySum + idleSum
        return CPUStat(overallPct: total > 0 ? 100.0 * busySum / total : 0, perCorePct: perCore)
    }
}
