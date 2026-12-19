// Entry point. Kept in main.swift because top-level code is only allowed there when the app is built
// from several files.
//
// Two hidden arguments make the login item testable without clicking through the menu:
//   SMCNvidiaGPUStatus --enable-login-item   → installs the LaunchAgent, exit code 0 on success
//   SMCNvidiaGPUStatus --disable-login-item  → removes it

import AppKit
import ApplicationServices
import Foundation

/// Every exit path leaves without running C++ static destructors. Once ONNX Runtime is loaded,
/// normal exit() aborts in its tear-down (a C++ mutex is destroyed while the dylib unloads);
/// flushing our own output and calling _exit avoids that crash for the app and CLI helpers alike.
func appExit(_ code: Int32) -> Never {
    fflush(nil)
    _exit(code)
}

// `SMCNvidiaGPUStatus --nvidia-smi …` runs the bundled script in place, which makes
// `alias nvidia-smi=/Applications/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus`
// unnecessary too — see NvidiaSmiTool.
if let flag = CommandLine.arguments.firstIndex(of: "--nvidia-smi") {
    appExit(NvidiaSmiTool.run(Array(CommandLine.arguments[(flag + 1)...])))
}

if CommandLine.arguments.contains("--install-nvidia-smi") {
    appExit(NvidiaSmiTool.install() ? 0 : 1)
}
if CommandLine.arguments.contains("--uninstall-nvidia-smi") {
    appExit(NvidiaSmiTool.uninstall() ? 0 : 1)
}
if CommandLine.arguments.contains("--enable-login-item") {
    appExit(LoginItem.enable() ? 0 : 1)
}
if CommandLine.arguments.contains("--disable-login-item") {
    LoginItem.disable()
    appExit(0)
}

// Prints the CPU readout the menu would show, so the sysctl parsing can be tested headlessly.
if CommandLine.arguments.contains("--cpu-dump") {
    print(CPUStatus.read().dump())
    appExit(0)
}

// Same, but with a debug.hc_telemetry line supplied on the command line, so the format the kext writes
// can be checked without booting that kext.
if let i = CommandLine.arguments.firstIndex(of: "--cpu-parse"), i + 1 < CommandLine.arguments.count {
    var s = CPUStatus.read()
    CPUStatus.apply(telemetry: CommandLine.arguments[i + 1], to: &s)
    print(s.dump())
    appExit(0)
}

// Checks the alert rules with fixed dates, so the cooldown can be tested without a hot card or a
// notification centre. Exit code 0 means every case matched.
if CommandLine.arguments.contains("--alert-test") {
    let now = Date()
    let tenMinutesAgo = now.addingTimeInterval(-600)
    let oneMinuteAgo = now.addingTimeInterval(-60)
    let cases: [(String, Bool)] = [
        ("86 C, limit 85, never fired",
         TempAlert.shouldFire(temp: 86, threshold: 85, last: .distantPast, now: now)),
        ("85 C, limit 85",
         TempAlert.shouldFire(temp: 85, threshold: 85, last: .distantPast, now: now)),
        ("84 C, limit 85",
         TempAlert.shouldFire(temp: 84, threshold: 85, last: .distantPast, now: now)),
        ("86 C, alert off",
         TempAlert.shouldFire(temp: 86, threshold: 0, last: .distantPast, now: now)),
        ("86 C, fired 10 min ago",
         TempAlert.shouldFire(temp: 86, threshold: 85, last: tenMinutesAgo, now: now)),
        ("86 C, fired 1 min ago",
         TempAlert.shouldFire(temp: 86, threshold: 85, last: oneMinuteAgo, now: now)),
    ]
    for (name, result) in cases { print("\(result ? "fire " : "quiet")  \(name)") }
    let expected = [true, true, false, false, true, false]
    appExit(cases.map { $0.1 } == expected ? 0 : 1)
}

// Whole-machine readout and cleaner scan, so both can be checked from a terminal without opening the menu.
// CUDA readout used to check the row without opening the menu.
if CommandLine.arguments.contains("--cuda-dump") {
    CUDAInfo.refresh()
    Thread.sleep(forTimeInterval: 1.5)
    print("CUDA: \(CUDAInfo.current() ?? "none")")
    for device in CUDAInfo.devices {
        print("GPU \(device.index): \(device.name) | sm_\(device.major)\(device.minor) | \(device.sm) SM | \(device.totalMiB) MiB")
    }
    appExit(0)
}

if CommandLine.arguments.contains("--sys-dump") {
    let s = SystemStats.shared.read()
    print("cpu load: \(Int((s.cpuLoad * 100).rounded())) %")
    print("cpu temp: \(s.cpuTemp.map { "\($0) C" } ?? "n/a")")
    print("memory: \(ByteFormat.size(Int64(s.memUsed))) / \(ByteFormat.size(Int64(s.memTotal)))")
    print("disk: \(ByteFormat.size(s.diskFree)) free of \(ByteFormat.size(s.diskTotal))")
    print("network: \(ByteFormat.rate(s.netDown)) down, \(ByteFormat.rate(s.netUp)) up")
    print("battery: \(s.battery < 0 ? "none" : "\(s.battery) %")\(s.charging ? " (charging)" : "")")
    appExit(0)
}

if CommandLine.arguments.contains("--clean-scan") {
    var total: Int64 = 0
    for group in Cleaner.scanJunk() {
        total += group.bytes
        print("\(group.title): \(ByteFormat.size(group.bytes)) in \(group.items.count) item(s)")
        for item in group.items.prefix(3) { print("    \(ByteFormat.size(item.bytes))  \(item.url.path)") }
    }
    print("total junk: \(ByteFormat.size(total))")
    let threats = Cleaner.scanThreats()
    print("startup items to review: \(threats.count)")
    for threat in threats.prefix(5) { print("    \(threat.title): \(threat.detail)") }
    print("login items: \(Cleaner.userLoginItems().count)")
    appExit(0)
}

// Builds the right-click menu without a run loop, so a broken row or a missing symbol fails here instead of
// the first time the user clicks the item.
if CommandLine.arguments.contains("--menu-dump") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    let options = delegate.buildOptionsMenu()
    print("options menu: \(options.items.count) items")
    print("status item width: \(Int(delegate.statusItem.length)) pt")
    for item in options.items { print("  · \(item.title.isEmpty ? (item.view == nil ? "(separator)" : "(custom row)") : item.title)") }
    appExit(0)
}

// Renders the menu bar item to a PNG so the layout and the colours can be looked at without a menu bar.
if let index = CommandLine.arguments.firstIndex(of: "--bar-png"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)      // what this machine runs
    let delegate = AppDelegate()
    delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    delegate.refresh()
    let image = delegate.menuBarImage()
    /* The bar image is transparent with white ink, which is invisible against a white viewer: composite it
     * over the menu bar grey so the check sees what the status bar shows. */
    let canvas = NSImage(size: image.size, flipped: false) { rect in
        NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
        rect.fill()
        image.draw(in: rect)
        return true
    }
    if let tiff = canvas.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
        print("bar: \(Int(image.size.width))x\(Int(image.size.height)) → \(CommandLine.arguments[index + 1])")
    }
    appExit(0)
}

// Renders the tool window with sample rows, so its layout can be checked without opening the menu.
if let index = CommandLine.arguments.firstIndex(of: "--tools-png"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)
    let rows = [
        ListRow(title: "BraveSoftware", detail: "/Users/me/Library/Caches", trailing: "279.3 MB", checked: true),
        ListRow(title: "DerivedData", detail: "/Users/me/Library/Developer/Xcode", trailing: "104.1 MB", checked: true),
        ListRow(title: "DiagnosticReports", detail: "/Users/me/Library/Logs", trailing: "1.3 MB", checked: false),
    ]
    ToolWindowController.shared.show(rows: rows, title: "System junk",
                                    message: "385 MB · 3 items · uncheck anything you want to keep",
                                    actionTitle: "Clean") { _ in }
    if let window = NSApplication.shared.windows.first, let view = window.contentView {
        window.makeKeyAndOrderFront(nil)
        view.layoutSubtreeIfNeeded()
        view.display()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                print("tools: \(Int(view.bounds.width))x\(Int(view.bounds.height)) → \(CommandLine.arguments[index + 1])")
            }
        }
    }
    appExit(0)
}

// Face self test: --face-test <image>. Loads the models from the bundle, embeds one photo via the
// C interface and prints the result. Checks that the link, ONNX Runtime and the models all work in the app.
if let index = CommandLine.arguments.firstIndex(of: "--face-test"), index + 1 < CommandLine.arguments.count {
    let path = CommandLine.arguments[index + 1]
    guard let image = NSImage(contentsOfFile: path),
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        print("face-test: cannot read \(path)")
        appExit(1)
    }
    let width = cg.width, height = cg.height
    let bitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bitmap) else {
        print("face-test: no bitmap context")
        appExit(1)
    }
    context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let base = context.data?.assumingMemoryBound(to: UInt8.self) else {
        print("face-test: no pixels")
        appExit(1)
    }
    let engine = FaceEngineBox.shared
    guard engine.isReady else {
        print("face-test: engine not ready: \(engine.loadError ?? "unknown")")
        appExit(1)
    }
    let started = Date()
    if let result = engine.embed(base: base, width: width, height: height, stride: width * 4) {
        let vector = "\(result.vector[0]) \(result.vector[1]) \(result.vector[2])"
        print("face-test: face score \(result.score) box \(result.box) first \(vector)")
        print("face-test: \(Int(Date().timeIntervalSince(started) * 1000)) ms for \(width)x\(height)")
        fflush(nil)
        _exit(0)
    }
    print("face-test: no face in \(path)")
    appExit(2)
}

// Headless face scan check: --face-scan-test <seconds> [log path]. Opens the camera, polls the engine
// and writes the nearest score per poll. Never types anything; the app exits when done.
if let index = CommandLine.arguments.firstIndex(of: "--face-scan-test"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let seconds = Double(CommandLine.arguments[index + 1]) ?? 8
    let logPath = index + 2 < CommandLine.arguments.count ? CommandLine.arguments[index + 2] : "/tmp/face-scan-test.log"
    _ = FaceEngineBox.shared
    FaceUnlockController.shared.runScanTest(seconds: seconds, path: logPath)
    RunLoop.main.run()
}

// Shows the real notch window on screen for a few seconds (visual check while another app is frontmost).
if let index = CommandLine.arguments.firstIndex(of: "--notch-live-test"), index + 1 < CommandLine.arguments.count {
    setbuf(stdout, nil)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let seconds = Double(CommandLine.arguments[index + 1]) ?? 4
    Task { @MainActor in
        NotchHUDController.shared.scanning(title: "Approving sudo", detail: "Look at the camera", locked: false)
        try? await Task.sleep(nanoseconds: 500_000_000)
        print("notch-live-test: visible=\(NotchHUDController.shared.isVisible)")
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        NotchHUDController.shared.hideImmediately()
        appExit(0)
    }
    RunLoop.main.run()
}

// Draws the scanner notch HUD in one state to a PNG: --notch-png <scanning|sudo|success|failure|collapsed> <path>
if let index = CommandLine.arguments.firstIndex(of: "--notch-png"), index + 2 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)
    let state = CommandLine.arguments[index + 1]
    let path = CommandLine.arguments[index + 2]
    Task { @MainActor in
        NotchHUDController.shared.setPreview(state)
        appExit(NotchHUDController.shared.renderPreview(to: path) ? 0 : 1)
    }
    RunLoop.main.run()
}



// Draws one dashboard tab into a PNG: --dashboard-png <overview|system|lighting|clean|settings> <path>
if let index = CommandLine.arguments.firstIndex(of: "--dashboard-png"), index + 2 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)
    let path = CommandLine.arguments[index + 2]
    let tab = CommandLine.arguments[index + 1]
    Task { @MainActor in
        appExit(renderDashboard(to: path, tab: tab) ? 0 : 1)
    }
    RunLoop.main.run()      /* the task above needs the main run loop to run at all */
}

// Draws the desktop widget into a PNG, so its layout can be checked without putting it on the desktop.
if let index = CommandLine.arguments.firstIndex(of: "--widget-png"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)
    let path = CommandLine.arguments[index + 1]
    /* An optional "dim" argument renders the faded state the card takes while an app window is in front. */
    let dim = index + 2 < CommandLine.arguments.count && CommandLine.arguments[index + 2] == "dim"
    Task { @MainActor in
        appExit(renderDesktopWidget(to: path, dimmed: dim) ? 0 : 1)
    }
    RunLoop.main.run()      /* the task above needs the main run loop to run at all */
}

// NTFS read-write switch, testable from a terminal without clicking the dashboard.
//   --ntfs-status            list NTFS volumes and the driver state
//   --ntfs-rw   <device>     switch one volume to read-write (helper: /usr/local/sbin/nmntfs)
//   --ntfs-ro   <device>     give the volume back to macOS, read-only (add --force for the busy case)
if CommandLine.arguments.contains("--ntfs-status") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let ntfs = NTFSController.shared
        ntfs.refresh()
        print(ntfs.statusText())
        appExit(ntfs.isInstalled ? 0 : 1)
    }
    RunLoop.main.run()
}

if let index = CommandLine.arguments.firstIndex(of: "--ntfs-rw"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let device = CommandLine.arguments[index + 1]
    Task { @MainActor in
        let ntfs = NTFSController.shared
        ntfs.refresh()
        guard let volume = ntfs.volumes.first(where: { $0.device == device }) else {
            print("no NTFS volume with device \(device)")
            appExit(2)
        }
        ntfs.enable(volume)
        /* The helper works on a background queue; wait for it, then report the mount. */
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            ntfs.refresh()
            if let v = ntfs.volumes.first(where: { $0.device == device }), v.readWrite {
                print("read-write: \(v.rwMountPoint)")
                appExit(0)
            }
        }
        print(ntfs.message ?? "mount did not appear")
        appExit(1)
    }
    RunLoop.main.run()
}

if let index = CommandLine.arguments.firstIndex(of: "--ntfs-ro"), index + 1 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let device = CommandLine.arguments[index + 1]
    Task { @MainActor in
        let ntfs = NTFSController.shared
        ntfs.refresh()
        guard let volume = ntfs.volumes.first(where: { $0.device == device }), volume.readWrite else {
            print("not mounted read-write: \(device)")
            appExit(0)
        }
        let force = CommandLine.arguments.contains("--force")
        ntfs.restore(volume, force: force)
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            ntfs.refresh()
            if let v = ntfs.volumes.first(where: { $0.device == device }), !v.readWrite {
                print("read-only again: \(v.mountPoint)")
                appExit(0)
            }
        }
        print(ntfs.message ?? "unmount did not finish")
        appExit(1)
    }
    RunLoop.main.run()
}

// Lists the HID devices so a missing Mystic Light controller can be diagnosed from a terminal.
if CommandLine.arguments.contains("--lighting-scan") {
    print("MysticLight available: \(MysticLight.shared.isAvailable)")
    for line in MysticLight.registryList() { print(line) }
    appExit(0)
}

// Opens the glass panel once and closes it again, so the window plumbing can be checked without a click.
if CommandLine.arguments.contains("--panel-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        guard let button = delegate.statusItem.button else {
            print("no status button")
            appExit(2)
        }
        /* `--panel-test setup` opens the Setup tab, so the glass card can be looked at without a click. */
        if CommandLine.arguments.contains("setup") { PanelController.shared.initialTab = .settings }
        /* `--panel-test hold` leaves the panel on screen for a few seconds, so one screenshot can hold the
         * panel and the desktop widget together and the two sheets can be measured over the same frame. */
        let hold = CommandLine.arguments.contains("hold")
        /* `--bench` puts one flat grey window over the whole screen, so both sheets can be measured over the
         * same backdrop: the wallpaper differs from point to point, and that alone moves the numbers. */
        if CommandLine.arguments.contains("--bench"), let screen = NSScreen.main {
            let bench = NSWindow(contentRect: screen.frame, styleMask: [.borderless],
                                 backing: .buffered, defer: false)
            bench.backgroundColor = NSColor(calibratedWhite: 0.45, alpha: 1)
            bench.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)))
            bench.isOpaque = true
            bench.orderFrontRegardless()
        }
        PanelController.shared.toggle(relativeTo: button, app: delegate)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            print("panel visible: \(PanelController.shared.isVisible) key: \(PanelController.shared.isKey) appActive: \(NSApp.isActive)")
            if let window = NSApp.windows.first(where: { $0 is GlassPanel }) {
                print("panel frame \(NSStringFromRect(window.frame)) alpha \(window.alphaValue)")
            }
            print("desktop widget shown: \(DesktopWidgetController.shared.isShown)")
            let sheet = NSApp.windows.first { $0 is GlassPanel }?.contentView
            print("panel sheet: \(sheet.map { String(describing: type(of: $0)) } ?? "nil")")
            /* A slider must reach the glass that is already on screen, not the next one. The old numbers are
             * put back so the check leaves the user's settings untouched. */
            if #available(macOS 26.0, *), let glass = sheet as? TunableGlassView {
                let tuning = GlassTuning.shared
                let old = (radius: tuning.radius, panel: tuning.panel, light: tuning.light)
                tuning.radius = 20
                tuning.panel = 0.20
                tuning.light = true
                print("live glass: radius \(Int(glass.cornerRadius))"
                      + " tint \(glass.tintColor == nil ? "none" : "set")"
                      + " appearance \(glass.appearance?.name.rawValue ?? "nil")")
                tuning.radius = old.radius
                tuning.panel = old.panel
                tuning.light = old.light
                print("live glass restored: radius \(Int(glass.cornerRadius))"
                      + " tint \(glass.tintColor == nil ? "none" : "set")"
                      + " appearance \(glass.appearance?.name.rawValue ?? "nil")")
            }
            if hold {
                print("panel held open")
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    PanelController.shared.close()
                    appExit(0)
                }
            } else {
                PanelController.shared.close()
                print("panel closed")
                appExit(0)
            }
        }
    }
    app.run()
}

// Shows the desktop widget for a moment and prints where it landed, so its layer can be checked without
// looking at the desktop.
if CommandLine.arguments.contains("--widget-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = DesktopWidgetController.shared
    /* `--bench` puts one flat grey window behind the card, so its glass can be measured over a known
     * backdrop instead of the wallpaper, which differs from point to point. */
    if CommandLine.arguments.contains("--bench"), let screen = NSScreen.main {
        let bench = NSWindow(contentRect: screen.frame, styleMask: [.borderless],
                             backing: .buffered, defer: false)
        bench.backgroundColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        bench.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)))
        bench.isOpaque = true
        bench.orderFrontRegardless()
    }
    controller.ingest(readSnapshot())
    controller.show()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        guard let panel = NSApp.windows.first(where: { $0 is DesktopWidgetPanel }) else {
            print("no widget panel")
            appExit(2)
        }
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        let screen = panel.screen?.visibleFrame ?? .zero
        print("widget frame \(NSStringFromRect(panel.frame))")
        let wallpaperLevel = Int(CGWindowLevelForKey(.desktopWindow))
        print("level \(panel.level.rawValue) (wallpaper \(wallpaperLevel), desktop icons \(iconLevel))")
        print("screen \(NSStringFromRect(screen))")
        print("visible \(panel.isVisible) key \(panel.isKeyWindow) opaque \(panel.isOpaque) "
              + "dimmed \(DesktopWidgetController.shared.model.dimmed)")
        print("front \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") "
              + "active \(NSWorkspace.shared.runningApplications.first { $0.isActive }?.bundleIdentifier ?? "nil")")
        /* The card is drawn with SwiftUI's glassEffect (no NSGlassEffectView plates any more), so the check
         * looks at the window: on screen, clear, and at the level Apple's own desktop widgets use. */
        print("card size \(Int(panel.frame.width))x\(Int(panel.frame.height))")
        print("card sheet: \(panel.contentView.map { String(describing: type(of: $0)) } ?? "nil")")
        if #available(macOS 26.0, *), let glass = panel.contentView as? TunableGlassView {
            print("card glass: style \(glass.style == .clear ? "clear" : "regular")"
                  + " radius \(Int(glass.cornerRadius))"
                  + " tint \(glass.tintColor == nil ? "none" : "set")"
                  + " appearance \(glass.appearance?.name.rawValue ?? "nil")"
                  + " effective \(glass.effectiveAppearance.name.rawValue)")
        }
        let okay = panel.isVisible && !panel.isOpaque
            && panel.level.rawValue == iconLevel + 2 && panel.level.rawValue > wallpaperLevel
        if CommandLine.arguments.contains("hold") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                controller.close(remember: false)
                appExit(okay ? 0 : 1)
            }
        } else {
            controller.close(remember: false)
            appExit(okay ? 0 : 1)
        }
    }
    app.run()
}

// Smooth scroll / shortcut / input source checks, so the event taps can be verified from a terminal.
//   --scroll-test      posts three wheel notches and checks they are taken over and sent back smoothed
//   --shortcut-test    posts a test key combo and checks the mapping runs and the key is consumed
//   --input-test       switches to another input source and back, and checks the rule matcher
if CommandLine.arguments.contains("--scroll-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let engine = SmoothScrollEngine.shared
        let settings = SmoothScrollSettings.shared
        let saved = settings.enabled
        settings.enabled = true
        engine.start()
        try? await Task.sleep(nanoseconds: 800_000_000)
        print("scroll-test: trusted \(AXIsProcessTrusted()) tap \(engine.tapActive)")
        guard engine.tapActive else {
            print("scroll-test: no event tap (Accessibility not granted to this copy)")
            engine.stop()
            settings.enabled = saved
            appExit(2)
        }
        if let src = CGEventSource(stateID: .privateState) {
            for _ in 0..<3 {
                if let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1,
                                    wheel1: -1, wheel2: 0, wheel3: 0) {
                    ev.post(tap: .cghidEventTap)
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        print("scroll-test: consumed \(engine.consumedScrollEvents) emitted \(engine.emittedScrollEvents)")
        engine.stop()
        settings.enabled = saved
        appExit(engine.consumedScrollEvents > 0 && engine.emittedScrollEvents > 0 ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--shortcut-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let engine = SmoothScrollEngine.shared
        let shortcuts = ShortcutMap.shared
        let settings = SmoothScrollSettings.shared
        let savedMaps = shortcuts.maps
        let savedReverse = settings.reverseHorizontal
        let savedEnabled = settings.enabled
        settings.enabled = true
        let flags: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        shortcuts.maps = [KeyMapping(keyCode: 0, flags: flags.rawValue, action: "scroll.reverse.horizontal")]
        engine.start()
        try? await Task.sleep(nanoseconds: 800_000_000)
        print("shortcut-test: trusted \(AXIsProcessTrusted()) tap \(engine.tapActive)")
        guard engine.tapActive else {
            print("shortcut-test: no event tap (Accessibility not granted to this copy)")
            shortcuts.maps = savedMaps
            engine.stop()
            settings.enabled = savedEnabled
            appExit(2)
        }
        if let src = CGEventSource(stateID: .privateState),
           let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let toggled = settings.reverseHorizontal != savedReverse
        print("shortcut-test: consumed \(engine.consumedKeyEvents) toggled \(toggled)")
        shortcuts.maps = savedMaps
        settings.reverseHorizontal = savedReverse
        settings.enabled = savedEnabled
        engine.stop()
        appExit(engine.consumedKeyEvents > 0 && toggled ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--input-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let m = InputSourceManager.shared
        m.refresh()
        let savedDefault = m.defaultID
        let savedUseDefault = m.useDefault
        let savedRules = m.rules
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            finder.activate(options: .activateIgnoringOtherApps)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        print("input-test: trusted \(AXIsProcessTrusted()) frontmost \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
        print("input-test: sources \(m.sources.map { "\($0.id) [\($0.name)]" }.joined(separator: ", "))")
        let original = m.currentSourceID()
        print("input-test: current \(original)")
        var switched = false
        if let other = m.sources.first(where: { $0.id != original }) {
            let status = m.select(other.id)
            print("input-test: select status \(status) currentID now \(m.currentID) frontmost \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
            for _ in 0..<5 {
                print("input-test: immediate current \(m.currentSourceID())")
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let now = m.currentSourceID()
            print("input-test: select \(other.id) -> current \(now)")
            switched = now == other.id
            m.select(original)
            try? await Task.sleep(nanoseconds: 400_000_000)
            let back = m.currentSourceID()
            print("input-test: restore \(original) -> current \(back)")
            switched = switched && back == original
        } else {
            print("input-test: only one input source enabled; skipping switch")
            switched = true
        }
        m.rules = [InputRule(bundle: "com.test.Dummy", domain: "", source: "com.test.Source")]
        let hit = m.match(bundle: "com.test.Dummy", domain: "")
        print("input-test: rule match -> \(hit ?? "nil")")
        m.rules = savedRules
        m.defaultID = savedDefault
        m.useDefault = savedUseDefault
        appExit(switched && hit == "com.test.Source" ? 0 : 1)
    }
    RunLoop.main.run()
}

if let idx = CommandLine.arguments.firstIndex(of: "--input-hold"), idx + 2 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let id = CommandLine.arguments[idx + 1]
    let seconds = Double(CommandLine.arguments[idx + 2]) ?? 3
    Task { @MainActor in
        let m = InputSourceManager.shared
        m.refresh()
        let original = m.currentSourceID()
        print("input-hold: frontmost \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") current \(original)")
        print("input-hold: select \(m.select(id)) currentID \(m.currentID)")
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        m.select(original)
        print("input-hold: restored \(m.currentSourceID())")
        appExit(0)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--mouse-macro-test") {
    setbuf(stdout, nil)
    print("mouse-macro-test start")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let macros = MouseMacroMap.shared
        let scroll = SmoothScrollSettings.shared
        let savedMacros = macros.macros
        let savedEnabled = scroll.enabled
        macros.setPersistence(false)
        macros.macros = [MouseMacro(button: 2, flags: 0, bundle: "", action: "scroll.toggle")]
        let engine = SmoothScrollEngine.shared
        engine.start()
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard engine.tapActive else {
            print("mouse-macro-test: no tap")
            macros.macros = savedMacros
            scroll.enabled = savedEnabled
            engine.stop()
            appExit(2)
        }
        let loc = CGEvent(source: nil)?.location ?? .zero
        let src = CGEventSource(stateID: .privateState)
        if let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown, mouseCursorPosition: loc, mouseButton: .center) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center) {
            up.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let toggled = scroll.enabled != savedEnabled
        print("mouse-macro-test: toggled=\(toggled) enabled=\(scroll.enabled)")
        // non-matching: post with command modifier (flags differ) -> should NOT toggle
        let saved2 = scroll.enabled
        if let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown, mouseCursorPosition: loc, mouseButton: .center) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center) {
            up.flags = .maskCommand
            up.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let notToggled = scroll.enabled == saved2
        print("mouse-macro-test: non-matching not toggled=\(notToggled)")
        macros.macros = savedMacros
        scroll.enabled = savedEnabled
        engine.stop()
        appExit(toggled && notToggled ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--key-macro-test") {
    setbuf(stdout, nil)
    print("key-macro-test start")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let macros = MouseMacroMap.shared
        let scroll = SmoothScrollSettings.shared
        let savedMacros = macros.macros
        let saved = scroll.enabled
        macros.setPersistence(false)
        macros.macros = []
        let engine = SmoothScrollEngine.shared
        engine.start()
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard engine.tapActive else {
            print("key-macro-test: no tap")
            macros.macros = savedMacros
            scroll.enabled = saved
            engine.stop()
            appExit(2)
        }
        func postKey(_ code: CGKeyCode, _ flags: CGEventFlags) {
            let src = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) {
                    ev.flags = flags
                    ev.post(tap: .cghidEventTap)
                }
                usleep(10_000)
            }
        }
        macros.startRecording(action: "scroll.toggle")
        try? await Task.sleep(nanoseconds: 300_000_000)
        postKey(34, .maskControl)   // G102 side button sends Control+I
        try? await Task.sleep(nanoseconds: 500_000_000)
        let first = macros.macros.first
        let recorded = macros.macros.count == 1 && first?.keyCode == 34
            && first?.flags == CGEventFlags.maskControl.rawValue
        let before = scroll.enabled
        postKey(34, .maskControl)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let ran = scroll.enabled != before
        print("key-macro-test: recorded=\(recorded) count=\(macros.macros.count) key=\(first?.keyCode ?? -1) ran=\(ran) enabled=\(scroll.enabled)")
        macros.macros = savedMacros
        scroll.enabled = saved
        engine.stop()
        appExit(recorded && ran ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--mouse-record-test") {
    setbuf(stdout, nil)
    print("mouse-record-test start")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let macros = MouseMacroMap.shared
        let scroll = SmoothScrollSettings.shared
        let savedMacros = macros.macros
        let savedEnabled = scroll.enabled
        macros.setPersistence(false)
        macros.macros = []
        let engine = SmoothScrollEngine.shared
        engine.start()
        try? await Task.sleep(nanoseconds: 800_000_000)
        print("mouse-record-test: trusted=\(AXIsProcessTrusted()) tapActive=\(engine.tapActive)")
        guard engine.tapActive else {
            print("mouse-record-test: no tap")
            macros.macros = savedMacros
            scroll.enabled = savedEnabled
            engine.stop()
            appExit(2)
        }
        macros.startRecording(action: "scroll.toggle")
        try? await Task.sleep(nanoseconds: 300_000_000)
        let loc = CGEvent(source: nil)?.location ?? .zero
        let src = CGEventSource(stateID: .privateState)
        if let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown, mouseCursorPosition: loc, mouseButton: .center) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center) {
            up.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        let ok = macros.macros.count == 1 && macros.macros.first?.button == 2
        print("mouse-record-test: recorded=\(macros.macros.count) button=\(macros.macros.first?.button ?? -1) ok=\(ok)")
        macros.macros = savedMacros
        scroll.enabled = savedEnabled
        engine.stop()
        appExit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--mouse-trace") {
    setbuf(stdout, nil)
    print("mouse-trace start")
    MouseMacroMap.trace = true
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let macros = MouseMacroMap.shared
        let savedMacros = macros.macros
        macros.setPersistence(false)
        macros.macros = []
        let engine = SmoothScrollEngine.shared
        engine.start()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        print("mouse-trace: tapActive=\(engine.tapActive) trusted=\(AXIsProcessTrusted()) listenAccess=\(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent))")
        macros.startRecording(action: "scroll.toggle")
        print("mouse-trace: recording started; click any mouse button within 20s")
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        print("mouse-trace: done, recorded=\(macros.macros.count)")
        macros.macros = savedMacros
        MouseMacroMap.trace = false
        engine.stop()
        appExit(0)
    }
    RunLoop.main.run()
}

if CommandLine.arguments.contains("--macro-check") {
    setbuf(stdout, nil)
    print("macro-check start")
    MouseMacroMap.trace = true
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let checkIndex = CommandLine.arguments.firstIndex(of: "--macro-check") ?? 0
    let checkSeconds = checkIndex + 1 < CommandLine.arguments.count
        ? (Double(CommandLine.arguments[checkIndex + 1]) ?? 30) : 30
    Task { @MainActor in
        let macros = MouseMacroMap.shared
        let engine = SmoothScrollEngine.shared
        engine.start()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        print("macro-check: tapActive=\(engine.tapActive) trusted=\(AXIsProcessTrusted()) macros=\(macros.macros.count)")
        try? await Task.sleep(nanoseconds: UInt64(checkSeconds * 1_000_000_000))
        print("macro-check: done")
        MouseMacroMap.trace = false
        engine.stop()
        appExit(0)
    }
    RunLoop.main.run()
}

// Safe action check: scroll toggles, scroll.reset, shell action, and window tiling on every screen.
if CommandLine.arguments.contains("--action-test") {
    setbuf(stdout, nil)
    print("action-test start")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print("action-test: \(ok ? "PASS" : "FAIL") \(name)")
            if !ok { failures += 1 }
        }
        let scroll = SmoothScrollSettings.shared
        let orig = (enabled: scroll.enabled, reverseV: scroll.reverseVertical, reverseH: scroll.reverseHorizontal,
                    smoothV: scroll.smoothVertical, smoothH: scroll.smoothHorizontal, trackpad: scroll.smoothTrackpad,
                    allowlist: scroll.allowlistMode, hotkeys: scroll.hotkeysEnabled,
                    minStep: scroll.minStep, gain: scroll.gain, duration: scroll.duration,
                    speed: scroll.speed, smoothness: scroll.smoothness)
        func restoreScroll() {
            scroll.enabled = orig.enabled
            scroll.reverseVertical = orig.reverseV
            scroll.reverseHorizontal = orig.reverseH
            scroll.smoothVertical = orig.smoothV
            scroll.smoothHorizontal = orig.smoothH
            scroll.smoothTrackpad = orig.trackpad
            scroll.allowlistMode = orig.allowlist
            scroll.hotkeysEnabled = orig.hotkeys
            scroll.minStep = orig.minStep
            scroll.gain = orig.gain
            scroll.duration = orig.duration
            scroll.speed = orig.speed
            scroll.smoothness = orig.smoothness
        }
        let toggles: [(String, () -> Bool)] = [
            ("scroll.toggle", { scroll.enabled }),
            ("scroll.reverse.vertical", { scroll.reverseVertical }),
            ("scroll.reverse.horizontal", { scroll.reverseHorizontal }),
            ("scroll.smooth.vertical", { scroll.smoothVertical }),
            ("scroll.smooth.horizontal", { scroll.smoothHorizontal }),
            ("scroll.trackpad", { scroll.smoothTrackpad }),
            ("scroll.hotkeys", { scroll.hotkeysEnabled }),
            ("scroll.allowlist", { scroll.allowlistMode }),
        ]
        for (action, get) in toggles {
            let before = get()
            ActionRunner.run(action)
            let changed = get() != before
            ActionRunner.run(action)
            let back = get() == before
            check("\(action) toggle", changed && back)
        }
        scroll.minStep = 1.7; scroll.gain = 2.2; scroll.duration = 500; scroll.speed = 2; scroll.smoothness = 0.8
        ActionRunner.run("scroll.reset")
        check("scroll.reset defaults", abs(scroll.minStep - 1.0) < 0.001 && abs(scroll.gain - 1.0) < 0.001
              && abs(scroll.duration - 220) < 0.001 && abs(scroll.speed - 1.0) < 0.001 && abs(scroll.smoothness - 0.35) < 0.001)
        restoreScroll()

        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("smc-action-test-\(getpid()).txt")
        try? FileManager.default.removeItem(at: temp)
        ActionRunner.run(ActionCodec.encode("shell", "echo ok > '\(temp.path)'"))
        var shellOK = false
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let text = try? String(contentsOf: temp, encoding: .utf8),
               text.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" { shellOK = true; break }
        }
        check("shell action writes file", shellOK)
        try? FileManager.default.removeItem(at: temp)

        /* Window tiling is checked on a real external app (TextEdit), because AX changes to a process's
         * own window are not reliable. Each screen is tested by moving the window there first. */
        let teBundle = "com.apple.TextEdit"
        let teWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: teBundle).isEmpty
        let teFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("action-test-\(getpid()).txt")
        try? "".write(to: teFile, atomically: true, encoding: .utf8)
        let teURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: teBundle)
            ?? URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let teConfig = NSWorkspace.OpenConfiguration()
        teConfig.activates = true
        NSWorkspace.shared.open([teFile], withApplicationAt: teURL, configuration: teConfig) { _, _ in }
        var textEdit: NSRunningApplication?
        for _ in 0..<80 {
            textEdit = NSRunningApplication.runningApplications(withBundleIdentifier: teBundle).first
            if let te = textEdit {
                if te.isActive, ittWindowRect(pid: te.processIdentifier) != nil,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == te.processIdentifier { break }
                te.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        if let te = textEdit, ittWindowRect(pid: te.processIdentifier) == nil {
            let source = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: 45, keyDown: down) {
                    ev.flags = .maskCommand
                    ev.post(tap: .cghidEventTap)
                }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        if let te = textEdit, NSWorkspace.shared.frontmostApplication?.processIdentifier == te.processIdentifier,
           ittWindowRect(pid: te.processIdentifier) != nil,
           let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first {
            let primaryHeight = primary.frame.height
            func toAX(_ rect: NSRect) -> NSRect {
                NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
            }
            for (index, screen) in NSScreen.screens.enumerated() {
                let vf = toAX(screen.visibleFrame)
                let w = min(520, vf.width - 80)
                let h = min(360, vf.height - 80)
                func checkFrame(_ name: String, _ expected: NSRect) {
                    let f = ittWindowRect(pid: te.processIdentifier) ?? .zero
                    let ok = abs(f.minX - expected.minX) <= 4 && abs(f.minY - expected.minY) <= 4
                        && abs(f.width - expected.width) <= 4 && abs(f.height - expected.height) <= 4
                    check("window.\(name) screen \(index)", ok)
                    if !ok {
                        print("action-test:   frame=\(NSStringFromRect(f)) expected=\(NSStringFromRect(expected))")
                    }
                }
                ittSetWindowRect(pid: te.processIdentifier, NSRect(x: vf.minX + 40, y: vf.minY + 40, width: w, height: h))
                try? await Task.sleep(nanoseconds: 300_000_000)
                ActionRunner.run("window.left")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("left", NSRect(x: vf.minX, y: vf.minY, width: vf.width / 2, height: vf.height))
                ActionRunner.run("window.right")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("right", NSRect(x: vf.midX, y: vf.minY, width: vf.width / 2, height: vf.height))
                ActionRunner.run("window.top")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("top", NSRect(x: vf.minX, y: vf.minY, width: vf.width, height: vf.height / 2))
                ActionRunner.run("window.bottom")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("bottom", NSRect(x: vf.minX, y: vf.midY, width: vf.width, height: vf.height / 2))
                ActionRunner.run("window.maximize")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("maximize", vf)
                ittSetWindowRect(pid: te.processIdentifier, NSRect(x: vf.minX + 40, y: vf.minY + 40, width: w, height: h))
                try? await Task.sleep(nanoseconds: 300_000_000)
                ActionRunner.run("window.center")
                try? await Task.sleep(nanoseconds: 300_000_000)
                checkFrame("center", NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h))
            }
            if !teWasRunning {
                if !te.forceTerminate() { kill(te.processIdentifier, SIGKILL) }
            }
        } else {
            check("window tests skipped: TextEdit window not available", false)
        }
        try? FileManager.default.removeItem(at: teFile)
        restoreScroll()
        print("action-test: \(failures == 0 ? "PASS" : "FAIL") failures=\(failures)")
        appExit(failures == 0 ? 0 : 1)
    }
    RunLoop.main.run()
}

// Real typing test for input source rules: app rule (TextEdit) and domain rule (Safari + local page).
// Posts real key events into the target app and reads the typed text back with Accessibility.
@MainActor private func ittPostKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
    guard let source = CGEventSource(stateID: .hidSystemState) else { return }
    for down in [true, false] {
        if let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) {
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
        usleep(18_000)
    }
}

private func ittAXString(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
    if let text = value as? String { return text }
    if let attributed = value as? NSAttributedString { return attributed.string }
    return nil
}

private func ittAXValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
    return unsafeBitCast(value, to: AXValue.self)
}

private func ittWindowRect(pid: pid_t) -> CGRect? {
    let app = AXUIElementCreateApplication(pid)
    var windowRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
          let windowRef else { return nil }
    let window = unsafeBitCast(windowRef, to: AXUIElement.self)
    var position = CGPoint.zero
    var size = CGSize.zero
    if let value = ittAXValue(window, kAXPositionAttribute as String) { AXValueGetValue(value, .cgPoint, &position) }
    if let value = ittAXValue(window, kAXSizeAttribute as String) { AXValueGetValue(value, .cgSize, &size) }
    return size.width > 80 && size.height > 80 ? CGRect(origin: position, size: size) : nil
}

private func ittSetWindowRect(pid: pid_t, _ frame: CGRect) {
    let app = AXUIElementCreateApplication(pid)
    var windowRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
          let windowRef else { return }
    let window = unsafeBitCast(windowRef, to: AXUIElement.self)
    var position = frame.origin
    var size = frame.size
    if let value = AXValueCreate(.cgPoint, &position) {
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }
    if let value = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
    }
}

@MainActor private func ittClick(_ point: CGPoint) {
    guard let source = CGEventSource(stateID: .hidSystemState) else { return }
    CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(40_000)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(40_000)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

private func ittFocused() -> (role: String, value: String)? {
    let system = AXUIElementCreateSystemWide()
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
          let focused else { return nil }
    let element = unsafeBitCast(focused, to: AXUIElement.self)
    let role = ittAXString(element, kAXRoleAttribute as String) ?? ""
    var text = ittAXString(element, kAXValueAttribute as String)
    if text == nil {
        var children: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success, let children {
            let array = unsafeBitCast(children, to: CFArray.self)
            for index in 0..<min(CFArrayGetCount(array), 8) {
                if let raw = CFArrayGetValueAtIndex(array, index) {
                    let child = unsafeBitCast(raw, to: AXUIElement.self)
                    let childRole = ittAXString(child, kAXRoleAttribute as String) ?? ""
                    if childRole == "AXTextField" || childRole == "AXTextArea",
                       let value = ittAXString(child, kAXValueAttribute as String) {
                        text = value
                        break
                    }
                }
            }
        }
    }
    return (role, text ?? "")
}

@MainActor private func ittWaitFrontmost(_ bundle: String, timeout: TimeInterval) async -> NSRunningApplication? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            if app.isActive { return app }
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
    }
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
}

@MainActor private func ittWaitSource(_ manager: InputSourceManager, _ id: String, timeout: TimeInterval) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if manager.currentSourceID() == id { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return manager.currentSourceID() == id
}

@MainActor private func ittRun() async -> Int32 {
    let m = InputSourceManager.shared
    m.refresh()
    let originalID = m.currentSourceID()
    let target = m.sources.first { $0.id == "com.apple.keylayout.2SetHangul" && $0.id != originalID }
        ?? m.sources.first { $0.id != originalID }
    guard !originalID.isEmpty, let target else {
        print("input-type-test: need two enabled input sources (current=\(originalID))")
        return 2
    }
    print("input-type-test: original=\(originalID) target=\(target.id)")
    let savedRules = m.rules
    let savedDefault = m.defaultID
    let savedUseDefault = m.useDefault
    let textEditBundle = "com.apple.TextEdit"
    let safariBundle = "com.apple.Safari"
    let textEditWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: textEditBundle).isEmpty
    let safariWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: safariBundle).isEmpty
    var failures = 0

    // ---- 1. App rule: TextEdit must switch to the target source, then type "a" -> "ㅁ" (Hangul 2-Set).
    let tempFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("input-type-test-\(getpid()).txt")
    try? "".write(to: tempFile, atomically: true, encoding: .utf8)
    let teURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEditBundle)
        ?? URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    let teConfig = NSWorkspace.OpenConfiguration()
    teConfig.activates = true
    NSWorkspace.shared.open([tempFile], withApplicationAt: teURL, configuration: teConfig) { _, _ in }
    guard let textEdit = await ittWaitFrontmost(textEditBundle, timeout: 8) else {
        print("input-type-test: FAIL TextEdit did not launch")
        return 1
    }
    textEdit.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    /* The opened file may have no window yet (restored state or a slow launch): create one and click
     * inside it so the text view is the focused element. */
    if ittWindowRect(pid: textEdit.processIdentifier) == nil {
        ittPostKey(45, flags: .maskCommand)   // ⌘N new document
        try? await Task.sleep(nanoseconds: 900_000_000)
    }
    if let rect = ittWindowRect(pid: textEdit.processIdentifier) {
        ittClick(CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.42))
        try? await Task.sleep(nanoseconds: 500_000_000)
    }
    m.useDefault = false
    m.rules = [InputRule(bundle: textEditBundle, domain: "", source: target.id)]
    m.apply()
    let appSwitched = await ittWaitSource(m, target.id, timeout: 4)
    print("input-type-test: app rule switch -> \(appSwitched) current=\(m.currentSourceID())")
    let focusBefore = ittFocused()
    print("input-type-test: TextEdit focused role=\(focusBefore?.role ?? "nil") value=\(focusBefore?.value ?? "nil")")
    ittPostKey(0)   // a
    try? await Task.sleep(nanoseconds: 600_000_000)
    let typedApp = ittFocused()?.value ?? ""
    print("input-type-test: app typed value=\(typedApp.debugDescription)")
    let appOK = appSwitched && typedApp.contains("ㅁ")
    if !appOK { failures += 1; print("input-type-test: FAIL app rule typing") }

    // Switch the app rule back to ABC and type "b" -> must be Latin b.
    m.rules = [InputRule(bundle: textEditBundle, domain: "", source: originalID)]
    m.apply()
    let backToOriginal = await ittWaitSource(m, originalID, timeout: 4)
    ittPostKey(11)  // b
    try? await Task.sleep(nanoseconds: 500_000_000)
    let typedApp2 = ittFocused()?.value ?? ""
    print("input-type-test: app restore switch=\(backToOriginal) typed=\(typedApp2.debugDescription)")
    if !backToOriginal || !typedApp2.hasSuffix("b") { failures += 1; print("input-type-test: FAIL app rule restore typing") }

    if !textEditWasRunning {
        if !textEdit.forceTerminate() { kill(textEdit.processIdentifier, SIGKILL) }
    }
    try? FileManager.default.removeItem(at: tempFile)
    try? await Task.sleep(nanoseconds: 500_000_000)

    // ---- 2. Domain rule: Safari + local HTTP page. App rule says ABC, domain rule says target.
    let siteDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("input-type-site-\(getpid())")
    try? FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
    let html = """
    <html><body style="margin:40px">
    <input id="t" autofocus style="font-size:28px;width:600px;padding:10px">
    <script>window.onload=function(){document.getElementById('t').focus();}</script>
    </body></html>
    """
    try? html.write(to: siteDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    let port = 18765 + Int(getpid() % 500)
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    server.arguments = ["python3", "-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", siteDir.path]
    server.standardOutput = FileHandle.nullDevice
    server.standardError = FileHandle.nullDevice
    try? server.run()
    try? await Task.sleep(nanoseconds: 800_000_000)
    let page = URL(string: "http://localhost:\(port)/index.html")!
    let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: safariBundle)
        ?? URL(fileURLWithPath: "/Applications/Safari.app")
    let sfConfig = NSWorkspace.OpenConfiguration()
    sfConfig.activates = true
    NSWorkspace.shared.open([page], withApplicationAt: safariURL, configuration: sfConfig) { _, _ in }
    guard let safari = await ittWaitFrontmost(safariBundle, timeout: 10) else {
        print("input-type-test: FAIL Safari did not launch")
        server.terminate(); try? FileManager.default.removeItem(at: siteDir)
        m.rules = savedRules; m.defaultID = savedDefault; m.useDefault = savedUseDefault
        return 1
    }
    safari.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    var detected = ""
    for _ in 0..<40 {
        try? await Task.sleep(nanoseconds: 250_000_000)
        detected = BrowserDomain.domain(pid: safari.processIdentifier, bundle: safariBundle)
        if !detected.isEmpty { break }
    }
    print("input-type-test: Safari domain detected=\(detected.debugDescription)")
    /* App rule for Safari is ABC; the domain rule must win for localhost. */
    m.rules = [
        InputRule(bundle: safariBundle, domain: "", source: originalID),
        InputRule(bundle: safariBundle, domain: "localhost", source: target.id),
    ]
    m.apply()
    let domainSwitched = await ittWaitSource(m, target.id, timeout: 7)
    print("input-type-test: domain rule switch -> \(domainSwitched) current=\(m.currentSourceID())")
    let sfFocus = ittFocused()
    print("input-type-test: Safari focused role=\(sfFocus?.role ?? "nil") value=\(sfFocus?.value ?? "nil")")
    ittPostKey(0)   // a -> ㅁ
    try? await Task.sleep(nanoseconds: 600_000_000)
    let typedWeb = ittFocused()?.value ?? ""
    print("input-type-test: domain typed value=\(typedWeb.debugDescription)")
    if !(domainSwitched && typedWeb.contains("ㅁ")) { failures += 1; print("input-type-test: FAIL domain rule typing") }

    // Remove the domain override: Safari must fall back to the app rule (ABC) and type "b".
    m.rules = [InputRule(bundle: safariBundle, domain: "", source: originalID)]
    m.apply()
    let domainBack = await ittWaitSource(m, originalID, timeout: 7)
    ittPostKey(11)  // b
    try? await Task.sleep(nanoseconds: 500_000_000)
    let typedWeb2 = ittFocused()?.value ?? ""
    print("input-type-test: domain restore switch=\(domainBack) typed=\(typedWeb2.debugDescription)")
    if !domainBack || !typedWeb2.hasSuffix("b") { failures += 1; print("input-type-test: FAIL domain restore typing") }

    if !safariWasRunning {
        if !safari.forceTerminate() { kill(safari.processIdentifier, SIGKILL) }
    }
    server.terminate()
    try? FileManager.default.removeItem(at: siteDir)
    m.rules = savedRules
    m.defaultID = savedDefault
    m.useDefault = savedUseDefault
    m.requestSelect(originalID)
    _ = await ittWaitSource(m, originalID, timeout: 2)
    print("input-type-test: \(failures == 0 ? "PASS" : "FAIL") final current=\(m.currentSourceID())")
    return failures == 0 ? 0 : 1
}

if CommandLine.arguments.contains("--input-type-test") {
    setbuf(stdout, nil)
    print("input-type-test start")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let code = await ittRun()
        appExit(code)
    }
    RunLoop.main.run()
}


guard InstanceLock.claim() else {
    appExit(0)             // another copy is already in the menu bar
}

runApp()
