// CleanMenu.swift — the cleaner, maintenance and dashboard actions of the menu bar app.
//
// The right-click menu carries the tool set (junk, large files, space lens, uninstaller, adware, privacy,
// login items, maintenance, shredder); the glass panel shows the same tools on its Clean tab.
//
// Scans always run off the main thread behind the little list window, and anything destructive is shown as a
// list of paths first.

import AppKit
import Foundation

extension AppDelegate {



    /// The full tool list, used by the right-click menu.
    func buildCleanMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        items.append(action(L("智能清理（一键）", "智慧清理（一鍵）", "Smart Care (one click)"), #selector(smartCare), symbol: "wand.and.stars"))
        items.append(action(L("系统垃圾", "系統垃圾", "System junk"), #selector(scanJunk), symbol: "trash.slash"))
        items.append(action(L("清空废纸篓", "清空垃圾桶", "Empty the Trash"), #selector(emptyTrashNow), symbol: "trash"))
        items.append(action(L("大文件与旧文件", "大檔案與舊檔案", "Large & old files"), #selector(showLargeFiles), symbol: "doc.zipper"))
        items.append(action(L("存储空间分析", "儲存空間分析", "Space lens"), #selector(showSpaceLens), symbol: "chart.pie"))
        items.append(action(L("卸载应用", "解除安裝應用程式", "Uninstall apps"), #selector(showUninstaller), symbol: "minus.square"))
        items.append(action(L("广告软件检查", "廣告軟體檢查", "Adware check"), #selector(showThreats), symbol: "shield.lefthalf.filled"))
        items.append(action(L("隐私痕迹", "隱私痕跡", "Privacy traces"), #selector(showPrivacy), symbol: "hand.raised"))
        items.append(action(L("登录项", "登入項目", "Login items"), #selector(showLoginItems), symbol: "list.bullet.rectangle"))

        let maintenance = NSMenu()
        for item in Cleaner.Maintenance.allCases {
            let entry = NSMenuItem(title: item.title, action: #selector(runMaintenance(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = item.rawValue
            entry.toolTip = item.detail
            if let image = NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: nil) {
                image.isTemplate = true
                entry.image = image
            }
            maintenance.addItem(entry)
        }
        let maintenanceItem = NSMenuItem(title: L("维护任务", "維護任務", "Maintenance"), action: nil, keyEquivalent: "")
        maintenanceItem.submenu = maintenance
        if let image = NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: nil) {
            image.isTemplate = true
            maintenanceItem.image = image
        }
        items.append(maintenanceItem)
        items.append(action(L("文件粉碎…", "檔案粉碎…", "Shredder…"), #selector(openShredder), symbol: "scissors"))
        return items
    }

    /// Opens the tabbed dashboard from the right-click menu (the same surface a left click shows).
    @objc func openDashboard() {
        statusItem.menu = nil
        guard let button = statusItem.button else { return }
        PanelController.shared.toggle(relativeTo: button, app: self)
    }

    // ------------------------------------------------------------ actions: scans

    @objc func smartCare() {
        ToolWindowController.shared.showLoading(title: L("智能清理", "智慧清理", "Smart Care"),
                                                message: "Scanning caches, logs, Trash and startup agents…")
        DispatchQueue.global(qos: .userInitiated).async {
            let groups = Cleaner.scanJunk()
            let threats = Cleaner.scanThreats()
            let items = groups.flatMap { $0.items }
            let bytes = items.reduce(0) { $0 + $1.bytes }
            DispatchQueue.main.async {
                ToolWindowController.shared.close()
                let alert = NSAlert()
                alert.messageText = L("智能清理", "智慧清理", "Smart Care")
                var text = "\(ByteFormat.size(bytes)) " + L("可清理，共 ", "可清理，共 ", "can be cleaned across ") + "\(items.count) " + L("项。", "項。", "items.")
                if !threats.isEmpty {
                    text += "\n" + L("有 \(threats.count) 个启动项需要检查。", "有 \(threats.count) 個啟動項需要檢查。",
                                     "\(threats.count) startup item(s) need a look.")
                }
                if self.sys.diskTotal > 0 { text += "\n" + L("硬盘剩余 ", "硬碟剩餘 ", "Storage free: ") + ByteFormat.size(self.sys.diskFree) }
                alert.informativeText = text
                alert.addButton(withTitle: L("清理", "清理", "Clean"))
                alert.addButton(withTitle: L("查看详情", "查看詳情", "Review"))
                alert.addButton(withTitle: L("取消", "取消", "Cancel"))
                switch alert.runModal() {
                case .alertFirstButtonReturn: self.cleanItems(items, title: "Smart Care")
                case .alertSecondButtonReturn: self.presentJunk(groups)
                default: break
                }
            }
        }
    }

    @objc func scanJunk() {
        ToolWindowController.shared.showLoading(title: L("系统垃圾", "系統垃圾", "System junk"),
                                                message: "Measuring caches, logs, developer leftovers and the Trash…")
        DispatchQueue.global(qos: .userInitiated).async {
            let groups = Cleaner.scanJunk()
            DispatchQueue.main.async { self.presentJunk(groups) }
        }
    }

    func presentJunk(_ groups: [CleanGroup]) {
        let items = groups.flatMap { $0.items }
        guard !items.isEmpty else { nothingFound("System junk"); return }
        let rows = items.map {
            ListRow(title: $0.title,
                    detail: $0.url.deletingLastPathComponent().path,
                    trailing: ByteFormat.size($0.bytes),
                    checked: true)
        }
        let total = items.reduce(0) { $0 + $1.bytes }
        ToolWindowController.shared.show(rows: rows,
                                         title: L("系统垃圾", "系統垃圾", "System junk"),
                                         message: "\(ByteFormat.size(total)) · \(items.count) items · uncheck anything you want to keep",
                                         actionTitle: L("清理", "清理", "Clean")) { selected in
            let chosen = selected.sorted().compactMap { $0 < items.count ? items[$0] : nil }
            self.cleanItems(chosen, title: "System junk")
        }
    }

    @objc func emptyTrashNow() {
        let trash = Paths.inHome(".Trash")
        let items = (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil, options: []))?
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .map { CleanItem(url: $0, bytes: treeSize($0, limit: 20_000)) } ?? []
        guard !items.isEmpty else { nothingFound("Trash"); return }
        let total = items.reduce(0) { $0 + $1.bytes }
        let alert = NSAlert()
        alert.messageText = L("清空废纸篓？", "清空垃圾桶？", "Empty the Trash?")
        alert.informativeText = "\(items.count) " + L("项，共 ", "項，共 ", "items, ") + ByteFormat.size(total) + ". " +
            L("此操作无法撤销。", "此操作無法復原。", "This cannot be undone.")
        alert.addButton(withTitle: L("清空", "清空", "Empty"))
        alert.addButton(withTitle: L("取消", "取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        cleanItems(items, title: "Trash")
    }

    func cleanItems(_ items: [CleanItem], title: String) {
        guard !items.isEmpty else { nothingFound(title); return }
        ToolWindowController.shared.showLoading(title: title, message: "Cleaning \(items.count) items…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Cleaner.delete(items, toTrash: false)
            DispatchQueue.main.async {
                ToolWindowController.shared.close()
                self.refresh()
                let alert = NSAlert()
                alert.messageText = title + " " + L("完成", "完成", "finished")
                var text = L("已释放 ", "已釋放 ", "Freed ") + ByteFormat.size(result.freed)
                if result.failed > 0 {
                    text += "\n" + L("\(result.failed) 项无法删除（可能正在使用或需要权限）。",
                                     "\(result.failed) 項無法刪除（可能正在使用或需要權限）。",
                                     "\(result.failed) item(s) could not be removed (in use or protected).")
                }
                if self.sys.diskTotal > 0 { text += "\n" + L("硬盘剩余 ", "硬碟剩餘 ", "Storage free: ") + ByteFormat.size(self.sys.diskFree) }
                alert.informativeText = text
                alert.runModal()
            }
        }
    }

    // ------------------------------------------------------------ actions: files

    @objc func showLargeFiles() {
        ToolWindowController.shared.showLoading(title: L("大文件与旧文件", "大檔案與舊檔案", "Large & old files"),
                                                message: "Walking your home folder for files over 200 MB…")
        DispatchQueue.global(qos: .userInitiated).async {
            let items = Cleaner.largeFiles()
            DispatchQueue.main.async {
                guard !items.isEmpty else { self.nothingFound("Large & old files"); return }
                let rows = items.map {
                    ListRow(title: $0.title,
                            detail: $0.url.deletingLastPathComponent().path,
                            trailing: ByteFormat.size($0.bytes),
                            checked: false)
                }
                ToolWindowController.shared.show(rows: rows,
                                                 title: L("大文件与旧文件", "大檔案與舊檔案", "Large & old files"),
                                                 message: "\(items.count) files over 200 MB · nothing is selected until you pick it",
                                                 actionTitle: L("移到废纸篓", "移到垃圾桶", "Move to Trash")) { selected in
                    let chosen = selected.sorted().compactMap { $0 < items.count ? items[$0] : nil }
                    guard !chosen.isEmpty else { return }
                    let alert = NSAlert()
                    alert.messageText = L("移到废纸篓？", "移到垃圾桶？", "Move to the Trash?")
                    alert.informativeText = "\(chosen.count) " + L("个文件，共 ", "個檔案，共 ", "files, ") +
                        ByteFormat.size(chosen.reduce(0) { $0 + $1.bytes }) + "."
                    alert.addButton(withTitle: L("移到废纸篓", "移到垃圾桶", "Move to Trash"))
                    alert.addButton(withTitle: L("取消", "取消", "Cancel"))
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    ToolWindowController.shared.showLoading(title: "Large & old files", message: "Moving to the Trash…")
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = Cleaner.delete(chosen, toTrash: true)
                        DispatchQueue.main.async {
                            ToolWindowController.shared.close()
                            self.refresh()
                            self.report(result, title: "Large & old files")
                        }
                    }
                }
            }
        }
    }

    @objc func showSpaceLens() {
        ToolWindowController.shared.showLoading(title: L("存储空间分析", "儲存空間分析", "Space lens"),
                                                message: "Measuring every folder in your home folder…")
        DispatchQueue.global(qos: .userInitiated).async {
            let items = Cleaner.spaceLens()
            DispatchQueue.main.async {
                guard !items.isEmpty else { self.nothingFound("Space lens"); return }
                let rows = items.map {
                    ListRow(title: $0.title, detail: $0.url.path,
                            trailing: ByteFormat.size($0.bytes), checked: false)
                }
                let total = items.reduce(0) { $0 + $1.bytes }
                ToolWindowController.shared.show(rows: rows,
                                                 title: L("存储空间分析", "儲存空間分析", "Space lens"),
                                                 message: ByteFormat.size(total) + " " + L("在用户文件夹内", "在使用者檔案夾內", "inside your home folder"),
                                                 actionTitle: nil, allowsChecks: false)
            }
        }
    }

    @objc func showPrivacy() {
        let items = Cleaner.privacyItems()
        guard !items.isEmpty else { nothingFound("Privacy traces"); return }
        let rows = items.map {
            ListRow(title: $0.title, detail: $0.url.path, trailing: ByteFormat.size($0.bytes), checked: true)
        }
        ToolWindowController.shared.show(rows: rows,
                                         title: L("隐私痕迹", "隱私痕跡", "Privacy traces"),
                                         message: "History, cookies and saved passwords are never touched — only recent-item lists",
                                         actionTitle: L("清除", "清除", "Clear")) { selected in
            let chosen = selected.sorted().compactMap { $0 < items.count ? items[$0] : nil }
            self.cleanItems(chosen, title: "Privacy")
        }
    }

    @objc func openShredder() {
        let panel = NSOpenPanel()
        panel.title = L("选择要粉碎的文件", "選擇要粉碎的檔案", "Choose files to shred")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L("粉碎 \(panel.urls.count) 个文件？", "粉碎 \(panel.urls.count) 個檔案？", "Shred \(panel.urls.count) file(s)?")
        alert.informativeText = L("文件会被随机数据覆盖后删除。注意：APFS 与固态硬盘可能保留旧数据的副本，无法保证彻底擦除。",
                                  "檔案會被隨機資料覆寫後刪除。注意：APFS 與固態硬碟可能保留舊資料的副本，無法保證徹底擦除。",
                                  "Each file is overwritten with random data before it is removed. On APFS and SSDs old copies can survive, so this is not a guarantee.")
        alert.addButton(withTitle: L("粉碎", "粉碎", "Shred"))
        alert.addButton(withTitle: L("取消", "取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var ok = 0, failed = 0
        for url in panel.urls {
            if Cleaner.shred(url) { ok += 1 } else { failed += 1 }
        }
        let done = NSAlert()
        done.messageText = L("粉碎完成", "粉碎完成", "Shredder finished")
        done.informativeText = "\(ok) " + L("个文件已粉碎", "個檔案已粉碎", "shredded") +
            (failed > 0 ? " · \(failed) " + L("个失败", "個失敗", "failed") : "")
        done.runModal()
    }

    // ------------------------------------------------------------ actions: applications

    @objc func showUninstaller() {
        ToolWindowController.shared.showLoading(title: L("卸载应用", "解除安裝應用程式", "Uninstall apps"),
                                                message: "Reading the applications folder and their support files…")
        DispatchQueue.global(qos: .userInitiated).async {
            let apps = Cleaner.applications()
            DispatchQueue.main.async {
                guard !apps.isEmpty else { self.nothingFound("Uninstall apps"); return }
                let rows = apps.map {
                    ListRow(title: $0.name,
                            detail: $0.bundleID.isEmpty ? $0.url.path : "\($0.bundleID) · \($0.leftovers.count) support item(s)",
                            trailing: ByteFormat.size($0.bytes),
                            checked: false)
                }
                ToolWindowController.shared.show(rows: rows,
                                                 title: L("卸载应用", "解除安裝應用程式", "Uninstall apps"),
                                                 message: "Select an app to remove it together with its support files",
                                                 actionTitle: L("卸载…", "解除安裝…", "Uninstall…")) { selected in
                    guard let index = selected.sorted().first, index < apps.count else { return }
                    self.confirmUninstall(apps[index])
                }
            }
        }
    }

    private func confirmUninstall(_ app: AppEntry) {
        let alert = NSAlert()
        alert.messageText = L("卸载 \(app.name)？", "解除安裝 \(app.name)？", "Uninstall \(app.name)?")
        var text = "\(ByteFormat.size(app.bytes)) · \(app.url.path)"
        if !app.leftovers.isEmpty {
            text += "\n\n" + L("同时删除 ", "同時刪除 ", "Also remove ") + "\(app.leftovers.count) " +
                L("个支持文件（", "個支援檔案（", "support item(s) (") + ByteFormat.size(app.leftoverBytes) + "):\n"
            text += app.leftovers.prefix(8).map { "  " + $0.lastPathComponent }.joined(separator: "\n")
        }
        text += "\n\n" + L("全部移到废纸篓，可从废纸篓恢复。", "全部移到垃圾桶，可從垃圾桶復原。", "Everything goes to the Trash, so it can be restored.")
        alert.informativeText = text
        alert.addButton(withTitle: L("卸载并清理", "解除安裝並清理", "Uninstall with support files"))
        alert.addButton(withTitle: L("仅移除应用", "僅移除應用程式", "Remove the app only"))
        alert.addButton(withTitle: L("取消", "取消", "Cancel"))
        let response = alert.runModal()
        guard response != .alertThirdButtonReturn else { return }
        let includeLeftovers = response == .alertFirstButtonReturn
        ToolWindowController.shared.showLoading(title: "Uninstall", message: "Moving \(app.name) to the Trash…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Cleaner.uninstall(app, includeLeftovers: includeLeftovers)
            DispatchQueue.main.async {
                ToolWindowController.shared.close()
                self.refresh()
                self.report(result, title: app.name)
            }
        }
    }

    @objc func showThreats() {
        ToolWindowController.shared.showLoading(title: L("广告软件检查", "廣告軟體檢查", "Adware check"),
                                                message: "Reviewing launch agents, daemons and their programs…")
        DispatchQueue.global(qos: .userInitiated).async {
            let threats = Cleaner.scanThreats()
            DispatchQueue.main.async {
                guard !threats.isEmpty else {
                    ToolWindowController.shared.close()
                    let alert = NSAlert()
                    alert.messageText = L("未发现可疑项", "未發現可疑項", "No threats found")
                    alert.informativeText = L("启动项与后台代理看起来正常。", "啟動項與背景代理看起來正常。",
                                              "The startup items and background agents look normal.")
                    alert.runModal()
                    return
                }
                let rows = threats.map {
                    ListRow(title: $0.title,
                            detail: $0.detail,
                            trailing: $0.severity == .warning ? "warning" : "review",
                            checked: $0.severity == .warning)
                }
                ToolWindowController.shared.show(rows: rows,
                                                 title: L("广告软件检查", "廣告軟體檢查", "Adware check"),
                                                 message: "\(threats.count) " + L("个启动项需要检查", "個啟動項需要檢查", "startup items need a look"),
                                                 actionTitle: L("移到废纸篓", "移到垃圾桶", "Move to Trash")) { selected in
                    let paths = selected.sorted().flatMap { index -> [URL] in
                        guard index < threats.count else { return [] }
                        return threats[index].paths
                    }
                    guard !paths.isEmpty else { return }
                    ToolWindowController.shared.showLoading(title: "Adware check", message: "Removing…")
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = Cleaner.delete(paths.map { CleanItem(url: $0, bytes: 0) }, toTrash: true)
                        DispatchQueue.main.async {
                            ToolWindowController.shared.close()
                            self.report(result, title: "Adware check")
                        }
                    }
                }
            }
        }
    }

    @objc func showLoginItems() {
        let items = Cleaner.userLoginItems()
        guard !items.isEmpty else { nothingFound("Login items"); return }
        let rows = items.map {
            ListRow(title: $0.label, detail: $0.program.isEmpty ? $0.plist.path : $0.program,
                    trailing: "", checked: true)
        }
        ToolWindowController.shared.show(rows: rows,
                                         title: L("登录项", "登入項目", "Login items"),
                                         message: "Agents that start with your session — uncheck to keep them",
                                         actionTitle: L("停用", "停用", "Disable")) { selected in
            var stopped = 0
            for index in selected.sorted() where index < items.count {
                if Cleaner.disableLoginItem(items[index]) { stopped += 1 }
            }
            let alert = NSAlert()
            alert.messageText = L("登录项已停用", "登入項目已停用", "Login items disabled")
            alert.informativeText = "\(stopped) " + L("个代理已停止，重新登录后生效。", "個代理已停止，重新登入後生效。",
                                                      "agents were stopped; the change applies after the next login.")
            alert.runModal()
        }
    }

    // ------------------------------------------------------------ actions: maintenance

    @objc func runMaintenance(_ sender: NSMenuItem) {
        guard let task = Cleaner.Maintenance(rawValue: sender.tag) else { return }
        ToolWindowController.shared.showLoading(title: task.title, message: task.detail)
        let work = { [weak self] in
            let output = task.run()
            DispatchQueue.main.async {
                ToolWindowController.shared.close()
                let alert = NSAlert()
                alert.messageText = task.title
                alert.informativeText = output.isEmpty ? L("完成。", "完成。", "Done.") : String(output.prefix(1200))
                alert.runModal()
                self?.refresh()
            }
        }
        if task.admin {
            work()      // the authorisation dialog belongs on the main thread
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        }
    }

    @objc func showAllTools() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in buildCleanMenuItems() { menu.addItem(item) }
        guard let view = statusItem?.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    // ------------------------------------------------------------ small helpers

    private func nothingFound(_ title: String) {
        ToolWindowController.shared.close()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = L("没有需要处理的项目。", "沒有需要處理的項目。", "Nothing to do here — no matching items were found.")
        alert.runModal()
    }

    private func report(_ result: (freed: Int64, failed: Int), title: String) {
        let alert = NSAlert()
        alert.messageText = title
        var text = L("已释放 ", "已釋放 ", "Freed ") + ByteFormat.size(result.freed)
        if result.failed > 0 {
            text += "\n" + L("\(result.failed) 项失败（正在使用或需要权限）。", "\(result.failed) 項失敗（正在使用或需要權限）。",
                             "\(result.failed) item(s) failed (in use or protected).")
        }
        alert.informativeText = text
        alert.runModal()
    }
}
