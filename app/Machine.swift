// Machine.swift — is this a laptop? The battery probe lives in syscore (Rust).

import Foundation

enum Machine {
    static var hasBattery: Bool { sc_has_battery() != 0 }
}
