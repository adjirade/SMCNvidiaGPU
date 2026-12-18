// SMCFans.swift — thin Swift view of the Rust syscore AppleSMC reader.
//
// Laptop GPUs usually expose no fan of their own (the EC owns the cooler), so when the kext reports no GPU
// fan the menu falls back to these instead. The IOKit SMC calls live in syscore/src/lib.rs.

import Foundation

struct SMCFan {
    let index: Int
    let name: String
    let rpm: Int
}

final class SMCReader {
    static let shared = SMCReader()

    /// A temperature key decoded as sp78, read through syscore.
    func celsius(_ key: String) -> Double? {
        var value: Double = 0
        let ok = key.withCString { sc_smc_celsius($0, &value) }
        return ok != 0 ? value : nil
    }

    /// Every fan the SMC knows about, in index order.
    func systemFans() -> [SMCFan] {
        var raw = [ScFan](repeating: ScFan(), count: 8)
        let count = Int(sc_smc_fans(&raw, 8))
        guard count > 0 else { return [] }
        return (0..<min(count, 8)).map { i in
            SMCFan(index: Int(raw[i].index),
                   name: scString(raw[i].name).isEmpty ? "Fan \(raw[i].index)" : scString(raw[i].name),
                   rpm: Int(raw[i].rpm))
        }
    }
}
