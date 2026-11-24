import Foundation
import SystemConfiguration

struct NetStat: Equatable {
    var upBps: Double            // bytes/sec, summed over all interfaces
    var downBps: Double
    var bsdName: String          // busiest interface, e.g. "en0"
    var localName: String        // e.g. "Wi-Fi"
}

/// Per-interface throughput from getifaddrs/if_data counter deltas.
///
/// Public API only, one getifaddrs call per tick. if_data counters are
/// 32-bit on Darwin; a counter wrap (possible on very busy links) shows
/// 0 for one tick — acceptable for v1.
final class NetworkSampler {
    private var prev: [String: (bytes: UInt64, time: Date)] = [:]
    private var names: [String: String]?   // bsd name → local name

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
        var busiest: (bsd: String, total: UInt64)?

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
            totalUp += Double(dout) / dt
            totalDown += Double(din) / dt
            let total = din + dout
            if total > 0, busiest == nil || total > busiest!.total {
                busiest = (name, total)
            }
        }

        // Store the combined 64-bit view for the next tick.
        prev = cur.mapValues { ($0, now) }

        guard let b = busiest else { return nil }
        let names = localNames()
        return NetStat(upBps: totalUp, downBps: totalDown, bsdName: b.bsd,
                       localName: names[b.bsd] ?? b.bsd)
    }
}
