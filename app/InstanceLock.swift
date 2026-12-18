// InstanceLock.swift — keep exactly one copy of the menu bar app alive.
// The flock lives in Rust (syscore); the kernel releases it when the process exits.

import Foundation

enum InstanceLock {
    /// Returns false when another copy is already running.
    @discardableResult
    static func claim() -> Bool {
        sc_instance_lock_claim() != 0
    }
}
