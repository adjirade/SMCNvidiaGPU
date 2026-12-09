// SystemStats.swift — whole-machine readings for the menu bar: CPU load and temperature, memory, disk,
// network throughput, battery and uptime.
//
// Everything is read directly (host_statistics, getifaddrs, IOPowerSources, AppleSMC), so the menu bar
// keeps working when a kext publishes nothing. The values are sampled on the existing 2 s refresh, and the
// two rate meters (CPU, network) use the delta since the previous sample.

import AppKit
import Foundation
import IOKit
import IOKit.ps

struct SystemSnapshot {
    var cpuLoad = 0.0                 // 0…1 over the last sampling interval
    var cpuTemp: Int?
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = 0
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
    var netDown = 0.0                 // bytes/s
    var netUp = 0.0
    var battery = -1                  // percent, -1 when there is no battery
    var charging = false
    var uptime: TimeInterval = 0

    var memFraction: Double { memTotal > 0 ? Double(memUsed) / Double(memTotal) : 0 }
    var diskUsedFraction: Double { diskTotal > 0 ? Double(diskTotal - diskFree) / Double(diskTotal) : 0 }
}

final class SystemStats {
    static let shared = SystemStats()

    private var lastCPUTicks: (busy: UInt64, total: UInt64)?
    private var lastNet: (inBytes: UInt64, outBytes: UInt64, at: TimeInterval)?

    func read() -> SystemSnapshot {
        var s = SystemSnapshot()
        s.cpuLoad = cpuLoad()
        s.cpuTemp = cpuTemperature()
        (s.memUsed, s.memTotal) = memory()
        (s.diskFree, s.diskTotal) = disk()
        (s.netDown, s.netUp) = network()
        (s.battery, s.charging) = battery()
        s.uptime = ProcessInfo.processInfo.systemUptime
        return s
    }

    // ------------------------------------------------------------ CPU

    private func cpuLoad() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        let busy = user + system + nice
        let total = busy + idle
        defer { lastCPUTicks = (busy, total) }
        guard let previous = lastCPUTicks, total > previous.total else { return 0 }
        let deltaTotal = total - previous.total
        let deltaBusy = busy > previous.busy ? busy - previous.busy : 0
        return deltaTotal > 0 ? min(1, Double(deltaBusy) / Double(deltaTotal)) : 0
    }

    /// Package temperature from the SMC (sp78). Some Macs expose only the diode keys, so every plausible
    /// one is tried and the first sane reading wins.
    private func cpuTemperature() -> Int? {
        for key in ["TC0P", "TC0D", "TCXC", "TC0E", "TC1C"] {
            if let celsius = SMCReader.shared.celsius(key), celsius > 15, celsius < 115 {
                return Int(celsius.rounded())
            }
        }
        /* VirtualSMC on a Hackintosh often exposes no TxxP key. The IntelHybridCores plugin reads the same
         * package sensor through an MSR, so fall back to its telemetry when the SMC stays silent. */
        if let telemetry = CPUStatus.read().temp, telemetry > 15, telemetry < 115 { return telemetry }
        return nil
    }

    // ------------------------------------------------------------ memory

    private func memory() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, total) }
        let page = UInt64(vm_kernel_page_size)
        let active = UInt64(stats.active_count) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        return (min(total, active + wired + compressed), total)
    }

    // ------------------------------------------------------------ disk

    private func disk() -> (free: Int64, total: Int64) {
        let url = URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return (0, 0) }
        let free = values.volumeAvailableCapacityForImportantUsage ?? 0
        let total = Int64(values.volumeTotalCapacity ?? 0)
        return (free, total)
    }

    // ------------------------------------------------------------ network

    private func network() -> (down: Double, up: Double) {
        var inBytes: UInt64 = 0
        var outBytes: UInt64 = 0
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0, let first = list {
            for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
                guard let address = ptr.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK) else { continue }
                let name = String(cString: ptr.pointee.ifa_name)
                if name.hasPrefix("lo") { continue }        // loopback traffic is not network use
                guard let data = ptr.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
                inBytes += UInt64(data.pointee.ifi_ibytes)
                outBytes += UInt64(data.pointee.ifi_obytes)
            }
            freeifaddrs(list)
        }
        let now = Date().timeIntervalSince1970
        defer { lastNet = (inBytes, outBytes, now) }
        guard let previous = lastNet else { return (0, 0) }
        let elapsed = now - previous.at
        guard elapsed > 0.5 else { return (0, 0) }          // too soon for a meaningful rate
        let down = inBytes >= previous.inBytes ? Double(inBytes - previous.inBytes) / elapsed : 0
        let up = outBytes >= previous.outBytes ? Double(outBytes - previous.outBytes) / elapsed : 0
        return (down, up)
    }

    // ------------------------------------------------------------ battery

    private func battery() -> (percent: Int, charging: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return (-1, false) }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(blob, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            guard let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let charging = (description[kIOPSIsChargingKey] as? Bool) ?? false
            return (Int((Double(current) / Double(max) * 100).rounded()), charging)
        }
        return (-1, false)
    }
}

extension SMCReader {
    /// A temperature key, decoded as sp78 (signed 8.8 fixed point) — the format every TxxP/TxxD key uses.
    /// `number(_:)` treats two-byte keys as fpe2 (the fan format), which would read a temperature 4× too low.
    func celsius(_ key: String) -> Double? {
        guard let bytes = value(key), bytes.count == 2 else { return nil }
        let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        let value = Double(raw) / 256.0
        return value > 0 && value < 150 ? value : nil
    }
}

/// One field, no widest-case padding: what the menu bar can afford for the network rate.
enum CompactRate {
    static func text(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1024 { return "0" }
        if bytesPerSecond < 1_048_576 { return String(format: "%.0fK", bytesPerSecond / 1024) }
        return String(format: "%.1fM", bytesPerSecond / 1_048_576)
    }
}

/// Colour rule shared by the menu bar and the menu rows: cool stays the menu bar's own ink (white on a dark
/// bar, black on a light one), warm turns orange and hot turns red.
enum ReadingColor {
    static func of(_ value: Double, warn: Double, hot: Double, base: NSColor) -> NSColor {
        if value >= hot { return .systemRed }
        if value >= warn { return .systemOrange }
        return base
    }
}
