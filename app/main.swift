// Entry point. Kept in main.swift because top-level code is only allowed there when the app is built
// from several files.
//
// Two hidden arguments make the login item testable without clicking through the menu:
//   SMCNvidiaGPUStatus --enable-login-item   → installs the LaunchAgent, exit code 0 on success
//   SMCNvidiaGPUStatus --disable-login-item  → removes it

import AppKit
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

// Whole-machine readout and cleaner scan, so both can be checked from a terminal without opening the menu.
if CommandLine.arguments.contains("--sys-dump") {
    let s = SystemStats.shared.read()
    print("cpu load: \(Int((s.cpuLoad * 100).rounded())) %")
    print("cpu temp: \(s.cpuTemp.map { "\($0) C" } ?? "n/a")")
    print("memory: \(ByteFormat.size(Int64(s.memUsed))) / \(ByteFormat.size(Int64(s.memTotal)))")
    print("disk: \(ByteFormat.size(s.diskFree)) free of \(ByteFormat.size(s.diskTotal))")
    print("network: \(ByteFormat.rate(s.netDown)) down, \(ByteFormat.rate(s.netUp)) up")
    print("battery: \(s.battery < 0 ? "none" : "\(s.battery) %")\(s.charging ? " (charging)" : "")")
    exit(0)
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
    exit(0)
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
    exit(0)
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
    exit(0)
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
    exit(0)
}

// Draws one dashboard tab into a PNG: --dashboard-png <overview|system|lighting|clean|settings> <path>
if let index = CommandLine.arguments.firstIndex(of: "--dashboard-png"), index + 2 < CommandLine.arguments.count {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: .darkAqua)
    let path = CommandLine.arguments[index + 2]
    let tab = CommandLine.arguments[index + 1]
    Task { @MainActor in
        exit(renderDashboard(to: path, tab: tab) ? 0 : 1)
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
        exit(renderDesktopWidget(to: path, dimmed: dim) ? 0 : 1)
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
        exit(ntfs.isInstalled ? 0 : 1)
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
            exit(2)
        }
        ntfs.enable(volume)
        /* The helper works on a background queue; wait for it, then report the mount. */
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            ntfs.refresh()
            if let v = ntfs.volumes.first(where: { $0.device == device }), v.readWrite {
                print("read-write: \(v.rwMountPoint)")
                exit(0)
            }
        }
        print(ntfs.message ?? "mount did not appear")
        exit(1)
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
            exit(0)
        }
        let force = CommandLine.arguments.contains("--force")
        ntfs.restore(volume, force: force)
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            ntfs.refresh()
            if let v = ntfs.volumes.first(where: { $0.device == device }), !v.readWrite {
                print("read-only again: \(v.mountPoint)")
                exit(0)
            }
        }
        print(ntfs.message ?? "unmount did not finish")
        exit(1)
    }
    RunLoop.main.run()
}

// Lists the HID devices so a missing Mystic Light controller can be diagnosed from a terminal.
if CommandLine.arguments.contains("--lighting-scan") {
    print("MysticLight available: \(MysticLight.shared.isAvailable)")
    for line in MysticLight.registryList() { print(line) }
    exit(0)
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
            exit(2)
        }
        PanelController.shared.toggle(relativeTo: button, app: delegate)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            print("panel visible: \(PanelController.shared.isVisible) key: \(PanelController.shared.isKey) appActive: \(NSApp.isActive)")
            print("desktop widget shown: \(DesktopWidgetController.shared.isShown)")
            PanelController.shared.close()
            print("panel closed")
            exit(0)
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
    controller.ingest(readSnapshot())
    controller.show()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        guard let panel = NSApp.windows.first(where: { $0 is DesktopWidgetPanel }) else {
            print("no widget panel")
            exit(2)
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
        var plates = 0
        func walk(_ view: NSView) {
            if #available(macOS 26.0, *), view is NSGlassEffectView { plates += 1 }
            view.subviews.forEach(walk)
        }
        if let content = panel.contentView { walk(content) }
        print("glass plates \(plates)")
        /* Apple's own desktop widgets sit two levels above Finder's icon window; the same level is what makes
         * the card clickable, so it is part of the check. */
        let okay = panel.isVisible && !panel.isOpaque && plates > 0
            && panel.level.rawValue == iconLevel + 2 && panel.level.rawValue > wallpaperLevel
        controller.close(remember: false)
        exit(okay ? 0 : 1)
    }
    app.run()
}

guard InstanceLock.claim() else {
    exit(0)             // another copy is already in the menu bar
}

runApp()
