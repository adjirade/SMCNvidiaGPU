// NotchOverlay.swift — the notch-style HUD shown while a face is scanned (lock screen and sudo).
//
// Idea and window plumbing follow Glance (github.com/jonnyoo/glance, MIT): a borderless, click-through
// NSPanel above the shielding level, placed in an elevated SkyLight space while the screen is locked so
// it shows over the real lock screen too (private API; if it fails to load the HUD still shows when
// unlocked and the lock-screen HUD is simply skipped).
//
// Our version: a small frosted-glass notch attached to the top edge of the screen. It starts as a narrow
// notch, grows taller and wider with a pulsing face scanner, then shows a green check or a red cross.

import AppKit
import CoreGraphics
import SwiftUI

// ---------------------------------------------------------------- lock-screen visibility

/// Private SkyLight window-server call, adapted from Lakr233/SkyLightWindow (MIT). Returns nil when
/// the framework or a symbol is missing, so the caller falls back to normal windows.
final class NotchSkyLight {
    static let shared: NotchSkyLight? = NotchSkyLight()

    private typealias FMainConnectionID = @convention(c) () -> Int32
    private typealias FSpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias FSpaceSetAbsoluteLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias FShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias FSpaceAddRemove = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32
    private typealias FRemoveWindows = @convention(c) (Int32, CFArray, CFArray) -> Int32

    private let connection: Int32
    private let space: Int32
    private let addAndRemove: FSpaceAddRemove
    private let removeWindows: FRemoveWindows

    private init?() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW),
              let mainSym = dlsym(handle, "SLSMainConnectionID"),
              let createSym = dlsym(handle, "SLSSpaceCreate"),
              let levelSym = dlsym(handle, "SLSSpaceSetAbsoluteLevel"),
              let showSym = dlsym(handle, "SLSShowSpaces"),
              let addSym = dlsym(handle, "SLSSpaceAddWindowsAndRemoveFromSpaces"),
              let removeSym = dlsym(handle, "SLSRemoveWindowsFromSpaces") else { return nil }

        let mainConnectionID = unsafeBitCast(mainSym, to: FMainConnectionID.self)
        let spaceCreate = unsafeBitCast(createSym, to: FSpaceCreate.self)
        let setAbsoluteLevel = unsafeBitCast(levelSym, to: FSpaceSetAbsoluteLevel.self)
        let showSpaces = unsafeBitCast(showSym, to: FShowSpaces.self)
        addAndRemove = unsafeBitCast(addSym, to: FSpaceAddRemove.self)
        removeWindows = unsafeBitCast(removeSym, to: FRemoveWindows.self)

        connection = mainConnectionID()
        /* The 1 flag matters: other values make Finder draw desktop icons into this space. */
        space = spaceCreate(connection, 1, 0)
        /* 400 is the level Notification Center itself uses on the lock screen. */
        _ = setAbsoluteLevel(connection, space, 400)
        _ = showSpaces(connection, [space] as CFArray)
    }

    /// Put the window into the elevated space. Only while the screen is really locked.
    func delegate(_ window: NSWindow) {
        _ = addAndRemove(connection, space, [window.windowNumber] as CFArray, 7)
    }

    /// Take it back out; otherwise the window would stay in that space after unlock.
    func undelegate(_ window: NSWindow) {
        _ = removeWindows(connection, [window.windowNumber] as CFArray, [space] as CFArray)
    }
}

// ---------------------------------------------------------------- settings helpers

/// Read a notch dimension from UserDefaults without touching NotchHUDController (avoids init cycles).
private func notchSetting(_ key: String, _ defaultValue: Double) -> CGFloat {
    if UserDefaults.standard.object(forKey: key) == nil { return CGFloat(defaultValue) }
    return CGFloat(UserDefaults.standard.double(forKey: key))
}

// ---------------------------------------------------------------- geometry

struct NotchGeometry {
    let closed: CGSize
    let open: CGSize
    let isPhysicalNotch: Bool
    let topGap: CGFloat

    /// A notch attached to the top edge of the display, like the camera housing on a MacBook.
    static var fallback: NotchGeometry {
        NotchGeometry(closed: CGSize(width: notchSetting("notchClosedWidth", 152),
                                     height: notchSetting("notchClosedHeight", 24)),
                     open: CGSize(width: notchSetting("notchOpenWidth", 240),
                                  height: notchSetting("notchOpenHeight", 48)),
                     isPhysicalNotch: false, topGap: 0)
    }

    static func forScreen(_ screen: NSScreen) -> NotchGeometry {
        if screen.safeAreaInsets.top > 0 {
            /* A real camera notch: rest against the top edge with the same width as the housing. */
            let left = screen.auxiliaryTopLeftArea?.width ?? 0
            let right = screen.auxiliaryTopRightArea?.width ?? 0
            let width = screen.frame.width - left - right
            let height = screen.safeAreaInsets.top
            return NotchGeometry(closed: CGSize(width: width, height: height),
                                 open: CGSize(width: max(width, notchSetting("notchOpenWidth", 240)),
                                              height: height + notchSetting("notchOpenHeight", 48) - notchSetting("notchClosedHeight", 24)),
                                 isPhysicalNotch: true, topGap: 0)
        }
        return fallback
    }
}

// ---------------------------------------------------------------- window

final class NotchHUDWindow: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        /* A panel normally hides when its app is not active. During sudo the front app is Terminal,
         * so the HUD must stay on screen while our app is in the background. */
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// ---------------------------------------------------------------- controller

final class NotchHUDController: ObservableObject {
    static let shared = NotchHUDController()

    enum Phase: Equatable { case collapsed, scanning, success, failure }

    @Published private(set) var phase: Phase = .collapsed
    @Published private(set) var title = ""
    @Published private(set) var geometry = NotchGeometry.fallback

    /// Setting: draw the notch HUD while scanning (default on).
    var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "notchOverlayEnabled") == nil { return true }
            return UserDefaults.standard.bool(forKey: "notchOverlayEnabled")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "notchOverlayEnabled")
            objectWillChange.send()
            if !newValue { hideImmediately() }
        }
    }

    /// User-tunable notch dimensions and look (stored in UserDefaults).
    private func notchDefault(_ key: String, _ value: Double) -> CGFloat { notchSetting(key, value) }
    var notchClosedWidth: CGFloat {
        get { notchDefault("notchClosedWidth", 152) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchClosedWidth"); objectWillChange.send(); previewIdle() }
    }
    var notchClosedHeight: CGFloat {
        get { notchDefault("notchClosedHeight", 24) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchClosedHeight"); objectWillChange.send(); previewIdle() }
    }
    var notchOpenWidth: CGFloat {
        get { notchDefault("notchOpenWidth", 240) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchOpenWidth"); objectWillChange.send(); previewNotch() }
    }
    var notchOpenHeight: CGFloat {
        get { notchDefault("notchOpenHeight", 48) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchOpenHeight"); objectWillChange.send(); previewNotch() }
    }
    var notchTopRadiusClosed: CGFloat {
        get { notchDefault("notchTopRadiusClosed", 8) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchTopRadiusClosed"); objectWillChange.send(); previewIdle() }
    }
    var notchTopRadiusOpen: CGFloat {
        get { notchDefault("notchTopRadiusOpen", 12) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchTopRadiusOpen"); objectWillChange.send(); previewIdle() }
    }
    var notchBottomRadiusClosed: CGFloat {
        get { notchDefault("notchBottomRadiusClosed", 12) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchBottomRadiusClosed"); objectWillChange.send(); previewIdle() }
    }
    var notchBottomRadiusOpen: CGFloat {
        get { notchDefault("notchBottomRadiusOpen", 18) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "notchBottomRadiusOpen"); objectWillChange.send(); previewIdle() }
    }
    var notchSmoke: Double {
        get { if UserDefaults.standard.object(forKey: "notchSmoke") == nil { return 0.35 } ; return UserDefaults.standard.double(forKey: "notchSmoke") }
        set { UserDefaults.standard.set(newValue, forKey: "notchSmoke"); objectWillChange.send(); previewNotch() }
    }
    var notchHighlight: Double {
        get { if UserDefaults.standard.object(forKey: "notchHighlight") == nil { return 0.28 } ; return UserDefaults.standard.double(forKey: "notchHighlight") }
        set { UserDefaults.standard.set(newValue, forKey: "notchHighlight"); objectWillChange.send(); previewNotch() }
    }

    private var window: NotchHUDWindow?
    private var hideTask: DispatchWorkItem?
    private var delegated = false
    private var locked = false

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.screenParametersChanged() }
    }

    var isVisible: Bool { window?.isVisible ?? false }

    var windowSize: CGSize {
        /* Generous fixed size so notch size changes in settings never clip the window. */
        CGSize(width: 360, height: 96)
    }

    private func makeWindow() -> NotchHUDWindow {
        if let window { return window }
        let w = NotchHUDWindow(contentRect: NSRect(origin: .zero, size: windowSize))
        w.contentView = NSHostingView(rootView: NotchHUDView(model: self))
        window = w
        return w
    }

    /// The screen to draw the notch on. `NSScreen.main` can be nil for an accessory app with no key window
    /// (sudo, lock screen), which used to leave the panel at (0, 0) or skip placing it entirely.
    private func notchScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let under = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return under
        }
        /* Lock screen: prefer the built-in display (the one with the camera notch) when present. */
        if let builtIn = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) { return builtIn }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func place(_ window: NSWindow) {
        guard let screen = notchScreen() else { return }
        geometry = NotchGeometry.forScreen(screen)
        let size = windowSize
        /* The window's top edge must sit exactly on the top edge of that display. */
        window.setFrame(NSRect(x: screen.frame.midX - size.width / 2,
                               y: screen.frame.maxY - size.height,
                               width: size.width, height: size.height), display: true)
    }

    private func repositionIfVisible() {
        guard let window, window.isVisible else { return }
        place(window)
    }

    /// Screen resolution or arrangement changed (lock screen, display wake): stay glued to the top edge.
    func screenParametersChanged() {
        DispatchQueue.main.async { [weak self] in self?.repositionIfVisible() }
    }

    /// Show the HUD in scanning state. `locked` means the screen is locked, so the window also joins the
    /// elevated SkyLight space to draw over the lock screen.
    func scanning(title: String, detail: String, locked: Bool) {
        FaceLog.write("notch: scanning title=\(title) locked=\(locked) enabled=\(enabled)")
        guard enabled else { return }
        hideTask?.cancel()
        hideTask = nil
        let window = makeWindow()
        self.title = title
        self.locked = locked
        /* Raise the window above the menu bar and any app window during a scan. */
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        let wasVisible = window.isVisible
        /* Always re-place: the screen can change between scans, and a hidden window was never positioned. */
        place(window)
        if !wasVisible {
            window.orderFrontRegardless()
            if locked && !delegated {
                let sky = NotchSkyLight.shared
                sky?.delegate(window)
                delegated = sky != nil
            }
            phase = .collapsed
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.isVisible == true else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { self.phase = .scanning }
            }
        } else {
            /* Already on screen (e.g. live preview while tuning): update size/shape smoothly. */
            withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
                if phase != .scanning { phase = .scanning }
            }
            window.orderFrontRegardless()
            if locked && !delegated {
                let sky = NotchSkyLight.shared
                sky?.delegate(window)
                delegated = sky != nil
            } else if !locked && delegated {
                NotchSkyLight.shared?.undelegate(window)
                delegated = false
            }
        }
        FaceLog.write("notch: screen=\(notchScreen()?.frame ?? .zero) window frame=\(window.frame) visible=\(window.isVisible)")
    }

    /// Show the result briefly, then collapse and hide.
    func finish(success: Bool) {
        guard let window, window.isVisible, phase == .scanning || phase == .success || phase == .failure else { return }
        hideTask?.cancel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) {
            phase = success ? .success : .failure
        }
        let task = DispatchWorkItem { [weak self] in self?.collapse() }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (success ? 2.2 : 2.4), execute: task)
    }

    private func collapse() {
        guard let window, window.isVisible else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 1.0)) { phase = .collapsed }
        let task = DispatchWorkItem { [weak self] in self?.hideNow() }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: task)
    }

    /// Show the notch briefly as a live preview while settings are being adjusted.
    func previewNotch() {
        FaceLog.write("notch: previewNotch called enabled=\(enabled)")
        guard enabled else { FaceLog.write("notch: preview skipped (disabled)"); return }
        scanning(title: "Preview", detail: "", locked: false)
        hideTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.title == "Preview" else { return }
            self.hideImmediately()
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: task)
    }

    /// Show the notch in its idle (collapsed) size as a live preview.
    func previewIdle() {
        FaceLog.write("notch: previewIdle called enabled=\(enabled)")
        guard enabled else { return }
        hideTask?.cancel()
        hideTask = nil
        let window = makeWindow()
        title = "Idle"
        locked = false
        place(window)
        withAnimation(.spring(response: 0.16, dampingFraction: 0.88)) {
            phase = .collapsed
        }
        window.orderFrontRegardless()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.title == "Idle" else { return }
            self.hideImmediately()
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: task)
    }

    /// Screen unlocked or scan cancelled: take the HUD away at once.
    func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        if let window {
            FaceLog.write("notch: hideImmediately delegated=\(delegated) visible=\(window.isVisible)")
            if delegated { NotchSkyLight.shared?.undelegate(window); delegated = false }
            if window.isVisible { window.orderOut(nil) }
        }
        phase = .collapsed
    }

    private func hideNow() {
        if delegated, let window { NotchSkyLight.shared?.undelegate(window); delegated = false }
        if let window, window.isVisible { window.orderOut(nil) }
        phase = .collapsed
    }

    /// Off-screen render helper for --notch-png: set a phase without showing the window.
    func setPreview(_ state: String) {
        title = state == "sudo" ? "Approving sudo" : "Unlocking…"
        switch state {
        case "success": phase = .success
        case "failure": phase = .failure
        case "collapsed": phase = .collapsed
        default: phase = .scanning
        }
    }

    /// Draws the HUD in one state over a plain backdrop to a PNG (layout check from a terminal).
    @MainActor
    func renderPreview(to path: String) -> Bool {
        let size = windowSize
        let view = ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.30), Color(red: 0.06, green: 0.08, blue: 0.13)],
                           startPoint: .top, endPoint: .bottom)
            NotchHUDView(model: self)
        }
        .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("rendered: \(path) (\(Int(image.size.width))x\(Int(image.size.height)))")
            return true
        } catch { return false }
    }
}

// ---------------------------------------------------------------- view

private let notchGreen = Color(red: 0.24, green: 0.88, blue: 0.47)
private let notchRed = Color(red: 1.0, green: 0.38, blue: 0.34)

/// The frosted glass itself: a visual effect view that blurs whatever is behind the window.
private struct GlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.state = .active
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct NotchHUDView: View {
    @ObservedObject var model: NotchHUDController
    @State private var pulse = false

    private func size(for geo: NotchGeometry) -> CGSize {
        switch model.phase {
        case .collapsed: return geo.closed
        case .scanning:  return geo.open
        case .success:   return CGSize(width: min(geo.open.width, geo.isPhysicalNotch ? geo.open.width : 184), height: geo.open.height)
        case .failure:   return CGSize(width: min(geo.open.width, geo.isPhysicalNotch ? geo.open.width : 196), height: geo.open.height)
        }
    }

    var body: some View {
        let geo = model.geometry
        let panelSize = size(for: geo)
        let collapsed = model.phase == .collapsed
        let topRadius = collapsed ? model.notchTopRadiusClosed : model.notchTopRadiusOpen
        let bottomRadius = collapsed ? model.notchBottomRadiusClosed : model.notchBottomRadiusOpen
        let shape = NotchShape(topRadius: topRadius, bottomRadius: bottomRadius)
        ZStack(alignment: .top) {
            Color.clear
            panelContent
                .frame(width: panelSize.width, height: panelSize.height)
                /* Frosted glass, then a thin smoke tint and a fine light rim like system glass. */
                .background(Color.black.opacity(model.notchSmoke))
                .background(GlassBackdrop())
                .overlay {
                    shape.fill(LinearGradient(colors: [Color.white.opacity(model.notchHighlight),
                                                      Color.white.opacity(model.notchHighlight * 0.22),
                                                      Color.clear],
                                              startPoint: .top, endPoint: .bottom))
                }
                .clipShape(shape)
                .shadow(color: Color.black.opacity(0.22), radius: 10, y: 4)
                .shadow(color: Color.white.opacity(0.06), radius: 1, y: -1)
                .padding(.top, geo.topGap)
                .animation(.spring(response: 0.16, dampingFraction: 0.88), value: panelSize)
                .animation(.spring(response: 0.42, dampingFraction: 0.78), value: model.phase)
        }
        .frame(width: model.windowSize.width, height: model.windowSize.height, alignment: .top)
        .onAppear { pulse = model.phase == .scanning }
        .onChange(of: model.phase) { phase in pulse = (phase == .scanning) }
    }

    @ViewBuilder
    private var panelContent: some View {
        switch model.phase {
        case .collapsed:
            if model.title == "Idle" {
                Text("Idle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                EmptyView()
            }
        case .scanning:
            HStack(spacing: 8) {
                ScannerGlyph(pulse: pulse)
                    .frame(width: 14, height: 14)
                Text(model.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .transition(.opacity)
        case .success:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(notchGreen)
                Text("Unlocked")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .transition(.opacity)
        case .failure:
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(notchRed)
                Text("Try again")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .transition(.opacity)
        }
    }
}

/// The notch silhouette: concave flares into the top edge and rounded bottom corners, like the camera
/// housing on a MacBook (geometry after Glance's NotchShape, MIT).
private struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let top = max(0, min(topRadius, rect.width / 2))
        let bottom = max(0, min(bottomRadius, min(rect.width / 2 - top, rect.height - top)))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        /* Top-left flare: concave curve into the screen edge. */
        path.addQuadCurve(to: CGPoint(x: rect.minX + top, y: rect.minY + top),
                          control: CGPoint(x: rect.minX + top, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + top, y: rect.maxY - bottom))
        path.addQuadCurve(to: CGPoint(x: rect.minX + top + bottom, y: rect.maxY),
                          control: CGPoint(x: rect.minX + top, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - top - bottom, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - top, y: rect.maxY - bottom),
                          control: CGPoint(x: rect.maxX - top, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY + top))
        /* Top-right flare. */
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                          control: CGPoint(x: rect.maxX - top, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

/// The small scanning glyph: a face outline with a soft pulsing ring.
private struct ScannerGlyph: View {
    var pulse: Bool
    @State private var animating = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(notchGreen.opacity(0.8), lineWidth: 1.2)
                .scaleEffect(animating ? 1.25 : 0.8)
                .opacity(animating ? 0.0 : 0.8)
                .animation(pulse ? .easeOut(duration: 1.3).repeatForever(autoreverses: false) : .default, value: animating)
            Image(systemName: "faceid")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(notchGreen)
        }
        .onAppear { animating = pulse }
        .onChange(of: pulse) { on in
            animating = false
            if on { DispatchQueue.main.async { animating = true } }
        }
    }
}
