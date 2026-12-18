// SystemStats.swift — thin Swift view of the Rust syscore machine reader.
//
// The readings (CPU load, SMC temperature, memory, disk, network rate, battery, uptime) and their
// previous-sample state live in syscore/src/lib.rs. This file maps the C struct to SystemSnapshot.

import AppKit
import Foundation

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

    func read() -> SystemSnapshot {
        var raw = ScSystem()
        sc_system_read(&raw)
        var s = SystemSnapshot()
        s.cpuLoad = raw.cpu_load
        s.cpuTemp = raw.cpu_temp >= 0 ? Int(raw.cpu_temp) : nil
        s.memUsed = raw.mem_used
        s.memTotal = raw.mem_total
        s.diskFree = raw.disk_free
        s.diskTotal = raw.disk_total
        s.netDown = raw.net_down
        s.netUp = raw.net_up
        s.battery = Int(raw.battery)
        s.charging = raw.charging != 0
        s.uptime = raw.uptime
        return s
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

/// Colour rule shared by the menu bar and the menu rows.
enum ReadingColor {
    static func of(_ value: Double, warn: Double, hot: Double, base: NSColor) -> NSColor {
        if value >= hot { return .systemRed }
        if value >= warn { return .systemOrange }
        return base
    }
}
