// GPUInfo.swift — which card this is and where it sits.
//
// The IORegistry walk, the NVRM BAR1 lookup and the battery probe now live in syscore (Rust). This file
// keeps the Swift types and calls the C interface.

import Foundation

enum GPUBus {
    case pcie
    case thunderbolt
}

struct GPUInfo {
    let name: String
    let slot: String        // ACPI device name, e.g. GPP0
    let address: String     // 01:00.0
    let bus: GPUBus
    let vramMB: Int         // 0 when the node does not publish it

    var slotLine: String {
        address.isEmpty ? slot : "\(slot) · \(address)"
    }
}

enum GPUIdentity {
    private static var cached: GPUInfo?

    static func current() -> GPUInfo? {
        if let cached { return cached }
        var raw = ScGpuIdentity()
        sc_gpu_identity(&raw)
        guard raw.has != 0 else { return nil }
        let info = GPUInfo(name: scString(raw.name),
                           slot: scString(raw.slot),
                           address: scString(raw.address),
                           bus: raw.is_thunderbolt != 0 ? .thunderbolt : .pcie,
                           vramMB: Int(raw.vram_mb))
        cached = info
        return info
    }
}
