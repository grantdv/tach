import Foundation
import SystemConfiguration

struct NetSlice: Equatable {
    var bsdName: String          // e.g. "en0"
    var localName: String        // e.g. "Wi-Fi"
    var upBps: Double
    var downBps: Double
}

struct NetStat: Equatable {
    var upBps: Double            // bytes/sec, summed over all interfaces
    var downBps: Double
    var slices: [NetSlice]       // per-interface breakdown
}

/// Per-interface throughput from getifaddrs/if_data counter deltas.
///
/// Public API only, one getifaddrs call per tick. if_data counters are
/// 32-bit on Darwin; a counter wrap (possible on very busy links) shows
/// 0 for one tick — acceptable for v1.
final class NetworkSampler {
    private var prev: [String: (bytes: UInt64, time: Date)] = [:]
    private var names: [String: String]?   // bsd name → local name
    private var lastSort = Date.distantPast
    private var lastOrder: [String] = []   // bsd names, current display order
    private var lastActive: [String: Date] = [:]   // bsd name → last nonzero tick
    private let inactiveGrace: TimeInterval = 10   // keep a row for 10 s after it goes quiet

    private func localNames() -> [String: String] {
        if let cached = names { return cached }
        var result: [String: String] = [:]
        let cf = SCNetworkInterfaceCopyAll()
        for case let iface as SCNetworkInterface in cf as [AnyObject] {
                if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                   let name = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                    result[bsd] = name
                }
        }
        names = result
        return result
    }

    func sample() -> NetStat? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }

        var cur: [String: UInt64] = [:]
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let entry = p.pointee
            if let cptr = entry.ifa_name,
               let sa = entry.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
               let data = entry.ifa_data {
                let cstr = String(cString: cptr)
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                // Physical links only. utun (VPN) duplicates the traffic of
                // the link it rides on, so summing it would double-count.
                if cstr.hasPrefix("en") {
                    // Pack the two 32-bit counters into one 64-bit value.
                    cur[cstr] = UInt64(d.ifi_ibytes) | (UInt64(d.ifi_obytes) << 32)
                }
            }
            ptr = entry.ifa_next
        }

        let now = Date()
        var totalUp = 0.0, totalDown = 0.0
        var slices: [NetSlice] = []

        for (name, packed) in cur {
            let inBytes = packed & 0xFFFF_FFFF
            let outBytes = packed >> 32
            guard let p = prev[name], now.timeIntervalSince(p.time) > 0 else { continue }
            // Counter wrap → treat as zero rather than a huge negative.
            let pIn  = p.bytes & 0xFFFF_FFFF
            let pOut = p.bytes >> 32
            let din  = inBytes  >= pIn  ? inBytes  - pIn  : 0
            let dout = outBytes >= pOut ? outBytes - pOut : 0
            let dt = now.timeIntervalSince(p.time)
            let up = Double(dout) / dt
            let down = Double(din) / dt
            totalUp += up
            totalDown += down
            // Show every physical interface, even idle ones, so the row
            // set is stable instead of appearing and disappearing.
            slices.append(NetSlice(bsdName: name, localName: localNames()[name] ?? name,
                                   upBps: up, downBps: down))
        }

        // Store the combined 64-bit view for the next tick.
        prev = cur.mapValues { ($0, now) }

        // Show every active interface — no cap. A row lingers for a short
        // grace period after going quiet so intermittent traffic doesn't
        // make rows flicker. Totals still cover everything.
        for s in slices where s.upBps > 0 || s.downBps > 0 {
            lastActive[s.bsdName] = now
        }
        slices = slices.filter { s in
            if s.upBps > 0 || s.downBps > 0 { return true }
            guard let t = lastActive[s.bsdName] else { return false }
            return now.timeIntervalSince(t) <= inactiveGrace
        }
        guard !slices.isEmpty else { return nil }
        applyStableOrder(&slices, name: { $0.bsdName }, activity: { $0.upBps + $0.downBps }, now: now)
        return NetStat(upBps: totalUp, downBps: totalDown, slices: slices)
    }

    /// Re-rank by activity only every 5 s; between passes keep the last
    /// order (new interfaces land at the bottom) so rows don't dance.
    private func applyStableOrder<T>(_ slices: inout [T], name: (T) -> String,
                                     activity: (T) -> Double, now: Date) {
        if now.timeIntervalSince(lastSort) >= 5 {
            slices.sort { activity($0) > activity($1) }
            lastSort = now
        } else if !lastOrder.isEmpty {
            slices.sort {
                (lastOrder.firstIndex(of: name($0)) ?? .max)
                    < (lastOrder.firstIndex(of: name($1)) ?? .max)
            }
        }
        lastOrder = slices.map(name)
    }
}
