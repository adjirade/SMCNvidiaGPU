// ToolWindow.swift — the small list window the menu bar tools use.
//
// One reusable window: a header, a scrollable list of rows (optionally with a checkbox each) and a footer
// with the selected total plus one or two buttons. The cleaner, the uninstaller, space lens and the login
// item list all hand it plain rows, so there is only one piece of layout code to keep working.

import AppKit

struct ListRow {
    let title: String
    let detail: String
    let trailing: String
    let checked: Bool
}

final class ToolWindowController: NSObject, NSWindowDelegate {
    static let shared = ToolWindowController()

    private var window: NSWindow?
    private var titleLabel = NSTextField(labelWithString: "")
    private var messageLabel = NSTextField(labelWithString: "")
    private var listStack = NSStackView()
    private var footerLabel = NSTextField(labelWithString: "")
    private var primaryButton: NSButton?
    private var secondaryButton: NSButton?
    private var checkboxes: [NSButton] = []
    private var rows: [ListRow] = []
    private var allowsChecks = true
    private var actionHandler: ((Set<Int>) -> Void)?
    private var secondaryHandler: (() -> Void)?
    private var trailingByIndex: [Int: String] = [:]

    // ------------------------------------------------------------ public

    func showLoading(title: String, message: String) {
        rows = []
        checkboxes = []
        allowsChecks = false
        actionHandler = nil
        secondaryHandler = nil
        build(title: title, message: message, rows: [], allowsChecks: false,
              actionTitle: nil, secondaryTitle: nil, cancelTitle: "Cancel")
    }

    func show(rows: [ListRow], title: String, message: String,
              actionTitle: String?, secondaryTitle: String? = nil,
              allowsChecks: Bool = true,
              action: ((Set<Int>) -> Void)? = nil,
              secondaryAction: (() -> Void)? = nil) {
        self.rows = rows
        self.allowsChecks = allowsChecks
        self.actionHandler = action
        self.secondaryHandler = secondaryAction
        build(title: title, message: message, rows: rows, allowsChecks: allowsChecks,
              actionTitle: actionTitle, secondaryTitle: secondaryTitle, cancelTitle: "Close")
        updateFooter()
    }

    /// Replaces the contents of an open window (scan finished, list refreshed).
    func update(rows: [ListRow], message: String, actionTitle: String? = nil) {
        self.rows = rows
        messageLabel.stringValue = message
        populate()
        if let actionTitle { primaryButton?.title = actionTitle }
        updateFooter()
    }

    func close() {
        window?.close()
    }

    // ------------------------------------------------------------ window

    private func build(title: String, message: String, rows: [ListRow], allowsChecks: Bool,
                       actionTitle: String?, secondaryTitle: String?, cancelTitle: String) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                             styleMask: [.titled, .closable, .resizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.center()
            w.delegate = self
            window = w
        }
        guard let window else { return }

        titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        messageLabel = NSTextField(labelWithString: message)
        messageLabel.font = NSFont.systemFont(ofSize: 11)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.lineBreakMode = .byTruncatingTail

        listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 0
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(listStack)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            listStack.topAnchor.constraint(equalTo: document.topAnchor),
            listStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            listStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            /* Match the clip view, not the scroll view: the vertical scroller's width would otherwise push
             * every row's right edge (and the size column) out of sight. */
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        footerLabel.font = NSFont.systemFont(ofSize: 11)
        footerLabel.textColor = .secondaryLabelColor

        let cancel = NSButton(title: cancelTitle, target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"

        var buttons: [NSView] = [footerLabel, NSView(), cancel]
        if let secondaryTitle {
            let secondary = NSButton(title: secondaryTitle, target: self, action: #selector(secondaryTapped))
            secondary.bezelStyle = .rounded
            secondaryButton = secondary
            buttons.insert(secondary, at: 2)
        } else {
            secondaryButton = nil
        }
        if let actionTitle {
            let primary = NSButton(title: actionTitle, target: self, action: #selector(primaryTapped))
            primary.bezelStyle = .rounded
            primary.keyEquivalent = "\r"
            primaryButton = primary
            buttons.append(primary)
        } else {
            primaryButton = nil
        }

        let footer = NSStackView(views: buttons)
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.distribution = .fill
        footerLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [titleLabel, messageLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 2
        header.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        /* The content view paints its own background, so the window never shows a half-drawn frame while a
         * long list is being laid out. */
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.addSubview(header)
        content.addSubview(scroll)
        content.addSubview(footer)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            content.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 360),
        ])
        window.contentView = content
        window.title = title

        self.allowsChecks = allowsChecks
        populate(rows)
        updateFooter()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func populate(_ rows: [ListRow]? = nil) {
        let data = rows ?? self.rows
        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        checkboxes = []
        for (index, row) in data.enumerated() {
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.heightAnchor.constraint(equalToConstant: 40).isActive = true

            var leading: CGFloat = 6
            if allowsChecks {
                let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkboxToggled(_:)))
                box.tag = index
                box.state = row.checked ? .on : .off
                box.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(box)
                NSLayoutConstraint.activate([
                    box.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
                    box.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                ])
                checkboxes.append(box)
                leading = 30
            }

            let title = NSTextField(labelWithString: row.title)
            title.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            title.lineBreakMode = .byTruncatingMiddle
            title.translatesAutoresizingMaskIntoConstraints = false

            let detail = NSTextField(labelWithString: row.detail)
            detail.font = NSFont.systemFont(ofSize: 10)
            detail.textColor = .tertiaryLabelColor
            detail.lineBreakMode = .byTruncatingMiddle
            detail.translatesAutoresizingMaskIntoConstraints = false

            let trailing = NSTextField(labelWithString: row.trailing)
            trailing.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            trailing.textColor = .secondaryLabelColor
            trailing.alignment = .right
            trailing.translatesAutoresizingMaskIntoConstraints = false
            /* The size must never be the field that gets squeezed: the path truncates instead. */
            trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            container.addSubview(title)
            container.addSubview(detail)
            container.addSubview(trailing)
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: leading),
                title.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
                trailing.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
                trailing.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                trailing.widthAnchor.constraint(equalToConstant: 110),
                title.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -8),
                detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                detail.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -8),
                detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 0),
                container.widthAnchor.constraint(greaterThanOrEqualToConstant: 600),
            ])
            listStack.addArrangedSubview(container)
            container.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
        listStack.layoutSubtreeIfNeeded()
    }

    // ------------------------------------------------------------ actions

    @objc private func checkboxToggled(_ sender: NSButton) {
        if sender.tag < rows.count {
            var row = rows[sender.tag]
            row = ListRow(title: row.title, detail: row.detail, trailing: row.trailing,
                          checked: sender.state == .on)
            rows[sender.tag] = row
        }
        updateFooter()
    }

    private func selectedIndexes() -> Set<Int> {
        guard allowsChecks else { return Set(0..<rows.count) }
        var selected: Set<Int> = []
        for box in checkboxes where box.state == .on { selected.insert(box.tag) }
        return selected
    }

    private func updateFooter() {
        guard !rows.isEmpty else {
            footerLabel.stringValue = allowsChecks ? "" : ""
            return
        }
        let selected = selectedIndexes()
        let bytes = selected.compactMap { $0 < rows.count ? trailingByIndex[$0] : nil }
        _ = bytes
        if allowsChecks {
            footerLabel.stringValue = "\(selected.count) of \(rows.count) selected"
        } else {
            footerLabel.stringValue = "\(rows.count) items"
        }
        primaryButton?.isEnabled = !allowsChecks || !selected.isEmpty
    }

    @objc private func primaryTapped() {
        guard let handler = actionHandler else { return }
        handler(selectedIndexes())
    }

    @objc private func secondaryTapped() {
        secondaryHandler?()
    }

    @objc private func cancelTapped() {
        window?.close()
    }
}

/// A scroll view's document starts at the top only when it is flipped; without this the rows sat at the
/// bottom of the window whenever the list was shorter than the view.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
