// CPUStatus.swift — CPU readout and IntelHybridCores profile control for SMCNvidiaGPUStatus.
//
// Everything comes from the sysctls the IntelHybridCores plugin publishes:
//
//   debug.hc_telemetry   "temp 63 C | P 4300 MHz | E 2900 MHz | profile 1 | pl 70/95 W | ac 1 | thermal on"
//   debug.hc_profile     0 normal, 1 boost, 2 safeguard (read/write)
//   debug.hc_profrep     what the last profile apply actually did
//   debug.hc_hwp         per-CPU HWP/EPP result
//   debug.hc_stat        scheduler state, mode, masks
//   debug.hc_mode        0..4 (read/write)
//
// A plugin older than 0.7.0 has none of the first four, so every field is optional and the menu says what
// is missing instead of showing zeros. Nothing here writes unless the user picks a profile.

import Foundation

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
        var s = CPUStatus()
        s.brand = sysctlText("machdep.cpu.brand_string") ?? "Intel CPU"

        if let t = sysctlText("debug.hc_telemetry") { apply(telemetry: t, to: &s) }
        if let stat = sysctlText("debug.hc_stat") {
            s.pluginLoaded = true
            s.strict = stat.contains("strict-ok")
            s.smt = stat.contains(" smt")
            if let m = capture(#"\bmode (\d+)"#, in: stat).flatMap(Int.init) { s.mode = m }
            s.pMask = capture(#"\bP (0x[0-9a-fA-F]+)"#, in: stat) ?? ""
            s.eMask = capture(#"\bE (0x[0-9a-fA-F]+)"#, in: stat) ?? ""
        }
        if s.mode == nil, let m = sysctlInt("debug.hc_mode") { s.mode = m; s.pluginLoaded = true }
        if s.profile == nil, let p = sysctlInt("debug.hc_profile") { s.profile = p }
        // Present since 0.7.0; asking is also how the app knows switching will work.
        s.writable = sysctlInt("debug.hc_profile") != nil
        if let r = sysctlText("debug.hc_profrep"), r != "off" { s.profRep = r }
        if let r = sysctlText("debug.hc_hwp"), r != "off" { s.hwpRep = r }
        return s
    }

    /// Parses one debug.hc_telemetry line, the exact string the kext formats:
    /// "temp 63 C | P 4300 MHz | E 2900 MHz | profile 1 | pl 70/95 W | ac 1 | thermal on".
    /// Kept separate from sysctl reading so `--cpu-parse` can check the format against a synthetic line,
    /// which is the only way to test it without booting the matching kext.
    static func apply(telemetry line: String, to s: inout CPUStatus) {
        s.telemetry = true
        s.pluginLoaded = true
        for raw in line.split(separator: "|") {
            let part = raw.trimmingCharacters(in: .whitespaces)
            let low = part.lowercased()
            if low.hasPrefix("temp") { s.temp = firstNumber(part) }
            else if low.hasPrefix("p ") { s.pMHz = firstNumber(part) }
            else if low.hasPrefix("e ") { s.eMHz = firstNumber(part) }
            else if low.hasPrefix("profile") { s.profile = firstNumber(part) }
            else if low.hasPrefix("pl ") { s.plText = String(part.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
            else if low.hasPrefix("ac ") { s.ac = firstNumber(part) ?? -1 }
            else if low.hasPrefix("thermal") { s.thermal = low.contains("on") }
        }
    }

    /// Writes debug.hc_profile. Only a profile index is sent; the kext validates the range itself and
    /// answers EINVAL for anything else, so a mistake here cannot reach an MSR.
    static func setProfile(_ value: Int) -> Bool {
        guard value >= 0, value <= 2 else { return false }
        var v = Int32(value)
        return sysctlbyname("debug.hc_profile", nil, nil, &v, MemoryLayout<Int32>.size) == 0
    }

    static let profileNames = ["normal", "boost", "safeguard"]

    var profileName: String {
        guard let p = profile, p >= 0, p < CPUStatus.profileNames.count else { return "—" }
        return CPUStatus.profileNames[p]
    }

    /// Plain-text dump for `SMCNvidiaGPUStatus --cpu-dump`, so the parsing can be checked without the UI.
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

// ---------------------------------------------------------------- small sysctl helpers

private func sysctlInt(_ name: String) -> Int? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
    if size == 4 {
        var v: Int32 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    if size == 8 {
        var v: Int64 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    return nil
}

private func sysctlText(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size + 1)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    let s = String(cString: buf)
    return s.isEmpty ? nil : s
}

/// First run of digits in a fragment ("P 4300 MHz" → 4300), so a leading label never has to be stripped
/// exactly and a negative temperature still parses.
private func firstNumber(_ text: String) -> Int? {
    var digits = ""
    var started = false
    for ch in text {
        if ch == "-" && !started { digits.append(ch); started = true; continue }
        if ch.isNumber { digits.append(ch); started = true }
        else if started { break }
    }
    return Int(digits)
}

private func capture(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
}
