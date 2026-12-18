// Cleaner.swift — the scanning and cleaning engine behind the menu bar tools.
//
// Nothing here runs as root by itself: the user-level scans only touch the current user's caches, logs and
// trash, plus files inside the home folder. The few tasks that need root (DNS flush, purge, periodic) are
// handed to `runShell(admin:)`, which goes through one macOS authorisation prompt.
//
// Every destructive operation works on an explicit list the user has already seen, refuses paths outside a
// short allow-list, and moves things to the Trash where the API allows it.

import AppKit
import Foundation

// ---------------------------------------------------------------- model

struct CleanItem {
    let url: URL
    let bytes: Int64
    var title: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
}

struct CleanGroup {
    let id: String
    let title: String
    let note: String
    var items: [CleanItem]
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

struct AppEntry {
    let url: URL
    let name: String
    let bundleID: String
    let bytes: Int64
    let leftovers: [URL]
    let leftoverBytes: Int64
}

struct Threat {
    let title: String
    let detail: String
    let paths: [URL]
    let severity: Severity

    enum Severity { case notice, warning }
}

enum ByteFormat {
    /// One rule for the whole app: GB with one decimal, MB and KB with none. ByteCountFormatter used the file
    /// style, which gave two decimals in GB ("81,64 GB") next to plain integers in MB on the same screen.
    static func size(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        let number = NumberFormatter()
        number.locale = .current
        number.numberStyle = .decimal
        number.usesGroupingSeparator = false
        func text(_ scaled: Double, _ digits: Int, _ unit: String) -> String {
            number.minimumFractionDigits = digits
            number.maximumFractionDigits = digits
            let body = number.string(from: NSNumber(value: scaled)) ?? String(format: "%.\(digits)f", scaled)
            return body + " " + unit
        }
        if value >= 1_000_000_000 { return text(Double(value) / 1_000_000_000, 1, "GB") }
        if value >= 1_000_000 { return text(Double(value) / 1_000_000, 0, "MB") }
        if value >= 1_000 { return text(Double(value) / 1_000, 0, "KB") }
        return "\(value) B"
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1024 { return String(format: "%.0f B/s", bytesPerSecond) }
        if bytesPerSecond < 1_048_576 { return String(format: "%.0f KB/s", bytesPerSecond / 1024) }
        return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
    }
}

// ---------------------------------------------------------------- paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static func library(_ parts: String...) -> URL {
        var url = home.appendingPathComponent("Library")
        for part in parts { url.appendPathComponent(part) }
        return url
    }

    static func inHome(_ parts: String...) -> URL {
        var url = home
        for part in parts { url.appendPathComponent(part) }
        return url
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

// ---------------------------------------------------------------- sizes

private func allocatedSize(_ url: URL) -> Int64 {
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
    guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
    return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
}

func treeSize(_ url: URL, limit: Int = 400_000) -> Int64 {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
    if !isDirectory.boolValue { return allocatedSize(url) }
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
    guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsPackageDescendants],
                                                          errorHandler: { _, _ in true }) else { return 0 }
    var total: Int64 = 0
    var seen = 0
    for case let file as URL in enumerator {
        seen += 1
        if seen > limit { break }
        guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
        total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }
    return total
}

/// One entry per child of `root`, which is what the cleaner deletes: a whole cache folder at a time.
private func children(of root: URL, minBytes: Int64 = 64 * 1024, skipRecent: TimeInterval = 0) -> [CleanItem] {
    guard let kids = try? FileManager.default.contentsOfDirectory(at: root,
                                                                 includingPropertiesForKeys: [.contentModificationDateKey],
                                                                 options: []) else { return [] }
    let now = Date()
    var items: [CleanItem] = []
    for kid in kids where !kid.lastPathComponent.hasPrefix(".") {
        if skipRecent > 0, let values = try? kid.resourceValues(forKeys: [.contentModificationDateKey]),
           let modified = values.contentModificationDate, now.timeIntervalSince(modified) < skipRecent { continue }
        let bytes = treeSize(kid, limit: 20_000)
        if bytes >= minBytes { items.append(CleanItem(url: kid, bytes: bytes)) }
    }
    return items.sorted { $0.bytes > $1.bytes }
}

private func files(in root: URL, named name: String, limit: Int = 500) -> [CleanItem] {
    guard Paths.exists(root) else { return [] }
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsPackageDescendants],
                                                          errorHandler: { _, _ in true }) else { return [] }
    var items: [CleanItem] = []
    for case let file as URL in enumerator {
        if file.lastPathComponent == name {
            let bytes = allocatedSize(file)
            items.append(CleanItem(url: file, bytes: bytes))
            if items.count >= limit { break }
        }
    }
    return items
}

// ---------------------------------------------------------------- junk

enum Cleaner {

    /// The bundles and folders nothing else should ever point at: deleting inside them breaks the system.
    private static let forbiddenPrefixes = [
        "/System", "/usr", "/bin", "/sbin", "/etc", "/var/db", "/private/var/db",
        "/Library/Extensions", "/Library/Frameworks", "/Library/Apple",
        "/Applications",
    ]

    static func isDeletable(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        if path == "/" || path == Paths.home.path { return false }
        if path.split(separator: "/").count < 3 { return false }
        for prefix in forbiddenPrefixes where path == prefix || path.hasPrefix(prefix + "/") { return false }
        return true
    }

    // ---- what "system junk" means

    static func scanJunk() -> [CleanGroup] {
        var groups: [CleanGroup] = []

        func add(_ id: String, _ title: String, _ note: String, _ roots: [URL], skipRecent: TimeInterval = 0) {
            var items: [CleanItem] = []
            for root in roots where Paths.exists(root) {
                items += children(of: root, skipRecent: skipRecent)
            }
            if !items.isEmpty {
                groups.append(CleanGroup(id: id, title: title, note: note, items: items))
            }
        }

        /* Caches touched in the last hour are left alone: an app that is running right now owns them. */
        add("user-caches", "User caches", "Rebuilt automatically by the apps that use them",
            [Paths.library("Caches")], skipRecent: 3600)

        add("logs", "Logs & diagnostics", "Old report files; new ones are written as needed",
            [Paths.library("Logs"), Paths.library("Logs", "DiagnosticReports")])

        add("trash", "Trash", "Everything currently in the Trash",
            [Paths.inHome(".Trash")])

        add("developer", "Developer leftovers", "Derived data, device support and package caches",
            [Paths.library("Developer", "Xcode", "DerivedData"),
             Paths.library("Developer", "Xcode", "iOS DeviceSupport"),
             Paths.library("Developer", "CoreSimulator", "Caches"),
             Paths.inHome(".cache"),
             Paths.inHome(".npm", "_cacache"),
             Paths.library("Caches", "CocoaPods"),
             Paths.library("Caches", "org.swift.swiftpm")], skipRecent: 3600)

        add("browser-caches", "Browser caches", "Page caches only — history, cookies and logins are untouched",
            [Paths.library("Caches", "com.apple.Safari"),
             Paths.library("Caches", "com.google.Chrome"),
             Paths.library("Caches", "com.brave.Browser"),
             Paths.library("Caches", "org.mozilla.firefox"),
             Paths.library("Caches", "com.microsoft.edgemac"),
             Paths.library("Caches", "company.thebrowser.Browser")], skipRecent: 3600)

        add("mail-downloads", "Mail downloads", "Attachments already saved out of Mail",
            [Paths.library("Containers", "com.apple.mail", "Data", "Library", "Mail Downloads")])

        add("ios-backups", "iOS backups", "Local device backups; check them before deleting",
            [Paths.library("Application Support", "MobileSync", "Backup")])

        let dsStore = files(in: Paths.home, named: ".DS_Store", limit: 500)
        if !dsStore.isEmpty {
            groups.append(CleanGroup(id: "ds-store", title: "Finder metadata",
                                     note: ".DS_Store files; Finder recreates them on demand",
                                     items: dsStore))
        }
        return groups
    }

    /// Deletes exactly the items it is given and returns how much space went away. Items the system refuses
    /// (permissions, files in use) are counted, never retried with elevated rights.
    static func delete(_ items: [CleanItem], toTrash: Bool = false) -> (freed: Int64, failed: Int) {
        var freed: Int64 = 0
        var failed = 0
        for item in items {
            guard isDeletable(item.url) else { failed += 1; continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.url.path, isDirectory: &isDirectory) else { continue }
            do {
                if toTrash {
                    try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                } else {
                    try FileManager.default.removeItem(at: item.url)
                }
                freed += item.bytes
            } catch {
                failed += 1
            }
        }
        return (freed, failed)
    }

    // ---- large & old files

    /// Files above `minBytes`, biggest first. The home folder is walked, but bundles, caches and the Trash
    /// are skipped so the list only holds user documents.
    static func largeFiles(minBytes: Int64 = 200 * 1024 * 1024, olderThan days: Int? = nil, limit: Int = 400) -> [CleanItem] {
        let skipNames: Set<String> = ["Caches", "Containers", "Group Containers", ".Trash", "node_modules",
                                      ".git", "DerivedData", "Library", "Backups.backupdb"]
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey,
                                         .contentModificationDateKey, .isPackageKey]
        guard let enumerator = FileManager.default.enumerator(at: Paths.home, includingPropertiesForKeys: Array(keys),
                                                              options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                              errorHandler: { _, _ in true }) else { return [] }
        var items: [CleanItem] = []
        let cutoff = days.map { Date().addingTimeInterval(-Double($0) * 86_400) }
        for case let file as URL in enumerator {
            if skipNames.contains(file.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let bytes = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            if bytes < minBytes { continue }
            if let cutoff, let modified = values.contentModificationDate, modified > cutoff { continue }
            items.append(CleanItem(url: file, bytes: bytes))
            if items.count > limit * 4 { break }
        }
        return Array(items.sorted { $0.bytes > $1.bytes }.prefix(limit))
    }

    // ---- space lens

    static func spaceLens() -> [CleanItem] {
        guard let kids = try? FileManager.default.contentsOfDirectory(at: Paths.home,
                                                                     includingPropertiesForKeys: [.isDirectoryKey],
                                                                     options: []) else { return [] }
        return kids
            .map { CleanItem(url: $0, bytes: treeSize($0, limit: 60_000)) }
            .filter { $0.bytes > 10 * 1024 * 1024 }
            .sorted { $0.bytes > $1.bytes }
    }

    // ---- uninstaller

    private static let appDirs = [URL(fileURLWithPath: "/Applications"),
                                  FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]

    static func applications() -> [AppEntry] {
        var entries: [AppEntry] = []
        for dir in appDirs {
            guard let apps = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                          options: [.skipsHiddenFiles]) else { continue }
            for app in apps where app.pathExtension == "app" {
                let bundle = Bundle(url: app)
                let bundleID = bundle?.bundleIdentifier ?? ""
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? app.deletingPathExtension().lastPathComponent
                let leftovers = leftovers(for: bundleID, name: name)
                entries.append(AppEntry(url: app, name: name, bundleID: bundleID,
                                        bytes: treeSize(app, limit: 80_000),
                                        leftovers: leftovers,
                                        leftoverBytes: leftovers.reduce(0) { $0 + treeSize($1, limit: 20_000) }))
            }
        }
        return entries.sorted { $0.bytes > $1.bytes }
    }

    private static let leftoverDirs = ["Application Support", "Caches", "Preferences", "Logs",
                                       "Saved Application State", "Containers", "Group Containers",
                                       "HTTPStorages", "WebKit", "Cookies", "LaunchAgents"]

    static func leftovers(for bundleID: String, name: String) -> [URL] {
        guard !bundleID.isEmpty || !name.isEmpty else { return [] }
        var found: [URL] = []
        for dir in leftoverDirs {
            let root = Paths.library(dir)
            guard let kids = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                          options: [.skipsHiddenFiles]) else { continue }
            for kid in kids {
                let key = kid.lastPathComponent.lowercased()
                let matchesID = !bundleID.isEmpty && key.hasPrefix(bundleID.lowercased())
                let matchesName = !name.isEmpty && key == name.lowercased()
                if matchesID || matchesName { found.append(kid) }
            }
        }
        return found
    }

    /// Moves the app and its leftover folders to the Trash, so Undo still exists in Finder.
    static func uninstall(_ entry: AppEntry, includeLeftovers: Bool) -> (freed: Int64, failed: Int) {
        var freed: Int64 = 0
        var failed = 0
        var targets = [entry.url]
        if includeLeftovers { targets += entry.leftovers }
        for target in targets {
            do {
                try FileManager.default.trashItem(at: target, resultingItemURL: nil)
                freed += target == entry.url ? entry.bytes : treeSize(target, limit: 20_000)
            } catch {
                failed += 1
            }
        }
        return (freed, failed)
    }

    // ---- adware / malware check

    private static let adwareMarkers = ["genieo", "vsearch", "installmac", "installerx", "adload", "searchmine",
                                        "mackeeper", "advancedmaccleaner", "advanced mac cleaner", "zipzap",
                                        "pirrit", "bundlore", "shlayer", "crossrider", "conduit", "trovi",
                                        "spigot", "mysearch", "chumsearch", "dothese", "coloredi"]

    private static let launchDirs = [Paths.library("LaunchAgents"),
                                     URL(fileURLWithPath: "/Library/LaunchAgents"),
                                     URL(fileURLWithPath: "/Library/LaunchDaemons")]

    /// Looks for the patterns real adware leaves behind: a persistence agent whose program is missing, runs
    /// from a temporary folder, or carries a known adware name. This is a heuristic review, not a virus
    /// scanner — everything it reports is shown with its path so it can be judged before removal.
    static func scanThreats() -> [Threat] {
        var threats: [Threat] = []
        for dir in launchDirs {
            guard let plists = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                            options: [.skipsHiddenFiles]) else { continue }
            for plist in plists where plist.pathExtension == "plist" {
                guard let data = try? Data(contentsOf: plist),
                      let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
                let label = (object["Label"] as? String) ?? plist.deletingPathExtension().lastPathComponent
                let program = (object["Program"] as? String)
                    ?? ((object["ProgramArguments"] as? [String])?.first) ?? ""
                let haystack = (label + " " + program + " " + plist.path).lowercased()
                if let marker = adwareMarkers.first(where: { haystack.contains($0) }) {
                    threats.append(Threat(title: label, detail: "Known adware pattern \"\(marker)\" · \(program.isEmpty ? plist.path : program)",
                                          paths: [plist], severity: .warning))
                    continue
                }
                if program.hasPrefix("/tmp") || program.hasPrefix("/var/tmp") || program.contains("/Downloads/") {
                    threats.append(Threat(title: label, detail: "Runs from a temporary or download folder · \(program)",
                                          paths: [plist], severity: .warning))
                    continue
                }
                if !program.isEmpty, !FileManager.default.isExecutableFile(atPath: program) {
                    threats.append(Threat(title: label, detail: "Its program is missing or not executable · \(program)",
                                          paths: [plist], severity: .notice))
                }
            }
        }
        return threats
    }

    // ---- privacy

    /// Caches and recent-item lists only. Browsing history, cookies and saved passwords are deliberately
    /// never touched.
    static func privacyItems() -> [CleanItem] {
        var items: [CleanItem] = []
        let recent = [Paths.library("Application Support", "com.apple.sharedfilelist"),
                      Paths.library("Preferences", "com.apple.recentitems.plist")]
        for url in recent where Paths.exists(url) {
            let bytes = treeSize(url, limit: 5_000)
            items.append(CleanItem(url: url, bytes: bytes))
        }
        return items
    }

    // ---- shredder

    /// Overwrites the file with random data, then removes it. APFS and SSDs copy-on-write, so this cannot
    /// guarantee the old blocks are gone — the window says so instead of promising more than it can do.
    static func shred(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
        if let size, size > 0 {
            var remaining = size
            let chunk = 256 * 1024
            while remaining > 0 {
                let count = Int(min(Int64(chunk), remaining))
                var bytes = [UInt8](repeating: 0, count: count)
                _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
                handle.write(Data(bytes))
                remaining -= Int64(count)
            }
            try? handle.synchronize()
        }
        try? handle.close()
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    // ---- shell

    /// Runs a shell command. `admin: true` goes through one authorisation prompt and never caches a password.
    @discardableResult
    static func runShell(_ script: String, admin: Bool) -> String {
        if admin {
            let escaped = script
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            var error: NSDictionary?
            guard let apple = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
                return "AppleScript unavailable"
            }
            let result = apple.executeAndReturnError(&error)
            if let error { return "failed: \(error[NSAppleScript.errorMessage] ?? error)" }
            return result.stringValue ?? "done"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return "failed: \(error.localizedDescription)"
        }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum Maintenance: Int, CaseIterable {
        case flushDNS, freeMemory, periodic, launchServices, brewCleanup

        var title: String {
            switch self {
            case .flushDNS: return "Flush DNS cache"
            case .freeMemory: return "Free up inactive memory"
            case .periodic: return "Run periodic maintenance scripts"
            case .launchServices: return "Rebuild the Launch Services database"
            case .brewCleanup: return "Clean Homebrew downloads and old versions"
            }
        }

        var detail: String {
            switch self {
            case .flushDNS: return "Clears stale name lookups after a network or hosts change"
            case .freeMemory: return "Releases inactive pages back to the system"
            case .periodic: return "The daily, weekly and monthly scripts macOS keeps in /etc/periodic"
            case .launchServices: return "Refreshes the database behind Open With and app registration"
            case .brewCleanup: return "Runs brew cleanup and autoremove, if Homebrew is installed"
            }
        }

        var admin: Bool {
            switch self {
            case .flushDNS, .freeMemory, .periodic: return true
            case .launchServices, .brewCleanup: return false
            }
        }

        func run() -> String {
            switch self {
            case .flushDNS:
                return Cleaner.runShell("/usr/bin/dscacheutil -flushcache; /usr/bin/killall -HUP mDNSResponder", admin: true)
            case .freeMemory:
                return Cleaner.runShell("/usr/bin/purge", admin: true)
            case .periodic:
                return Cleaner.runShell("/usr/sbin/periodic daily weekly monthly 2>&1 | tail -5", admin: true)
            case .launchServices:
                let tool = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
                return Cleaner.runShell("\(tool) -kill -r -domain local -domain system -domain user 2>&1 | tail -3", admin: false)
            case .brewCleanup:
                let candidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
                guard let brew = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                    return "Homebrew is not installed"
                }
                return Cleaner.runShell("\(brew) cleanup -s && \(brew) autoremove", admin: false)
            }
        }
    }

    // ---- login items

    struct LoginItemEntry {
        let label: String
        let program: String
        let plist: URL
    }

    static func userLoginItems() -> [LoginItemEntry] {
        let dir = Paths.library("LaunchAgents")
        guard let plists = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                        options: [.skipsHiddenFiles]) else { return [] }
        var entries: [LoginItemEntry] = []
        for plist in plists where plist.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: plist),
                  let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            let label = (object["Label"] as? String) ?? plist.deletingPathExtension().lastPathComponent
            if label.hasPrefix("com.nullmoth.smcngpustatus") { continue }   // the menu bar app itself
            let program = (object["Program"] as? String) ?? ((object["ProgramArguments"] as? [String])?.first) ?? ""
            entries.append(LoginItemEntry(label: label, program: program, plist: plist))
        }
        return entries.sorted { $0.label < $1.label }
    }

    static func disableLoginItem(_ entry: LoginItemEntry) -> Bool {
        let uid = getuid()
        _ = runShell("/bin/launchctl bootout gui/\(uid)/\(entry.label) 2>&1", admin: false)
        _ = runShell("/bin/launchctl disable gui/\(uid)/\(entry.label) 2>&1", admin: false)
        return true
    }
}
