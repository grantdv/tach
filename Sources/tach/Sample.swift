import Foundation

/// One snapshot of the whole system, taken on the sampler queue.
struct Sample: Equatable {
    var date: Date
    var cpu: CPUStat
    var gpu: GPUStat?           // nil if the GPU couldn't be read this tick
    var net: NetStat?           // nil until the first delta exists
    var disk: DiskStat?         // nil until the first delta exists
    var memory: MemoryStat
}

struct CPUStat: Equatable {
    var overallPct: Double      // 0...100 across all cores
    var perCorePct: [Double]    // one entry per physical core, 0...100
}

struct GPUStat: Equatable {
    var overallPct: Double      // 0...100, max across accelerators
}

struct MemoryStat: Equatable {
    var totalBytes: UInt64
    var appBytes: UInt64          // anonymous pages (Activity Monitor "App Memory")
    var wiredBytes: UInt64
    var compressedBytes: UInt64
    var swapBytes: UInt64

    /// Matches Activity Monitor's "Memory Used" = App + Wired + Compressed.
    /// We deliberately do NOT use (total - free): macOS fills free RAM with
    /// reclaimable file cache, so free is near zero and that formula pegs at 100.
    var usedPct: Double {
        totalBytes > 0
            ? 100.0 * Double(appBytes + wiredBytes + compressedBytes) / Double(totalBytes)
            : 0
    }
}

/// Fixed 60-second ring buffer at 1 Hz.
/// Owned by the sampler queue only — never read off that queue.
final class RingBuffer {
    let capacity: Int
    private var slots: [Sample?]
    private var head = 0    // next write index
    private var count = 0

    init(capacity: Int = 60) {
        self.capacity = capacity
        self.slots = Array(repeating: nil, count: capacity)
    }

    func push(_ s: Sample) {
        slots[head] = s
        head = (head + 1) % capacity
        count = min(count + 1, capacity)
    }

    /// Oldest → newest.
    var ordered: [Sample] {
        guard count > 0 else { return [] }
        var out: [Sample] = []
        out.reserveCapacity(count)
        let start = (head - count + capacity) % capacity
        for i in 0..<count {
            if let s = slots[(start + i) % capacity] { out.append(s) }
        }
        return out
    }

    var latest: Sample? {
        count > 0 ? slots[(head - 1 + capacity) % capacity] : nil
    }
}
