// DesktopWidget.swift — the widget that sits on the desktop itself.
//
// The menu bar keeps its one-line readout; this panel is the second, richer surface: load, temperature and
// power as three big gauges, a four-minute sparkline of load and temperature, and the clocks, VRAM, fans,
// PCIe link and throttle reason that do not fit in the bar. It is a borderless, nonactivating panel pinned to
// the desktop layer, so it sits above the wallpaper and the icons but under every window: it never covers
// work and never steals focus. The position is remembered, dragging moves it, and the settings menu (or the
// × that appears on hover) hides it.

import AppKit
import SwiftUI

// ---------------------------------------------------------------- model

/// What the widget draws: the same snapshot the menu bar samples, plus a short history for the sparkline.
///
/// The history lives here rather than in MonitorModel because the panel is the only consumer, and it is
/// filled on every tick even while the widget is hidden — opening it then shows a curve straight away
/// instead of a single point.
/// The two plate varieties macOS offers for widgets (Settings → Desktop & Dock → Widgets → style): the frosted
/// default and the clear, see-through one.
enum WidgetGlassStyle: String {
    case regular, clear

    var title: String {
        switch self {
        case .regular: return L("磨砂（默认）", "磨砂（預設）", "Frosted (default)")
        case .clear:   return L("通透", "通透", "Clear")
        }
    }
}

final class DesktopWidgetModel: ObservableObject {
    static let capacity = 120                 // 120 samples at the 2 s tick = four minutes

    @Published var glassStyle: WidgetGlassStyle
    @Published var snapshot = Snapshot()
    @Published private(set) var utilHistory: [Double] = []
    @Published private(set) var tempHistory: [Double] = []
    /// Native desktop widgets fade and desaturate while an app window is active, and come back to full
    /// colour when the desktop is in front. Same here.
    @Published var dimmed = false

    init() {
        glassStyle = WidgetGlassStyle(rawValue: UserDefaults.standard.string(forKey: "desktopWidgetGlass") ?? "")
            ?? .regular
    }

    func ingest(_ s: Snapshot) {
        snapshot = s
        guard s.loaded else { return }
        append(utilPercent: Double(s.util), temp: Double(s.temp))
    }

    func append(utilPercent: Double, temp: Double) {
        utilHistory.append(max(0, min(100, utilPercent)) / 100.0)
        tempHistory.append(max(20, min(110, temp)))
        if utilHistory.count > Self.capacity { utilHistory.removeFirst(utilHistory.count - Self.capacity) }
        if tempHistory.count > Self.capacity { tempHistory.removeFirst(tempHistory.count - Self.capacity) }
    }
}

// ---------------------------------------------------------------- panel

/// Borderless panel that never becomes key: a desktop widget has no controls, so clicking it must leave the
/// frontmost app alone.
final class DesktopWidgetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The panel never becomes key, so AppKit holds the first click for the window instead of sending it to the
/// SwiftUI hit testing. This view hands that click to the content, so one press starts a drag.
final class DesktopWidgetHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }     // the drag is ours, not AppKit's
}

final class DesktopWidgetController {
    static let shared = DesktopWidgetController()

    static let width: CGFloat = 336

    /// The layer Apple's own desktop widgets use. Measured on this Mac (macOS 26): Notification Center's
    /// 180×180 and 360×180 desktop widget windows sit at -2147483601, and Finder's full-screen icon window at
    /// -2147483603. One level *below* the icon window (the old -2147483604) puts the card under a window that
    /// takes every click, so the card could not be clicked or dragged at all. Two levels above matches Apple.
    static var desktopLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 2)
    }

    let model = DesktopWidgetModel()
    private var panel: DesktopWidgetPanel?
    private var hosting: DesktopWidgetHostingView<DesktopWidgetView>?
    private var contentSize = NSSize.zero
    private var dragOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var screenObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?

    /// Set by the app delegate: a click on the card opens the dashboard, the way clicking a native widget
    /// opens its app.
    var onOpenDashboard: (() -> Void)?

    private let shownKey = "desktopWidget"
    private let frameKey = "desktopWidgetFrame"

    var isShown: Bool { panel != nil }

    /// Called from the app delegate's 2 s tick. The dim state is re-read here as well, because the
    /// activation notification is the only other trigger and a missed one would leave the card faded.
    func ingest(_ s: Snapshot) {
        model.ingest(s)
        updateDim()
    }

    /// First launch after the update: the widget is on unless the user turned it off.
    func restoreAtLaunch() {
        let wanted = UserDefaults.standard.object(forKey: shownKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: shownKey)
        if wanted { show() }
    }

    func toggle() { isShown ? hide() : show() }

    func setGlassStyle(_ style: WidgetGlassStyle) {
        model.glassStyle = style
        /* 通透 is only a thinner veil, and the veil is drawn by SwiftUI, so the open card repaints itself on
         * the change; nothing in the window has to be rebuilt. */
    }

    func setEnabled(_ on: Bool) { on ? show() : hide() }

    func show() {
        guard panel == nil else { return }
        UserDefaults.standard.set(true, forKey: shownKey)

        let hosting = DesktopWidgetHostingView(rootView: DesktopWidgetView(
            model: model,
            onClose: { [weak self] in self?.setEnabled(false) },
            onDragStart: { [weak self] in self?.beginDrag() },
            onDrag: { [weak self] in self?.followDrag() },
            onDragEnd: { [weak self] in
                self?.dragOrigin = nil
                self?.dragStartMouse = nil
                self?.saveFrame()
            },
            onOpen: { [weak self] in self?.onOpenDashboard?() }))
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        let size = NSSize(width: Self.width, height: max(150, fitting.height))

        let panel = DesktopWidgetPanel(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        /* Apple's desktop widgets sit flat on the wallpaper; a window shadow would read as a floating panel. */
        panel.hasShadow = false
        /* The SwiftUI drag gesture moves the card and remembers the spot; AppKit's own background drag would
         * move it a second time and throw the card off the screen. */
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = Self.desktopLevel
        /* Every Space, like a native widget, but never a full-screen Space: those show one app and nothing
         * else, so a desktop card there would cover it. */
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]

        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        self.hosting = hosting
        contentSize = size
        /* Same rule as the panel: the card's glass is the window's glass view when Liquid Glass is on. */
        panel.contentView = LiquidGlassHost.wrap(hosting, size: size,
                                                radius: CGFloat(GlassTuning.shared.radius),
                                                surface: .widget) ?? hosting
        /* The top edge stays where the user left it when the card's content grows or shrinks, so the widget
         * never looks like it moved on its own after a restart. */
        var frame = savedFrame(for: size)
        if let stored = UserDefaults.standard.string(forKey: frameKey) {
            let old = NSRectFromString(stored)
            if old.height > 40, abs(old.height - size.height) > 0.5 {
                frame.origin.y -= size.height - old.height
            }
        }
        panel.setFrame(clamped(frame), display: false)
        panel.orderFront(nil)
        self.panel = panel

        /* A display being plugged in or rearranged must not leave the widget off-screen. */
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.clampToScreen() }

        /* Dim while another app is in front, exactly like Apple's widgets do. */
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateDim() }
        updateDim()
    }

    /// Full colour while the desktop is the surface in front (Finder, or this app's own menu-bar UI); faded
    /// and desaturated while a document or browser window is active.
    private func updateDim() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let desktopInFront = front == nil || front == "com.apple.finder"
            || front == Bundle.main.bundleIdentifier
        model.dimmed = !desktopInFront
    }

    func hide() {
        saveFrame()
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        UserDefaults.standard.set(false, forKey: shownKey)
        removeObserver()
    }

    /// Quitting: remember where it was, but keep the "on" switch for the next launch.
    func close(remember: Bool = true) {
        if remember { saveFrame() }
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        removeObserver()
    }

    /// Called when the Liquid glass switch flips while the card is on the desktop. Same two shapes as the
    /// panel: the glass view, or the plain hosting view with the SwiftUI plate.
    func reinstallSheet() {
        guard let panel, let hosting, contentSize.width > 0 else { return }
        hosting.removeConstraints(hosting.constraints)
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.frame = NSRect(origin: .zero, size: contentSize)
        panel.contentView = LiquidGlassHost.wrap(hosting, size: contentSize,
                                                radius: CGFloat(GlassTuning.shared.radius),
                                                surface: .widget) ?? hosting
    }

    private func removeObserver() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
    }

    func saveFrame() {
        guard let panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameKey)
    }

    /// A drag is followed from the pointer's position on the screen, not from the gesture's own translation.
    /// The gesture lives inside the window that is moving, so its translation follows the window as well: the
    /// card would run ahead of the pointer, tear while moving and creep away from where it was dropped.
    private func beginDrag() {
        dragOrigin = panel?.frame.origin
        dragStartMouse = NSEvent.mouseLocation
    }

    private func followDrag() {
        guard let panel, let start = dragOrigin, let from = dragStartMouse else { return }
        let now = NSEvent.mouseLocation
        var frame = panel.frame
        frame.origin = NSPoint(x: start.x + (now.x - from.x), y: start.y + (now.y - from.y))
        panel.setFrameOrigin(clamped(frame).origin)
    }

    /// Keep the whole card on the desktop. A card dragged past the screen edge used to stay there, which
    /// looks exactly like a widget that vanished.
    private func clamped(_ rect: NSRect) -> NSRect {
        guard let visible = (panel?.screen ?? NSScreen.main)?.visibleFrame, visible.width > 0 else { return rect }
        var r = rect
        let minX = visible.minX + 4, maxX = max(minX, visible.maxX - r.width - 4)
        let minY = visible.minY + 4, maxY = max(minY, visible.maxY - r.height - 4)
        r.origin.x = min(max(r.origin.x, minX), maxX)
        r.origin.y = min(max(r.origin.y, minY), maxY)
        return r
    }

    private func clampToScreen() {
        guard let panel else { return }
        guard (panel.screen ?? NSScreen.main)?.visibleFrame.width ?? 0 > 0 else { return }
        panel.setFrame(clamped(panel.frame), display: false)
    }

    /// The remembered origin when that spot is still on a screen, the top-right corner of the main one
    /// otherwise.
    private func savedFrame(for size: NSSize) -> NSRect {
        if let stored = UserDefaults.standard.string(forKey: frameKey) {
            var rect = NSRectFromString(stored)
            if rect.width > 40, rect.height > 40 {
                rect.size = size
                if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) { return rect }
            }
        }
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(x: visible.maxX - size.width - 28, y: visible.minY + 28, width: size.width, height: size.height)
    }
}

// ---------------------------------------------------------------- glass plate

extension View {
    /// The card's plate, painted by SwiftUI instead of the window server. With Liquid glass on this draws
    /// nothing: the window itself is the glass view.
    ///
    /// `glassEffect`, `NSGlassEffectView` and the material blurs all sample the desktop *behind* the window.
    /// That backdrop is rectangular and the window server paints it before SwiftUI clips anything, so every
    /// version of it left a small square of backdrop in the four corners of the rounded card. A plate drawn
    /// here has no such layer: it is only the shape, so it ends exactly on the curve of the card.
    /// It also has no rim: the card is meant to melt into the wallpaper, not to sit on it like a window.
    func widgetPlate(_ plate: WidgetGlassStyle = .regular) -> some View {
        let t = GlassTuning.shared
        let shape = RoundedRectangle(cornerRadius: CGFloat(t.radius), style: .continuous)
        /* The weight of the plate is the same number the Setup slider moves. */
        let top: Double = plate == .clear ? t.widget * 0.6 : t.widget
        let bottom: Double = top * 0.43
        let liquid = UIFlags.glass && t.liquid && GlassTuning.liquidAvailable
        return self
            .background {
                if liquid {
                    Color.clear      // the window itself is the glass, with no tint
                } else if UIFlags.glass {
                    ZStack {
                        /* Frost, so the wallpaper behind the card is seen instead of a flat veil. */
                        if t.blur {
                            BackdropBlur(cornerRadius: CGFloat(t.radius), strong: t.strongBlur)
                        }
                        shape.fill(LinearGradient(colors: [.white.opacity(top), .white.opacity(bottom)],
                                                  startPoint: .top, endPoint: .bottom))
                    }
                } else {
                    /* Off-screen PNG check: no wallpaper behind, so a dark base keeps the text readable. */
                    shape.fill(Color(white: 0.12))
                }
            }
            .clipShape(shape)
    }

    /// A small plate inside the card: the same borderless fill at a lower weight, so the readings sit on
    /// faint sheets of light instead of on outlined boxes.
    ///
    /// The weight is the same `GlassTuning.card` number the panel's modules use, and the same top-to-bottom
    /// fade, so an inner plate in the card looks like an inner plate in the panel. A fixed white here made the
    /// card's plates lighter than the panel's.
    @ViewBuilder func widgetCard(radius: CGFloat = Metrics.cardRadius) -> some View {
        let t = GlassTuning.shared
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let top = UIFlags.glass ? t.card : 0.075
        self
            .background {
                shape.fill(LinearGradient(colors: [Color.white.opacity(top), Color.white.opacity(top * 0.40)],
                                          startPoint: .top, endPoint: .bottom))
            }
            .clipShape(shape)
    }
}

// ---------------------------------------------------------------- pieces

private func tone(_ color: NSColor) -> Color { Color(nsColor: color) }

private struct WidgetPill: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
            .fixedSize()
    }
}

/// The same capsule and white knob the panel uses, so a reading in the widget looks like the reading in the
/// dashboard.
private struct WidgetMeter: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let f = fraction.isFinite ? max(0, min(1, fraction)) : 0
            let knob = height + 3
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(Color.white.opacity(0.13))
                Capsule(style: .continuous)
                    .fill(LinearGradient(colors: [color.opacity(0.7), color],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, geo.size.width * f))
                if f > 0.03 && geo.size.width > knob + 4 {
                    Circle()
                        .fill(.white)
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                        .offset(x: geo.size.width * f - knob)
                }
            }
            .frame(height: knob)
        }
        .frame(height: height + 3)
    }
}

/// Load as a filled area, temperature as a thin line on the same grid, so one glance covers both without a
/// second chart taking room.
private struct WidgetCurve: View {
    var util: [Double]
    var temp: [Double]
    var tempTint: Color

    private func point(_ index: Int, count: Int, value: Double, size: CGSize) -> CGPoint {
        let step = count > 1 ? size.width / CGFloat(count - 1) : size.width
        return CGPoint(x: CGFloat(index) * step,
                       y: size.height - CGFloat(max(0, min(1, value))) * size.height)
    }

    private func path(_ values: [Double], size: CGSize, normalise: (Double) -> Double) -> Path {
        var path = Path()
        guard !values.isEmpty else { return path }
        let count = values.count
        path.move(to: point(0, count: count, value: normalise(values[0]), size: size))
        for i in 1..<max(count, 1) {
            path.addLine(to: point(i, count: count, value: normalise(values[i]), size: size))
        }
        return path
    }

    /// The filled area under the load curve: the curve itself, closed along the bottom edge.
    private func areaPath(size: CGSize) -> Path {
        var area = path(util, size: size, normalise: { $0 })
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        return area
    }

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: max(geo.size.width, 1), height: max(geo.size.height, 1))
            ZStack {
                /* Quarter lines: enough to read a level, quiet enough not to fight the curve. */
                ForEach(0..<3, id: \.self) { i in
                    let y = size.height * CGFloat(i + 1) / 4
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    .stroke(Color.primary.opacity(0.06), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }

                if !util.isEmpty {
                    areaPath(size: size)
                        .fill(LinearGradient(colors: [Color.accentColor.opacity(0.34),
                                                      Color.accentColor.opacity(0.02)],
                                             startPoint: .top, endPoint: .bottom))
                }

                if temp.count > 1 {
                    path(temp, size: size, normalise: { max(0, min(1, ($0 - 30) / 70)) })
                        .stroke(tempTint.opacity(0.9), style: StrokeStyle(lineWidth: 1.2, lineCap: .round,
                                                                         lineJoin: .round, dash: [3, 2.5]))
                }

                if util.count > 1 {
                    path(util, size: size, normalise: { $0 })
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

// ---------------------------------------------------------------- the card

struct DesktopWidgetView: View {
    @ObservedObject var model: DesktopWidgetModel
    /* Subscribed so a slider in Setup redraws the card at once, not on the next tick. */
    @ObservedObject var tuning = GlassTuning.shared
    var onClose: () -> Void = {}
    var onDragStart: () -> Void = {}
    var onDrag: () -> Void = {}
    var onDragEnd: () -> Void = {}
    var onOpen: () -> Void = {}

    @State private var hovering = false
    @State private var dragging = false

    private var identity: GPUInfo? { GPUIdentity.current() }

    private var gpuName: String {
        (identity?.name ?? "NVIDIA GPU")
            .replacingOccurrences(of: "NVIDIA GeForce ", with: "")
    }

    var body: some View {
        let s = model.snapshot
        VStack(alignment: .leading, spacing: Metrics.gap) {
            header(s)
            if s.loaded {
                gauges(s)
                curveCard(s)
                readoutCard(s)
                if let top = s.procList.first { clientRow(top) }
                footer(s)
            } else {
                offline
            }
        }
        .padding(Metrics.outer)
        .frame(width: DesktopWidgetController.width, alignment: .leading)
        .widgetPlate(model.glassStyle)
        .overlay(alignment: .topTrailing) {
            closeButton.opacity(hovering ? 1 : 0)
        }
        /* Fade into the wallpaper while an app window is in front, full colour on the bare desktop. Kept
         * light: a card faded to 45% colour next to the open panel read as a different, paler glass. */
        .saturation(model.dimmed ? 0.85 : 1)
        .opacity(model.dimmed ? 0.92 : 1)
        .animation(.easeInOut(duration: 0.3), value: model.dimmed)
        .onHover { hovering = $0 }
        .contentShape(RoundedRectangle(cornerRadius: CGFloat(GlassTuning.shared.radius), style: .continuous))
        .onTapGesture { onOpen() }
        .contextMenu {
            Button(L("打开面板", "開啟面板", "Open dashboard")) { onOpen() }
            Divider()
            Button(L("隐藏小组件", "隱藏小工具", "Hide widget")) { onClose() }
        }
        /* A dark glass with normal colour ink; the light switch only inks the content white. */
        .environment(\.colorScheme, .dark)
        .whiteInk(tuning.light)
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { _ in
                    if !dragging {
                        dragging = true
                        onDragStart()
                    }
                    onDrag()
                }
                .onEnded { _ in
                    dragging = false
                    onDragEnd()
                }
        )
    }

    // ---- header

    private func header(_ s: Snapshot) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(s.loaded ? Color.green : Color.red)
                        .frame(width: 6, height: 6)
                        .shadow(color: (s.loaded ? Color.green : Color.red).opacity(0.6), radius: 3)
                    Text(L("显卡", "顯卡", "GPU").uppercased())
                        .font(.system(size: 9.5, weight: .semibold))
                        .kerning(0.8)
                        .foregroundStyle(.tertiary)
                }
                Text(gpuName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if s.loaded {
                VStack(alignment: .trailing, spacing: 5) {
                    WidgetPill(text: "P\(s.pstate)", tint: .accentColor)
                    if s.limitMW > 0 {
                        Text(L("上限 ", "上限 ", "cap ") + watts(s.limitMW))
                            .font(.system(size: 8.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.trailing, 18)      // keep the name clear of the hover close button
    }

    private var subtitle: String {
        var parts: [String] = []
        if let identity, !identity.slotLine.isEmpty { parts.append(identity.slotLine) }
        if let metal = MetalInfo.version { parts.append(metal) }
        return parts.isEmpty ? "SMCNvidiaGPU" : parts.joined(separator: "  ·  ")
    }

    // ---- gauges

    private func gauges(_ s: Snapshot) -> some View {
        let powerFraction = s.limitMW > 0 ? Double(s.powerMW) / Double(s.limitMW) : 0
        return HStack(spacing: 8) {
            gauge(L("使用率", "使用率", "Load"), "\(s.util)", "%",
                  Double(s.util) / 100.0, tone(loadColor(Double(s.util) / 100.0)))
            gauge(L("温度", "溫度", "Temp"), s.temp > 0 ? "\(TempUnit.value(s.temp))" : "n/a",
                  s.temp > 0 ? TempUnit.mark : "",
                  Double(max(0, s.temp)) / 100.0, tone(tempColor(s.temp)))
            gauge(L("功耗", "功耗", "Power"), "\(s.powerMW / 1000)", "W",
                  powerFraction, .orange)
        }
    }

    private func gauge(_ title: String, _ value: String, _ unit: String,
                       _ fraction: Double, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            /* Same label weight as a module in the panel: no capitals, no letter spacing. */
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(unit)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            WidgetMeter(fraction: fraction, color: tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Metrics.card)
        .widgetCard(radius: Metrics.tileRadius)
    }

    // ---- curve

    private func curveCard(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("最近四分钟", "最近四分鐘", "Last 4 min"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                legend(L("使用率", "使用率", "load"), .accentColor)
                legend(L("温度", "溫度", "temp"), tone(tempColor(s.temp)))
            }
            WidgetCurve(util: model.utilHistory, temp: model.tempHistory, tempTint: tone(tempColor(s.temp)))
                .frame(height: 44)
        }
        .padding(Metrics.card)
        .widgetCard()
    }

    private func legend(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(text).font(.system(size: 8.5)).foregroundStyle(.tertiary)
        }
    }

    // ---- readings

    private func readoutCard(_ s: Snapshot) -> some View {
        let vramFraction = s.vramTotalMB > 0 ? Double(s.vramUsedMB) / Double(s.vramTotalMB) : 0
        return VStack(alignment: .leading, spacing: 8) {
            row("cpu", L("核心频率", "核心頻率", "Core clock"),
                s.gpcMHz > 0 ? "\(s.gpcMHz) MHz" : "—",
                trailing: s.dramMHz > 0 ? "RAM \(s.dramMHz) MHz" : nil)
            if s.vramTotalMB > 0 {
                row("memorychip", L("显存", "顯存", "VRAM"), "\(s.vramUsedMB) MB",
                    fraction: vramFraction, bar: tone(loadColor(vramFraction)),
                    trailing: "/ \(s.vramTotalMB) MB")
            }
            if s.vramTemp > 0 {
                row("thermometer.medium", L("显存温度", "顯存溫度", "VRAM temp"),
                    "\(TempUnit.value(s.vramTemp)) \(TempUnit.mark)", tint: tone(vramTempColor(s.vramTemp)))
            }
            if !fanText(s).isEmpty {
                row("fanblades", L("风扇", "風扇", "Fans"), fanText(s))
            }
            if s.pcieGen > 0 || s.pcieWidth > 0 {
                row("rectangle.split.3x1", "PCIe", pcieText(s))
            }
            if s.fb + s.enc + s.dec + s.jpg + s.ofa > 0 {
                row("waveform.path.ecg", L("引擎", "引擎", "Engines"),
                    "FB \(s.fb) · ENC \(s.enc) · DEC \(s.dec)")
            }
            row(isThrottling(s.throttle) ? "exclamationmark.triangle" : "checkmark.circle",
                L("降频", "降頻", "Throttle"), throttleText(s.throttle),
                tint: isThrottling(s.throttle) ? .orange : .primary)
        }
        .padding(Metrics.card)
        .widgetCard()
    }

    private func fanText(_ s: Snapshot) -> String {
        let speeds = s.fans.isEmpty ? s.systemFans.map { $0.rpm } : s.fans
        guard !speeds.isEmpty else { return "" }
        return speeds.map { "\($0)" }.joined(separator: " · ") + " RPM"
    }

    private func pcieText(_ s: Snapshot) -> String {
        var parts: [String] = []
        if s.pcieGen > 0 { parts.append("Gen\(s.pcieGen)") }
        if s.pcieWidth > 0 { parts.append("×\(s.pcieWidth)") }
        return parts.joined(separator: " ")
    }

    private func row(_ symbol: String, _ label: String, _ value: String,
                     fraction: Double? = nil, bar: Color = .accentColor,
                     trailing: String? = nil, tint: Color = .primary) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .frame(width: 14)
                .foregroundStyle(.secondary)
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let fraction {
                WidgetMeter(fraction: fraction, color: bar).frame(width: 40)
            }
            if let trailing {
                Text(trailing)
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
        }
    }

    // ---- client & footer

    private func clientRow(_ top: (pid: Int, raw: Int)) -> some View {
        let percent = Double(top.raw) / 100.0
        return HStack(spacing: 7) {
            if let icon = GPUProcess.icon(for: top.pid) {
                Image(nsImage: icon).resizable().frame(width: 14, height: 14)
            } else {
                Image(systemName: "app.dashed").font(.system(size: 10)).frame(width: 14, height: 14)
                    .foregroundStyle(.secondary)
            }
            Text(GPUProcess.name(for: top.pid))
                .font(.system(size: 10.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(String(format: "%.1f%%", percent))
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(percent >= 80 ? Color.red : (percent >= 50 ? Color.orange : Color.secondary))
        }
        .padding(.horizontal, 2)
    }

    private func footer(_ s: Snapshot) -> some View {
        HStack(spacing: 5) {
            Text("SMCNvidiaGPU")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            Text("live \(s.live) · poll \(s.poll) · layout \(s.layout)")
                .font(.system(size: 8.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
    }

    private var offline: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("SMCNvidiaGPU.kext 未加载", "SMCNvidiaGPU.kext 未載入", "SMCNvidiaGPU.kext not loaded"))
                .font(.system(size: 11, weight: .medium))
            Text(L("驱动启动后这里会显示温度、功耗、频率、风扇和降频原因。",
                   "驅動啟動後這裡會顯示溫度、功耗、頻率、風扇和降頻原因。",
                   "Once the driver is running, temperature, power, clocks, fans and throttle reasons appear here."))
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Metrics.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetCard()
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .frame(width: 17, height: 17)
                .background(Circle().fill(Color.primary.opacity(0.10)))
                .foregroundStyle(.secondary)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(9)
        .help(L("隐藏小组件", "隱藏小工具", "Hide widget"))
    }
}

// ---------------------------------------------------------------- off-screen render

/// Draws the widget into a PNG, used by --widget-png to check the layout from a terminal. The history is
/// synthetic (a slow wave around the real reading) because a fresh process has not sampled anything yet;
/// everything else is the live snapshot.
@MainActor
func renderDesktopWidget(to path: String, dimmed: Bool = false) -> Bool {
    UIFlags.glass = false      // ImageRenderer draws plain fills instead of the glass effect
    let model = DesktopWidgetModel()
    let snapshot = readSnapshot()
    model.ingest(snapshot)
    model.dimmed = dimmed
    for i in 0..<DesktopWidgetModel.capacity {
        let phase = Double(i) / Double(DesktopWidgetModel.capacity) * 4 * Double.pi
        let wave = (sin(phase) * 0.5 + 0.5) * 55 + 8
        model.append(utilPercent: min(99, max(1, wave)), temp: Double(snapshot.temp) + sin(phase / 2) * 4)
    }
    let view = DesktopWidgetView(model: model).frame(width: DesktopWidgetController.width)
    let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
    renderer.scale = 2
    guard let image = renderer.nsImage,
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("render failed")
        return false
    }
    do {
        try png.write(to: URL(fileURLWithPath: path))
        print("rendered: \(path) (\(Int(image.size.width))x\(Int(image.size.height)))")
        return true
    } catch {
        print("write failed: \(error)")
        return false
    }
}
