// NTFS.swift — read-write NTFS on demand, inside this app.
//
// macOS mounts NTFS read-only (its own driver has no write code since Ventura). The write path here is the
// open-source ntfs-3g driver running on fuse-t, both installed outside the app:
//   /usr/local/bin/ntfs-3g          the driver (built from tuxera/ntfs-3g 2026.9.28)
//   /usr/local/lib/libfuse-t.dylib  the user-space FUSE layer
//   /usr/local/sbin/nmntfs          a small root helper with a NOPASSWD sudoers rule
//
// One switch per volume: pressing it unmounts the read-only view, mounts the volume read-write through the
// helper, and starts a five-minute idle timer. Any file event on the mount resets the timer; when it runs out
// the volume goes back to read-only on its own, so a forgotten switch cannot leave Windows data writable.
// No kernel extension and no Apple certificate is involved.

import AppKit
import CoreServices
import SwiftUI

// ---------------------------------------------------------------- volumes

struct NTFSVolume: Identifiable {
    let device: String          // /dev/disk0s5
    var name: String
    var sizeBytes: Int64
    var mountPoint: String      // where macOS has it now ("" when not mounted)
    var readWrite: Bool         // mounted by our helper
    var rwMountPoint: String    // where the helper put it

    var id: String { device }

    var sizeText: String {
        sizeBytes > 0 ? ByteFormat.size(sizeBytes) : ""
    }
}

enum NTFSDriver {
    static let helper = "/usr/local/sbin/nmntfs"
    static let binary = "/usr/local/bin/ntfs-3g"
    static let fuse = "/usr/local/lib/libfuse-t.dylib"

    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: helper)
            && FileManager.default.isExecutableFile(atPath: binary)
            && FileManager.default.fileExists(atPath: fuse)
    }

    static var installHint: String {
        L("需要安装 ntfs-3g + fuse-t（/usr/local/bin/ntfs-3g、/usr/local/sbin/nmntfs）",
          "需要安裝 ntfs-3g + fuse-t（/usr/local/bin/ntfs-3g、/usr/local/sbin/nmntfs）",
          "Install ntfs-3g + fuse-t first (/usr/local/bin/ntfs-3g and /usr/local/sbin/nmntfs)")
    }
}

// ---------------------------------------------------------------- controller

final class NTFSController: ObservableObject {
    static let shared = NTFSController()

    /// Default: five minutes without a single file event, then the volume returns to read-only.
    static let defaultIdle: Int = 300
    /// The app writes this file while it runs; the launchd watchdog unmounts when it stops.
    static let heartbeatPath = "/tmp/nmntfs-heartbeat"
    private static let idleKey = "ntfsIdleSeconds"
    private static let warnKey = "ntfsShownWarning"

    @Published private(set) var volumes: [NTFSVolume] = []
    @Published private(set) var busy: String?               // device currently being switched
    @Published private(set) var message: String?
    @Published private(set) var idleLeft: [String: Int] = [:]   // device → seconds left
    /// Seconds without file activity before read-write switches itself off. 0 means "until I turn it off".
    @Published var idleSeconds: Int = NTFSController.storedIdle {
        didSet { UserDefaults.standard.set(idleSeconds, forKey: NTFSController.idleKey) }
    }

    static var storedIdle: Int {
        let saved = UserDefaults.standard.object(forKey: idleKey) as? Int
        return saved ?? defaultIdle
    }

    private var timer: Timer?
    private var stream: FSEventStreamRef?
    private var watched: String?

    var isInstalled: Bool { NTFSDriver.isInstalled }

    /// Runs the root helper. The sudoers rule makes it password-free, so the idle timer can switch off too.
    @discardableResult
    private func help(_ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", NTFSDriver.helper] + args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // ---- listing

    func refresh() {
        guard isInstalled else {
            volumes = []
            return
        }
        var active: [String: String] = [:]      // device → mountpoint
        let status = help(["status"]).output
        for line in status.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { active[String(parts[0])] = String(parts[1]) }
        }

        var found: [NTFSVolume] = []
        for device in Self.partitions() {
            guard let info = Self.info(device), info["FilesystemType"] as? String == "ntfs" else { continue }
            let mount = (info["MountPoint"] as? String) ?? ""
            let rw = active["/dev/" + device] ?? ""
            found.append(NTFSVolume(device: "/dev/" + device,
                                    name: (info["VolumeName"] as? String) ?? device,
                                    sizeBytes: (info["Size"] as? Int64) ?? 0,
                                    mountPoint: mount,
                                    readWrite: !rw.isEmpty,
                                    rwMountPoint: rw))
        }
        volumes = found
        // Keep the idle countdown only for volumes that are still read-write.
        idleLeft = idleLeft.filter { device, _ in found.contains { $0.device == device && $0.readWrite } }
    }

    private static func partitions() -> [String] {
        var out = ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["list", "-plist"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
        out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let data = out.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let disks = plist["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }
        var devices: [String] = []
        for disk in disks {
            for part in (disk["Partitions"] as? [[String: Any]]) ?? [] {
                if let id = part["DeviceIdentifier"] as? String { devices.append(id) }
            }
        }
        return devices
    }

    private static func info(_ device: String) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", device]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        guard let plist = try? PropertyListSerialization.propertyList(
                from: pipe.fileHandleForReading.readDataToEndOfFile(), format: nil) as? [String: Any] else { return nil }
        return plist
    }

    // ---- switch

    /// The button is an explicit choice, so it may force a busy volume off.
    func toggle(_ volume: NTFSVolume) {
        volume.readWrite ? restore(volume, force: true) : enable(volume)
    }

    func enable(_ volume: NTFSVolume) {
        guard busy == nil else { return }
        guard confirmRisk() else { return }
        busy = volume.device
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = self.help(["mount", volume.device])
            DispatchQueue.main.async {
                self.busy = nil
                if result.status == 0 {
                    let mount = result.output.split(separator: "\n").last.map(String.init)?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    self.message = L("已开启读写：\(volume.name)", "已開啟讀寫：\(volume.name)",
                                     "Read-write on: \(volume.name)")
                    self.startIdle(device: volume.device, path: mount)
                } else {
                    self.message = L("开启失败：", "開啟失敗：", "Could not switch on: ")
                        + result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.refresh()
            }
        }
    }

    /// - Parameter force: only an explicit switch-off (button or quit) may pull a volume from under an open
    ///   file. The idle timer passes false and keeps waiting instead.
    func restore(_ volume: NTFSVolume, force: Bool = false) {
        guard busy == nil else { return }
        busy = volume.device
        stopIdle(device: volume.device)
        let mount = volume.rwMountPoint
        let args = force ? ["unmount", mount, "force"] : ["unmount", mount]
        DispatchQueue.global(qos: .userInitiated).async {
            var result = mount.isEmpty ? (status: 0, output: "") : self.help(args)
            if result.status != 0 {
                // A busy volume is the common case: a file is still open. Give it a second chance before
                // telling the user, because a failed unmount means the volume is still writable.
                Thread.sleep(forTimeInterval: 1.5)
                result = self.help(args)
            }
            DispatchQueue.main.async {
                self.busy = nil
                if result.status == 0 {
                    self.message = L("已恢复只读：\(volume.name)", "已恢復唯讀：\(volume.name)",
                                     "Back to read-only: \(volume.name)")
                    self.refresh()
                } else {
                    let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                        .components(separatedBy: "\n").dropFirst().first ?? ""
                    self.message = L("还有文件打开，所以保持读写状态（\(detail)）。30 秒后再试，不会强制卸载。",
                                     "還有檔案打開，所以保持讀寫狀態（\(detail)）。30 秒後再試，不會強制卸載。",
                                     "Files are still open, so it stays read-write (\(detail)). Trying again in 30 s; it will not force an unmount.")
                    // Keep the volume tracked and retry on its own, so a forgotten switch cannot stay writable.
                    self.idleLeft[volume.device] = 30
                    self.startRetry(device: volume.device, path: mount)
                }
            }
        }
    }

    /// Timer that keeps ticking for a failed switch-off even when no file event arrives.
    private func startRetry(device: String, path: String) {
        watch(path)
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.tick()
            }
            if let timer { RunLoop.main.add(timer, forMode: .common) }
        }
    }

    /// Quitting: no mount may stay read-write because the app is gone.
    func restoreAll() {
        for volume in volumes where volume.readWrite {
            stopIdle(device: volume.device)
            if !volume.rwMountPoint.isEmpty { help(["unmount", volume.rwMountPoint, "force"]) }
        }
    }

    /// At launch: a mount left read-write by a crash or a killed app is handed back to macOS.
    func restoreStale() {
        refresh()
        for volume in volumes where volume.readWrite {
            message = L("发现上次遗留的读写挂载，已恢复只读：\(volume.name)",
                        "發現上次遺留的讀寫掛載，已恢復唯讀：\(volume.name)",
                        "A read-write mount from the last run was switched back to read-only: \(volume.name)")
            restore(volume)
        }
    }

    // ---- idle timer

    /// Writing to NTFS has a risk, so the first switch-on explains it once.
    private func confirmRisk() -> Bool {
        if UserDefaults.standard.bool(forKey: Self.warnKey) { return true }
        // The terminal flags need an answer, not a dialog that waits for a click.
        if CommandLine.arguments.contains("--ntfs-rw") { return true }
        let alert = NSAlert()
        alert.messageText = L("开启 NTFS 读写", "開啟 NTFS 讀寫", "Turn on NTFS read-write")
        alert.informativeText = L("现在可以写入这个 Windows 分区。如果此时断电、拔线或强制关机，Windows 上的文件可能损坏。读写会在没有文件操作后自动关闭。",
                                  "現在可以寫入這個 Windows 分割區。如果此時斷電、拔線或強制關機，Windows 上的檔案可能損壞。讀寫會在沒有檔案操作後自動關閉。",
                                  "The Windows volume becomes writable. A power loss, unplug or forced restart at this moment can damage files on it. Read-write switches itself off when the volume is idle.")
        alert.addButton(withTitle: L("开启", "開啟", "Turn on"))
        alert.addButton(withTitle: L("取消", "取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(true, forKey: Self.warnKey)
        return true
    }

    /// Tells the launchd watchdog that the app is alive.
    private func beat() {
        let now = String(Int(Date().timeIntervalSince1970))
        try? now.write(toFile: Self.heartbeatPath, atomically: true, encoding: .utf8)
    }

    private func startIdle(device: String, path: String) {
        idleLeft[device] = idleSeconds > 0 ? idleSeconds : 0
        beat()
        watch(path)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func stopIdle(device: String) {
        idleLeft[device] = nil
        if idleLeft.isEmpty {
            timer?.invalidate()
            timer = nil
            unwatch()
        }
    }

    private func tick() {
        if !idleLeft.isEmpty { beat() }
        for (device, left) in idleLeft where left > 0 {
            let next = left - 1
            if next <= 0 {
                guard let volume = volumes.first(where: { $0.device == device }) else {
                    idleLeft[device] = nil
                    continue
                }
                idleLeft[device] = nil
                message = L("无操作已达到设定时间，已自动恢复只读", "無操作已達到設定時間，已自動恢復唯讀",
                            "Idle for the chosen time, back to read-only")
                restore(volume)
            } else {
                idleLeft[device] = next
            }
        }
    }

    /// Any write, rename or delete on the mount resets the countdown.
    private func watch(_ path: String) {
        guard !path.isEmpty, watched != path else { return }
        unwatch()
        watched = path
        var context = FSEventStreamContext(version: 0,
                                           info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let controller = Unmanaged<NTFSController>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { controller.touch() }
        }
        stream = FSEventStreamCreate(nil, callback, &context, [path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer
                                                              | kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }

    private func unwatch() {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
        stream = nil
        watched = nil
    }

    private func touch() {
        beat()
        guard idleSeconds > 0 else { return }
        for device in idleLeft.keys { idleLeft[device] = idleSeconds }
    }

    // ---- text for the CLI and the tab

    func statusText() -> String {
        var lines = [
            "driver installed: \(isInstalled ? "yes" : "no")",
            "helper: \(NTFSDriver.helper)",
            "volumes: \(volumes.count)"
        ]
        for v in volumes {
            let state = v.readWrite
                ? "read-write at \(v.rwMountPoint) (\(idleLeft[v.device].map { "auto-off in \($0)s" } ?? "auto-off pending"))"
                : (v.mountPoint.isEmpty ? "not mounted" : "read-only at \(v.mountPoint)")
            lines.append("  \(v.device) \(v.name) \(v.sizeText) - \(state)")
        }
        return lines.joined(separator: "\n")
    }
}

// ---------------------------------------------------------------- tab

struct NTFSTab: View {
    @ObservedObject private var ntfs = NTFSController.shared

    struct IdleChoice { let value: Int; let label: String }
    static let idleChoices: [IdleChoice] = [
        IdleChoice(value: 60, label: "1 min"),
        IdleChoice(value: 300, label: "5 min"),
        IdleChoice(value: 900, label: "15 min"),
        IdleChoice(value: 0, label: L("直到我关闭", "直到我關閉", "until off"))
    ]

    var body: some View {
        VStack(spacing: 10) {
            Card("NTFS") {
                if !ntfs.isInstalled {
                    Text(NTFSDriver.installHint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if ntfs.volumes.isEmpty && ntfs.isInstalled {
                    Text(L("没有找到 NTFS 分区", "沒有找到 NTFS 分割區", "No NTFS volume found"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                ForEach(ntfs.volumes) { volume in
                    row(volume)
                }
                HStack(spacing: 4) {
                    Text(L("空闲多久后自动关闭", "閒置多久後自動關閉", "Switch off when idle for"))
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    ForEach(Self.idleChoices, id: \.value) { choice in
                        Button {
                            ntfs.idleSeconds = choice.value
                        } label: {
                            Text(choice.label)
                                .font(.system(size: 10, weight: ntfs.idleSeconds == choice.value ? .semibold : .regular))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(Color.primary.opacity(ntfs.idleSeconds == choice.value ? 0.14 : 0.05)))
                                .foregroundStyle(ntfs.idleSeconds == choice.value ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(L("如果断电、拔线或强制关机时正在写入，Windows 上的文件可能损坏。",
                       "如果斷電、拔線或強制關機時正在寫入，Windows 上的檔案可能損壞。",
                       "A power loss or forced restart while writing can damage files on the Windows volume."))
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            /* What the page could not say with one line of state, and the two rules worth knowing before a
             * Windows volume is mounted read-write from macOS. */
            Card(L("状态", "狀態", "Status")) {
                HStack(spacing: 8) {
                    Image(systemName: ntfs.isInstalled ? "checkmark.seal" : "xmark.seal")
                        .font(.system(size: 11)).frame(width: 16)
                        .foregroundStyle(ntfs.isInstalled ? Color.green : Color.red)
                    Text(L("驱动", "驅動", "Driver")).font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(ntfs.isInstalled ? L("已安装", "已安裝", "installed")
                                          : L("未安装", "未安裝", "not installed"))
                        .font(.system(size: 12, weight: .medium))
                }
                .frame(height: 22)
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 11)).frame(width: 16).foregroundStyle(.tertiary)
                    Text(L("找到的分区", "找到的分割區", "Volumes found"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text("\(ntfs.volumes.count)")
                        .font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
                .frame(height: 22)
                HStack(spacing: 8) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.system(size: 11)).frame(width: 16).foregroundStyle(.tertiary)
                    Text(L("自动关闭", "自動關閉", "Auto switch-off"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(Self.idleChoices.first { $0.value == ntfs.idleSeconds }?.label
                         ?? L("自定义", "自訂", "custom"))
                        .font(.system(size: 12, weight: .medium))
                }
                .frame(height: 22)
            }

            Card(L("说明", "說明", "How it works")) {
                Text(L("1. 点“开启读写”，助手会把分区以读写方式重新挂载。\n2. 写完记得点“关闭读写”，或用下面的空闲时间自动关闭。\n3. 关机前先关闭读写，Windows 才不会看到脏分区。",
                       "1. 點「開啟讀寫」，助手會把分割區以讀寫方式重新掛載。\n2. 寫完記得點「關閉讀寫」，或用下面的閒置時間自動關閉。\n3. 關機前先關閉讀寫，Windows 才不會看到髒分割區。",
                       "1. Press Read-write; the helper remounts the volume read-write.\n2. Press Read-only when you are done, or let the idle timer do it.\n3. Switch back before you shut down, so Windows never sees a dirty volume."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }

            if let message = ntfs.message {
                Text(message).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { ntfs.refresh() }
    }

    private func row(_ volume: NTFSVolume) -> some View {
        HStack(spacing: 8) {
            Image(systemName: volume.readWrite ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                .font(.system(size: 11))
                .frame(width: 16)
                .foregroundStyle(volume.readWrite ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                /* An unlabelled NTFS partition reports an empty name, which left the whole title line blank
                 * and pushed the device line down. Fall back to the device, then to a plain label. */
                Text(volume.name.isEmpty
                     ? L("NTFS 分区", "NTFS 分割區", "NTFS volume")
                     : volume.name)
                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(subtitle(volume)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                ntfs.toggle(volume)
            } label: {
                Text(volume.readWrite
                     ? L("关闭读写", "關閉讀寫", "Read-only")
                     : L("开启读写", "開啟讀寫", "Read-write"))
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill((volume.readWrite ? Color.accentColor : Color.primary)
                        .opacity(volume.readWrite ? 0.18 : 0.08)))
            }
            .buttonStyle(.plain)
            .disabled(ntfs.busy != nil)
        }
    }

    private func subtitle(_ volume: NTFSVolume) -> String {
        var parts = [volume.device, volume.sizeText].filter { !$0.isEmpty }
        if volume.readWrite {
            if ntfs.idleLeft[volume.device] == 0 {
                parts.append(L("读写中 · 不会自动关闭", "讀寫中 · 不會自動關閉", "read-write · stays on"))
            } else if let left = ntfs.idleLeft[volume.device] {
                parts.append(L("读写中 · \(left / 60):\(String(format: "%02d", left % 60)) 后只读",
                               "讀寫中 · \(left / 60):\(String(format: "%02d", left % 60)) 後唯讀",
                               "read-write · read-only in \(left / 60):\(String(format: "%02d", left % 60))"))
            } else {
                parts.append(L("读写中", "讀寫中", "read-write"))
            }
        } else {
            parts.append(volume.mountPoint.isEmpty ? L("未挂载", "未掛載", "not mounted")
                                                   : L("只读", "唯讀", "read-only"))
        }
        return parts.joined(separator: " · ")
    }
}
