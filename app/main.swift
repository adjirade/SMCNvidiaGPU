// Entry point. Kept in main.swift because top-level code is only allowed there when the app is built
// from several files.
//
// Two hidden arguments make the login item testable without clicking through the menu:
//   SMCNvidiaGPUStatus --enable-login-item   → installs the LaunchAgent, exit code 0 on success
//   SMCNvidiaGPUStatus --disable-login-item  → removes it

import Foundation

if CommandLine.arguments.contains("--enable-login-item") {
    exit(LoginItem.enable() ? 0 : 1)
}
if CommandLine.arguments.contains("--disable-login-item") {
    LoginItem.disable()
    exit(0)
}

// Prints the CPU readout the menu would show, so the sysctl parsing can be tested headlessly.
if CommandLine.arguments.contains("--cpu-dump") {
    print(CPUStatus.read().dump())
    exit(0)
}

// Same, but with a debug.hc_telemetry line supplied on the command line, so the format the kext writes
// can be checked without booting that kext.
if let i = CommandLine.arguments.firstIndex(of: "--cpu-parse"), i + 1 < CommandLine.arguments.count {
    var s = CPUStatus.read()
    CPUStatus.apply(telemetry: CommandLine.arguments[i + 1], to: &s)
    print(s.dump())
    exit(0)
}

guard InstanceLock.claim() else {
    exit(0)             // another copy is already in the menu bar
}

runApp()
