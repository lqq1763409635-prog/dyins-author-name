import Foundation
import Darwin

/// Reads cumulative byte counters for Wi-Fi (en0) and cellular (pdp_ip0)
/// via getifaddrs and turns them into per-second speeds.
final class SpeedMonitor {
    private var lastDown: UInt64 = 0
    private var lastUp: UInt64 = 0
    private var lastTime: Date?

    private func counters() -> (down: UInt64, up: UInt64) {
        var down: UInt64 = 0
        var up: UInt64 = 0
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (0, 0) }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let name = String(cString: cur.pointee.ifa_name)
            if (name == "en0" || name.hasPrefix("pdp_ip") || name.hasPrefix("utun")),
               cur.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let data = cur.pointee.ifa_data {
                let stats = data.assumingMemoryBound(to: if_data.self).pointee
                down += UInt64(stats.ifi_ibytes)
                up += UInt64(stats.ifi_obytes)
            }
            ptr = cur.pointee.ifa_next
        }
        return (down, up)
    }

    /// Returns bytes/second since the previous call.
    func sample() -> (down: Double, up: Double) {
        let now = Date()
        let c = counters()
        defer {
            lastDown = c.down
            lastUp = c.up
            lastTime = now
        }
        guard let last = lastTime else { return (0, 0) }
        let dt = now.timeIntervalSince(last)
        guard dt > 0.1 else { return (0, 0) }
        let dDown = c.down >= lastDown ? Double(c.down - lastDown) : 0
        let dUp = c.up >= lastUp ? Double(c.up - lastUp) : 0
        return (dDown / dt, dUp / dt)
    }

    static func format(_ bytesPerSecond: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = bytesPerSecond
        var i = 0
        while value >= 1024 && i < units.count - 1 {
            value /= 1024
            i += 1
        }
        if i == 0 { return String(format: "%.0f %@", value, units[i]) }
        return String(format: "%.1f %@", value, units[i])
    }
}
