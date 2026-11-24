import Foundation

/// Samples memory from host_statistics64 (HOST_VM_INFO64) + swap usage.
/// Same counters Activity Monitor uses.
final class MemorySampler {
    private var totalBytes: UInt64 = 0
    private var pageSize: UInt64 = 0

    private func ensureConsts() -> Bool {
        if totalBytes == 0 {
            var v: UInt64 = 0
            var len = MemoryLayout<UInt64>.size
            if sysctlbyname("hw.memsize", &v, &len, nil, 0) == 0 { totalBytes = v }
        }
        if pageSize == 0 {
            var v: UInt32 = 0
            var len = MemoryLayout<UInt32>.size
            if sysctlbyname("hw.pagesize", &v, &len, nil, 0) == 0 { pageSize = UInt64(v) }
        }
        return totalBytes > 0 && pageSize > 0
    }

    func sample() -> MemoryStat? {
        guard ensureConsts() else { return nil }

        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        // Swap in use. sysctlvm() was removed from the current SDK; use the
        // CTL_VM/VM_SWAPUSAGE MIB directly. xsu_used is already in bytes.
        var swap = xsw_usage()
        var mib: [Int32] = [CTL_VM, 5]   // VM_SWAPUSAGE
        var len = MemoryLayout<xsw_usage>.size
        let ok = sysctl(&mib, 2, &swap, &len, nil, 0) == 0
            && len == MemoryLayout<xsw_usage>.size

        let ps = pageSize
        return MemoryStat(
            totalBytes: totalBytes,
            appBytes: UInt64(stats.internal_page_count) * ps,   // anonymous = "App Memory"
            wiredBytes: UInt64(stats.wire_count) * ps,
            compressedBytes: UInt64(stats.compressor_page_count) * ps,
            swapBytes: ok ? swap.xsu_used : 0
        )
    }
}
