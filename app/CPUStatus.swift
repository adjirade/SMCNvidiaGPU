// CPUStatus.swift — thin Swift view of the Rust syscore CPU reader.
//
// All sysctl reading, telemetry parsing and the profile write live in syscore/src/lib.rs. This file only
// maps the C struct to the properties the menu and the dashboard use.

import Foundation

/// Read a fixed-size C char array (imported as a tuple) as a Swift string.
func scString<T>(_ tuple: T) -> String {
    var value = tuple
    return withUnsafeBytes(of: &value) { raw in
        let bytes = raw.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct CPUStatus {
    var pluginLoaded = false        // debug.hc_stat or debug.hc_telemetry answered
    var telemetry = false           // 0.7.0+ readout (temperature, MHz, package limits)
    var writable = false            // debug.hc_profile accepts writes (profile switching usable)
    var brand = "CPU"
    var temp: Int?
    var pMHz: Int?
    var eMHz: Int?
    var profile: Int?
    var plText = ""
    var ac = -1                     // 1 mains, 0 battery, -1 unknown
    var thermal = false
    var mode: Int?
    var strict = false
    var smt = false
    var pMask = ""
    var eMask = ""
    var profRep = ""
    var hwpRep = ""

    static func read() -> CPUStatus {
        var raw = ScCpuStatus()
        sc_cpu_read(&raw)
        return map(raw)
    }

    private static func map(_ raw: ScCpuStatus) -> CPUStatus {
        var s = CPUStatus()
        s.pluginLoaded = raw.plugin_loaded != 0
        s.telemetry = raw.telemetry != 0
        s.writable = raw.writable != 0
        s.brand = scString(raw.brand).isEmpty ? "Intel CPU" : scString(raw.brand)
        s.temp = raw.temp == -9999 ? nil : Int(raw.temp)
        s.pMHz = raw.p_mhz < 0 ? nil : Int(raw.p_mhz)
        s.eMHz = raw.e_mhz < 0 ? nil : Int(raw.e_mhz)
        s.profile = raw.profile < 0 ? nil : Int(raw.profile)
        s.plText = scString(raw.pl_text)
        s.ac = Int(raw.ac)
        s.thermal = raw.thermal != 0
        s.mode = raw.mode < 0 ? nil : Int(raw.mode)
        s.strict = raw.strict != 0
        s.smt = raw.smt != 0
        s.pMask = scString(raw.p_mask)
        s.eMask = scString(raw.e_mask)
        s.profRep = scString(raw.prof_rep)
        s.hwpRep = scString(raw.hwp_rep)
        return s
    }

    /// Parses one debug.hc_telemetry line into `s` (used by `--cpu-parse`).
    static func apply(telemetry line: String, to s: inout CPUStatus) {
        var raw = ScCpuStatus()
        line.withCString { sc_cpu_parse($0, &raw) }
        s.telemetry = true
        s.pluginLoaded = true
        if raw.temp != -9999 { s.temp = Int(raw.temp) }
        if raw.p_mhz >= 0 { s.pMHz = Int(raw.p_mhz) }
        if raw.e_mhz >= 0 { s.eMHz = Int(raw.e_mhz) }
        if raw.profile >= 0 { s.profile = Int(raw.profile) }
        let pl = scString(raw.pl_text)
        if !pl.isEmpty { s.plText = pl }
        if raw.ac >= 0 { s.ac = Int(raw.ac) }
        let low = line.lowercased()
        if low.contains("thermal") { s.thermal = raw.thermal != 0 }
    }

    /// Writes debug.hc_profile. Only a profile index is sent; the kext validates the range itself.
    static func setProfile(_ value: Int) -> Bool {
        guard value >= 0, value <= 2 else { return false }
        return sc_cpu_set_profile(Int32(value)) != 0
    }

    static let profileNames = ["normal", "boost", "safeguard"]

    var profileName: String {
        guard let p = profile, p >= 0, p < CPUStatus.profileNames.count else { return "—" }
        return CPUStatus.profileNames[p]
    }

    /// Plain-text dump for `SMCNvidiaGPUStatus --cpu-dump`.
    func dump() -> String {
        var lines: [String] = []
        lines.append("cpu: \(brand)")
        lines.append("plugin: \(pluginLoaded ? "loaded" : "not loaded")\(telemetry ? " (telemetry)" : " (no telemetry: pre-0.7.0)")")
        lines.append("temperature: \((temp ?? -1) >= 0 ? "\(temp!) C" : "n/a (sensor unreadable)")")
        lines.append("P peak: \((pMHz ?? 0) > 0 ? "\(pMHz!) MHz" : "n/a (no sample yet)")")
        lines.append("E peak: \((eMHz ?? 0) > 0 ? "\(eMHz!) MHz" : "n/a (no sample yet)")")
        let pl = plText.isEmpty ? "" : " (PL \(plText))"
        lines.append("profile: \(profileName)\(pl)")
        lines.append("ac: \(ac < 0 ? "unknown" : (ac > 0 ? "mains" : "battery"))")
        lines.append("thermal safeguard: \(thermal ? "on" : "off")")
        lines.append("scheduler: mode \(mode.map(String.init) ?? "?")\(strict ? " strict-ok" : "")\(smt ? " smt" : "")")
        lines.append("masks: P \(pMask.isEmpty ? "?" : pMask) E \(eMask.isEmpty ? "?" : eMask)")
        lines.append("profile control: \(writable ? "available (debug.hc_profile)" : "unavailable")")
        if !profRep.isEmpty { lines.append("profile report: \(profRep)") }
        if !hwpRep.isEmpty { lines.append("hwp report: \(hwpRep)") }
        return lines.joined(separator: "\n")
    }
}
