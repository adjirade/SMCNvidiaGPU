// ToolWindow.swift — the small list window the menu bar tools use.
//
// Same liquid-glass look as the dashboard panel and the desktop widget: a borderless window whose glass is
// the window's own NSGlassEffectView (macOS 26), with the same module plates and glass buttons inside. One
// reusable window: a header, a scrollable list of rows (optionally with a checkmark each) and a footer with
// the selected total plus one or two buttons.

import AppKit
import SwiftUI

struct ListRow {
    let title: String
    let detail: String
    let trailing: String
    let checked: Bool
    var bytes: Int64? = nil
}

final class ToolWindowModel: ObservableObject {
    @Published var title = ""
    @Published var message = ""
    @Published var rows: [ListRow] = []
    @Published var allowsChecks = true
    @Published var actionTitle: String?
    @Published var secondaryTitle: String?
    @Published var loading = false
    @Published var selected: Set<Int> = []

    var actionHandler: ((Set<Int>) -> Void)?
    var secondaryHandler: (() -> Void)?
    var closeHandler: (() -> Void)?

    var selectedBytes: Int64 {
        selected.reduce(Int64(0)) { sum, index in
            guard index < rows.count, let size = rows[index].bytes else { return sum }
            return sum + size
        }
    }
}

private struct ToolRowView: View {
    @ObservedObject var model: ToolWindowModel
    let index: Int
    let row: ListRow

    var body: some View {
        VStack(spacing: 0) {
            if index > 0 {
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.horizontal, 8)
            }
            HStack(spacing: 10) {
                if model.allowsChecks {
                    Button {
                        if model.selected.contains(index) {
                            model.selected.remove(index)
                        } else {
                            model.selected.insert(index)
                        }
                    } label: {
                        Image(systemName: model.selected.contains(index) ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(model.selected.contains(index) ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 18)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !row.detail.isEmpty {
                        Text(row.detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                Text(row.trailing)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(minWidth: 82, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
        }
    }
}

private struct ToolWindowView: View {
    @ObservedObject var model: ToolWindowModel
    @ObservedObject private var tuning = GlassTuning.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.horizontal, 18)
            content
            footer
        }
        .frame(width: ToolWindowController.contentSize.width, height: ToolWindowController.contentSize.height)
        .panelGlass()
        .environment(\.colorScheme, .dark)
        .whiteInk(tuning.light)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(Color.white.opacity(0.08)).frame(width: 30, height: 30)
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Button { model.closeHandler?() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help(L("关闭", "關閉", "Close"))
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var content: some View {
        if model.rows.isEmpty {
            VStack(spacing: 10) {
                Spacer(minLength: 0)
                if model.loading {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("正在扫描…", "正在掃描…", "Scanning…"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(model.message.isEmpty ? L("没有内容", "沒有內容", "Nothing here") : model.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    ForEach(Array(model.rows.enumerated()), id: \.offset) { index, row in
                        ToolRowView(model: model, index: index, row: row)
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .pane(nil, radius: 18)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(footerText)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 6)
            if let secondaryTitle = model.secondaryTitle {
                Button(secondaryTitle) { model.secondaryHandler?() }
                    .glassButton()
                    .font(.system(size: 11))
            }
            if let actionTitle = model.actionTitle {
                Button(actionTitle) {
                    model.actionHandler?(model.allowsChecks ? model.selected : Set(model.rows.indices))
                }
                .glassButton(prominent: true)
                .font(.system(size: 11))
                .disabled(model.allowsChecks && model.selected.isEmpty)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 16)
    }

    private var footerText: String {
        guard !model.rows.isEmpty else { return "" }
        var parts: [String] = []
        if model.selectedBytes > 0 { parts.append(ByteFormat.size(model.selectedBytes)) }
        if model.allowsChecks {
            parts.append("\(model.selected.count) / \(model.rows.count) " + L("项已选", "項已選", "selected"))
        } else {
            parts.append("\(model.rows.count) " + L("项", "項", "items"))
        }
        return parts.joined(separator: "  ·  ")
    }
}

/// Borderless window that can still become key and closes on Escape, like the dashboard panel.
final class ToolGlassWindow: NSWindow {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

final class ToolWindowController: NSObject {
    static let shared = ToolWindowController()
    static let contentSize = NSSize(width: 680, height: 520)

    private var window: ToolGlassWindow?
    private var hosting: NSHostingView<ToolWindowView>?
    private let model = ToolWindowModel()

    override init() {
        super.init()
        model.closeHandler = { [weak self] in self?.close() }
    }

    // ------------------------------------------------------------ public

    func showLoading(title: String, message: String) {
        model.title = title
        model.message = message
        model.rows = []
        model.selected = []
        model.allowsChecks = false
        model.actionTitle = nil
        model.secondaryTitle = nil
        model.actionHandler = nil
        model.secondaryHandler = nil
        model.loading = true
        present()
    }

    func show(rows: [ListRow], title: String, message: String,
              actionTitle: String?, secondaryTitle: String? = nil,
              allowsChecks: Bool = true,
              action: ((Set<Int>) -> Void)? = nil,
              secondaryAction: (() -> Void)? = nil) {
        model.title = title
        model.message = message
        model.allowsChecks = allowsChecks
        model.actionHandler = action
        model.secondaryHandler = secondaryAction
        model.actionTitle = actionTitle
        model.secondaryTitle = secondaryTitle
        model.loading = false
        apply(rows: rows)
        present()
    }

    /// Replaces the contents of an open window (scan finished, list refreshed).
    func update(rows: [ListRow], message: String, actionTitle: String? = nil) {
        model.message = message
        if let actionTitle { model.actionTitle = actionTitle }
        model.loading = false
        apply(rows: rows)
    }

    func close() {
        window?.orderOut(nil)
    }

    private func apply(rows: [ListRow]) {
        model.rows = rows
        model.selected = Set(rows.enumerated().filter { $0.element.checked }.map { $0.offset })
    }

    // ------------------------------------------------------------ window

    private func present() {
        if window == nil {
            let panel = ToolGlassWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.center()
            panel.onEscape = { [weak self] in self?.close() }
            window = panel
        }
        guard let window else { return }
        if hosting == nil {
            installSheet(window)
        }
        window.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    private func installSheet(_ window: ToolGlassWindow) {
        let hosting = NSHostingView(rootView: ToolWindowView(model: model))
        hosting.frame = NSRect(origin: .zero, size: Self.contentSize)
        self.hosting = hosting
        window.contentView = LiquidGlassHost.wrap(hosting, size: Self.contentSize,
                                                  radius: CGFloat(GlassTuning.shared.radius),
                                                  surface: .panel) ?? hosting
    }

    /// Called when the Liquid glass switch flips while a tool window is open.
    func reinstallSheet() {
        guard let window, window.isVisible, let hosting else { return }
        hosting.removeConstraints(hosting.constraints)
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.frame = NSRect(origin: .zero, size: Self.contentSize)
        window.contentView = LiquidGlassHost.wrap(hosting, size: Self.contentSize,
                                                  radius: CGFloat(GlassTuning.shared.radius),
                                                  surface: .panel) ?? hosting
    }
}
