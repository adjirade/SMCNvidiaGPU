// PanelController.swift — the floating glass panel under the menu bar icon.
//
// It is a borderless, transparent panel instead of an NSPopover so the content can draw its own liquid-glass
// sheet (macOS 26) without a popover arrow or popover chrome behind it. Like Control Center it sits at the
// status-bar level, follows the icon's screen, closes on a click anywhere else, on Escape or on the icon.

import AppKit
import SwiftUI

/// Borderless panel that can still become key, so its buttons and sliders receive clicks without the app
/// taking over the menu bar of whatever is in front.
final class GlassPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }      // esc
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

final class PanelController: NSObject {
    static let shared = PanelController()

    let model = MonitorModel()
    /// The tab a freshly opened panel starts on. Only the `--panel-test setup` check changes it.
    var initialTab: DashboardView.Tab = .overview
    private var panel: GlassPanel?
    private var hosting: NSHostingView<DashboardView>?
    private var outsideMonitor: Any?
    private var insideMonitor: Any?
    private weak var statusButton: NSStatusBarButton?
    private weak var previousApp: NSRunningApplication?

    var isVisible: Bool { panel?.isVisible == true }
    var isKey: Bool { panel?.isKeyWindow == true }

    /* The panel size lives in Dashboard.swift next to the layout, so the window, the layout and the PNG
     * check can never disagree. */
    private let contentSize = NSSize(width: PanelSize.width, height: PanelSize.height)

    func toggle(relativeTo button: NSStatusBarButton, app: AppDelegate) {
        if isVisible { close(); return }
        model.app = app
        model.refresh()
        if model.cleanable < 0 { model.scanCleanable() }   // first open: measure the junk in the background
        statusButton = button
        previousApp = NSWorkspace.shared.frontmostApplication
        show(relativeTo: button)
    }

    private func show(relativeTo button: NSStatusBarButton) {
        guard let window = button.window, let screen = window.screen ?? NSScreen.main else { return }

        let hosting = NSHostingView(rootView: DashboardView(model: model, initialTab: initialTab))
        hosting.frame = NSRect(origin: .zero, size: contentSize)

        let panel = GlassPanel(contentRect: NSRect(origin: .zero, size: contentSize),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        /* The sheet draws its own shadow. A window shadow as well showed up as a second, offset layer under
         * the panel. */
        panel.hasShadow = false
        panel.level = .statusBar
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        /* Liquid glass: the sheet is the window's own glass view, content inside it, the way Apple builds a
         * floating panel. Without it the SwiftUI layer draws its own plate. */
        self.hosting = hosting
        panel.contentView = LiquidGlassHost.wrap(hosting, size: contentSize,
                                                radius: CGFloat(GlassTuning.shared.radius),
                                                surface: .panel) ?? hosting
        panel.onEscape = { [weak self] in self?.close() }

        /* Centre under the icon, clamped to the visible frame; drop below it if there is no room. */
        let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        var x = buttonFrame.midX - contentSize.width / 2
        x = min(max(x, visible.minX + 10), visible.maxX - contentSize.width - 10)
        var y = buttonFrame.minY - contentSize.height - 6
        if y < visible.minY + 10 { y = buttonFrame.maxY + 6 }
        panel.setFrameOrigin(NSPoint(x: x, y: y))

        panel.alphaValue = 0
        /* Activate before ordering in. A window only becomes key inside an active app, and a slider needs a
         * key window before it will track the mouse, so this has to happen first. */
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        self.panel = panel

        /* A click in another app: the global monitor is the only place those events show up. */
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }

        /* A click in one of our own windows (the icon, a tool list) never reaches the global monitor, so a
         * local one closes the panel for anything that is not the panel itself or the status icon. The icon
         * is left alone: its own click handler toggles the panel, and closing here would reopen it. */
        insideMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if event.window === panel { return event }
            if let button = self.statusButton, let iconWindow = button.window, event.window === iconWindow,
               button.convert(button.bounds, to: nil).contains(button.convert(event.locationInWindow, from: nil)) {
                return event
            }
            self.close()
            return event
        }
    }

    /// Called when the Liquid glass switch flips while the panel is open. The content view of the window is
    /// either the glass (Liquid glass on) or the plain hosting view with the SwiftUI plate (off).
    func reinstallSheet() {
        guard let panel, let hosting else { return }
        hosting.removeConstraints(hosting.constraints)
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.frame = NSRect(origin: .zero, size: contentSize)
        panel.contentView = LiquidGlassHost.wrap(hosting, size: contentSize,
                                                radius: CGFloat(GlassTuning.shared.radius),
                                                surface: .panel) ?? hosting
        panel.makeKey()
    }

    func close() {
        for monitor in [outsideMonitor, insideMonitor] {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        outsideMonitor = nil
        insideMonitor = nil
        let hadPanel = panel != nil
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        if hadPanel, let previous = previousApp,
           previous.bundleIdentifier != Bundle.main.bundleIdentifier {
            if #available(macOS 14.0, *) {
                previous.activate()
            } else {
                previous.activate(options: [])
            }
            previousApp = nil
        }
    }

    /// Called from the app delegate's refresh tick so an open panel stays live without rebuilding it.
    func refreshIfVisible() {
        if isVisible { model.refresh() }
    }
}
