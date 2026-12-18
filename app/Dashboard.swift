// Dashboard.swift — the panel, built like Control Center: a row of glass buttons to switch section, then a
// stack of glass modules. Every module is one squircle of glass with a light rim and a soft shadow; the panel
// itself is the only big glass sheet, and the modules are small pieces of glass floating on it.
//
// Values are pushed in by MonitorModel, which the app delegate refreshes on the same 2 s tick that drives the
// menu bar readout, so nothing here polls on its own.

import AppKit
import IOKit
import SwiftUI
import UserNotifications

// ---------------------------------------------------------------- upgrades

/// How much history the graphs show. Samples arrive every 2 s, so a window is twice its number of samples;
/// the buffer keeps the longest window and each card slices the part it needs.
enum GraphRange: Int, CaseIterable, Identifiable {
    case minute = 60, five = 300, fifteen = 900

    var id: Int { rawValue }
    var seconds: Int { rawValue }
    var samples: Int { rawValue / 2 }
    static let maxSamples = GraphRange.fifteen.samples

    var shortTitle: String {
        switch self {
        case .minute:  return L("1 分", "1 分", "1 min")
        case .five:    return L("5 分", "5 分", "5 min")
        case .fifteen: return L("15 分", "15 分", "15 min")
        }
    }

    var title: String {
        switch self {
        case .minute:  return L("最近一分钟", "最近一分鐘", "Last minute")
        case .five:    return L("最近五分钟", "最近五分鐘", "Last 5 minutes")
        case .fifteen: return L("最近十五分钟", "最近十五分鐘", "Last 15 minutes")
        }
    }

    private static let key = "graphRange"

    static func load() -> GraphRange {
        GraphRange(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .minute
    }

    func save() { UserDefaults.standard.set(rawValue, forKey: GraphRange.key) }
}

/// One-click presets. Each one sets the three things a laptop needs together: the CPU power profile, the
/// keyboard light and which readings the menu bar keeps.
enum PerformancePreset: String, CaseIterable, Identifiable {
    case game, balanced, silent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .game:     return L("游戏", "遊戲", "Game")
        case .balanced: return L("均衡", "均衡", "Balanced")
        case .silent:   return L("安静", "安靜", "Silent")
        }
    }

    var detail: String {
        switch self {
        case .game:     return L("CPU 加速 · 灯全亮", "CPU 加速 · 燈全亮", "CPU boost · full light")
        case .balanced: return L("CPU 标准 · 灯常亮", "CPU 標準 · 燈常亮", "CPU normal · steady light")
        case .silent:   return L("CPU 保守 · 灯调暗", "CPU 保守 · 燈調暗", "CPU safeguard · dim light")
        }
    }

    var symbol: String {
        switch self {
        case .game:     return "gamecontroller.fill"
        case .balanced: return "circle.lefthalf.filled"
        case .silent:   return "moon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .game:     return .orange
        case .balanced: return .blue
        case .silent:   return .teal
        }
    }

    /// Index into CPUStatus.profileNames: 0 normal, 1 boost, 2 safeguard.
    var cpuProfile: Int {
        switch self {
        case .game:     return 1
        case .balanced: return 0
        case .silent:   return 2
        }
    }

    var effect: LightEffect {
        switch self {
        case .game:     return .breath
        case .balanced: return .steady
        case .silent:   return .steady
        }
    }

    var brightness: Double {
        switch self {
        case .game:     return 1.0
        case .balanced: return 0.8
        case .silent:   return 0.35
        }
    }

    /// Menu bar fields the preset switches on; every other field stays as the user set it.
    var barFields: [String] {
        switch self {
        case .game:     return ["showTemp", "showUtil", "showCPULoad", "showCPUTemp"]
        case .balanced: return ["showTemp", "showUtil", "showCPULoad"]
        case .silent:   return ["showTemp", "showCPUTemp"]
        }
    }

    private static let key = "lastPreset"

    static func load() -> PerformancePreset? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        return PerformancePreset(rawValue: raw)
    }

    func save() { UserDefaults.standard.set(rawValue, forKey: PerformancePreset.key) }
}

/// Temperature and throttling banners. The rule is a plain function, so `--alert-test` can check it without
/// a notification centre or a hot card.
enum TempAlert {
    static let thresholdKey = "tempAlertCelsius"
    static let throttleKey = "tempAlertThrottle"
    static let cooldown: TimeInterval = 300

    /// 0 means the temperature alert is switched off.
    static var threshold: Int {
        (UserDefaults.standard.object(forKey: thresholdKey) as? NSNumber)?.intValue ?? 0
    }

    static var throttleEnabled: Bool { UserDefaults.standard.bool(forKey: throttleKey) }

    /// True when the card is at or above the limit and the last banner is older than the cooldown, so a hot
    /// GPU cannot post one notification every two seconds.
    static func shouldFire(temp: Int, threshold: Int, last: Date, now: Date,
                           cooldown: TimeInterval = TempAlert.cooldown) -> Bool {
        guard threshold > 0, temp >= threshold else { return false }
        return now.timeIntervalSince(last) >= cooldown
    }

    static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    static func requestAuthorization(_ done: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { done(granted) }
        }
    }
}

// ---------------------------------------------------------------- model

final class MonitorModel: ObservableObject {
    @Published var snapshot = Snapshot()
    @Published var cpu = CPUStatus()
    @Published var system = SystemSnapshot()
    @Published var light = LightConfig.load()
    @Published var lightAvailable = false
    @Published var lightMessage: String?
    @Published var lightOK = false
    @Published var cleanable: Int64 = -1
    @Published var cleanCount = 0
    @Published var cleanGroups: [(title: String, bytes: Int64)] = []
    @Published var scanning = false
    @Published var loginEnabled = LoginItem.isEnabled
    @Published var graphRange = GraphRange.load()
    @Published var preset: PerformancePreset? = PerformancePreset.load()
    @Published var presetMessage: String?
    @Published var tempAlertCelsius = TempAlert.threshold
    @Published var throttleAlertOn = TempAlert.throttleEnabled
    /// Off while a PNG is rendered: a notification must never come from an off-screen check.
    var alertsEnabled = true

    /// The last minute of readings, one sample per refresh: the graphs on the Overview use them.
    @Published var loadHistory: [Double] = []
    @Published var cpuHistory: [Double] = []
    @Published var tempHistory: [Double] = []

    /// Set by PanelController when the panel opens, so the Clean tab can reach the app's own actions.
    weak var app: AppDelegate?
    /// Set once an apply succeeded, so quitting only hands the keyboard back when we actually took it.
    private(set) var lightTouched = false
    private var probedLighting = false

    init() {
        migrateOldLightingConfig()
        normalizeZones()
    }

    /// The old SmcMonitor app kept the same profile under its own bundle id; take it over the first time
    /// this app runs so the keyboard does not switch back to the default blue.
    private func migrateOldLightingConfig() {
        let defaults = UserDefaults.standard
        guard defaults.data(forKey: LightConfig.defaultsKey) == nil,
              let old = UserDefaults(suiteName: "com.nullmoth.SmcMonitor")?.data(forKey: LightConfig.defaultsKey),
              let config = try? JSONDecoder().decode(LightConfig.self, from: old) else { return }
        config.save()
        light = config
    }

    func refresh() {
        snapshot = readSnapshot()
        cpu = CPUStatus.read()
        system = SystemStats.shared.read()
        if !probedLighting {
            probedLighting = true
            lightAvailable = MysticLight.shared.isAvailable
        }
        /* Seeded with the first reading so the graphs start flat at the current value instead of staying
         * empty for a minute; after that every refresh adds one sample and the window slides. */
        if loadHistory.isEmpty {
            loadHistory = Array(repeating: Double(snapshot.util), count: 30)
            cpuHistory = Array(repeating: system.cpuLoad * 100, count: 30)
            tempHistory = Array(repeating: Double(max(1, snapshot.temp)), count: 30)
        }
        loadHistory.append(Double(max(0, snapshot.util)))
        cpuHistory.append(max(0, system.cpuLoad * 100))
        /* A card that reports no temperature sends 0. Repeating the last good sample keeps the line honest
         * instead of dropping it to the floor every other tick. */
        tempHistory.append(snapshot.temp > 0 ? Double(snapshot.temp) : (tempHistory.last ?? 40))
        for key in [\MonitorModel.loadHistory, \MonitorModel.cpuHistory, \MonitorModel.tempHistory] {
            var values = self[keyPath: key]
            let limit = GraphRange.maxSamples
            if values.count > limit { values.removeFirst(values.count - limit) }
            self[keyPath: key] = values
        }
        if alertsEnabled { checkAlerts() }
    }

    // ---- graphs

    /// The samples inside the chosen window. Two seconds per sample is the refresh tick.
    private func window(_ values: [Double]) -> [Double] {
        let count = max(2, graphRange.samples)
        return values.count > count ? Array(values.suffix(count)) : values
    }

    var loadWindow: [Double] { window(loadHistory) }
    var cpuWindow: [Double] { window(cpuHistory) }
    var tempWindow: [Double] { window(tempHistory) }

    func setGraphRange(_ range: GraphRange) {
        graphRange = range
        range.save()
    }

    // ---- presets

    /// Applies one preset: CPU profile, keyboard light and menu bar fields. A part is skipped when this
    /// machine cannot do it, and the card says which parts were applied.
    func apply(_ preset: PerformancePreset) {
        var done: [String] = []
        if cpu.writable, CPUStatus.setProfile(preset.cpuProfile) {
            done.append(L("CPU", "CPU", "CPU"))
        }
        if lightAvailable {
            light.effect = preset.effect.rawValue
            light.brightness = preset.brightness
            applyLighting()
            if lightOK { done.append(L("灯效", "燈效", "light")) }
        }
        for key in preset.barFields { setOption(key, true) }
        app?.applyBarOptions()
        preset.save()
        self.preset = preset
        refresh()
        presetMessage = done.isEmpty
            ? L("这台机器没有可设置的部件", "這台機器沒有可設定的部件",
                "Nothing on this machine could be set")
            : L("已应用：", "已套用：", "Applied: ") + done.joined(separator: " · ")
    }

    // ---- alerts

    private var lastTempAlert = Date.distantPast
    private var lastThrottleAlert = Date.distantPast
    private var wasThrottling = false

    /// 0 switches the temperature alert off.
    func setTempAlert(_ celsius: Int) {
        tempAlertCelsius = celsius
        UserDefaults.standard.set(celsius, forKey: TempAlert.thresholdKey)
        guard celsius > 0 else { return }
        TempAlert.requestAuthorization { _ in }
    }

    func setThrottleAlert(_ on: Bool) {
        throttleAlertOn = on
        UserDefaults.standard.set(on, forKey: TempAlert.throttleKey)
        guard on else { return }
        TempAlert.requestAuthorization { _ in }
    }

    private func checkAlerts() {
        let now = Date()
        if TempAlert.shouldFire(temp: snapshot.temp, threshold: tempAlertCelsius,
                                last: lastTempAlert, now: now) {
            lastTempAlert = now
            TempAlert.notify(
                title: L("GPU 温度 \(snapshot.temp) °C", "GPU 溫度 \(snapshot.temp) °C",
                         "GPU at \(snapshot.temp) °C"),
                body: L("已超过设定的 \(tempAlertCelsius) °C 上限。",
                        "已超過設定的 \(tempAlertCelsius) °C 上限。",
                        "Above the \(tempAlertCelsius) °C limit you set."))
        }
        let throttling = isThrottling(snapshot.throttle)
        if throttleAlertOn, throttling, !wasThrottling,
           now.timeIntervalSince(lastThrottleAlert) >= TempAlert.cooldown {
            lastThrottleAlert = now
            TempAlert.notify(title: L("GPU 正在降频", "GPU 正在降頻", "GPU is throttling"),
                             body: throttleText(snapshot.throttle))
        }
        wasThrottling = throttling
    }

    /// A saved profile can carry fewer than four zones after an edit by hand; the UI indexes 0..<4.
    private func normalizeZones() {
        while light.zones.count < 4 {
            light.zones.append(LightZone(id: light.zones.count, on: true, color: RGB.iceBlue))
        }
        if light.zones.count > 4 { light.zones = Array(light.zones.prefix(4)) }
    }

    // ---- lighting

    func applyLighting() {
        light.save()
        switch MysticLight.shared.apply(light) {
        case .success(let message):
            lightMessage = message
            lightOK = true
            lightTouched = true
        case .failure(let error):
            lightMessage = error.localizedDescription
            lightOK = false
        }
    }

    func restoreLighting() {
        let ok = MysticLight.shared.restoreFromFlash()
        lightMessage = ok
            ? L("键盘已交回控制器里保存的设置", "鍵盤已交回控制器裡儲存的設定",
                "Keyboard handed back to the profile saved in the controller")
            : L("无法恢复：找不到控制器", "無法復原：找不到控制器", "Could not restore: controller not found")
        lightOK = ok
        if ok { lightTouched = false }
    }

    func applySavedLightingAtLaunch() {
        let auto = UserDefaults.standard.object(forKey: "lightAutoApply") == nil
            ? true
            : UserDefaults.standard.bool(forKey: "lightAutoApply")
        guard auto, MysticLight.shared.isAvailable else { return }
        if case .success = MysticLight.shared.apply(light) {
            lightTouched = true
            lightMessage = L("启动时已应用已保存的灯效", "啟動時已套用已儲存的燈效", "Saved lighting applied at launch")
            lightOK = true
        }
    }

    // ---- cpu

    func setProfile(_ index: Int) {
        guard CPUStatus.setProfile(index) else { NSSound.beep(); return }
        refresh()
    }

    // ---- cleaner

    func scanCleanable() {
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let groups = Cleaner.scanJunk()
            let bytes = groups.reduce(0) { $0 + $1.bytes }
            let count = groups.reduce(0) { $0 + $1.items.count }
            /* Biggest first, and never more than five rows: the panel shows what the cleaner found, not the
             * whole report (the list window still shows every item). */
            let summary = groups
                .map { (title: $0.title, bytes: $0.bytes) }
                .sorted { $0.bytes > $1.bytes }
                .prefix(5)
                .map { $0 }
            DispatchQueue.main.async {
                self.cleanable = bytes
                self.cleanCount = count
                self.cleanGroups = summary
                self.scanning = false
            }
        }
    }

    // ---- menu bar options

    func option(_ key: String) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil {
            return key != "showFan" && key != "showNet"
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    func setOption(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        app?.applyBarOptions()
    }

    func toggleLoginItem() {
        if LoginItem.isEnabled { LoginItem.disable() } else { _ = LoginItem.enable() }
        loginEnabled = LoginItem.isEnabled
        app?.rebuildOptionMenus()
    }
}

// ---------------------------------------------------------------- design system

/// The panel draws its own liquid-glass sheet (macOS 26). ImageRenderer cannot capture a glass effect, so the
/// off-screen layout check turns it off and uses plain fills instead — the frames and paddings are identical.
enum UIFlags {
    static var glass = true
}

/// The panel has one size, and the controller, the layout and the PNG check all read it here.
enum PanelSize {
    static let width: CGFloat = 560
    static let height: CGFloat = 720
}

/// One spacing scale for the whole panel. Every gap is a multiple of the same 2 pt step: panel inset, gap
/// between modules, padding inside a module, gap between rows.
enum Metrics {
    static let outer: CGFloat = 16        // legacy name used by the desktop widget
    static let gap: CGFloat = 10
    static let section: CGFloat = 12      // legacy name used by the desktop widget
    static let card: CGFloat = 14
    static let row: CGFloat = 9
    static let radius: CGFloat = 28       // the panel; every module is concentric with it
    static let cardRadius: CGFloat = 22
    static let tileRadius: CGFloat = 15
    static let sidebar: CGFloat = 150     // legacy, kept so old callers still compile
}

/// The name the Mac shows in Sharing: the header names the whole machine, not only the card inside it.
enum Computer {
    static var name: String {
        if let local = Host.current().localizedName, !local.isEmpty { return local }
        return ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
    }
}

/// The look of the glass, tuned live from Setup → Liquid glass.
///
/// The panel and the widget draw their plates themselves, so the whole look is four numbers: how dark the
/// panel sheet is, how strong the veil under a module is, how strong the widget plate is, and how round the
/// corners are. Both surfaces read this object, so one slider moves both at once, and every value is kept in
/// UserDefaults so it survives a restart.
final class GlassTuning: ObservableObject {
    static let shared = GlassTuning()

    enum Defaults {
        static let panel = 0.55
        static let card = 0.055
        static let widget = 0.55
        static let radius = 28.0
        static let blur = true
        static let strongBlur = true
        static let light = true
        static let liquid = true
    }

    /// Apple's own Liquid Glass (`NSGlassEffectView`) exists from macOS 26 on.
    static let liquidAvailable: Bool = {
        if #available(macOS 26.0, *) { return true }
        return false
    }()

    @Published var panel: Double { didSet { save(panel, "glassPanel"); changed() } }
    @Published var card: Double { didSet { save(card, "glassCard"); changed() } }
    @Published var widget: Double { didSet { save(widget, "glassWidget"); changed() } }
    @Published var radius: Double { didSet { save(radius, "glassRadius"); changed() } }
    /// Frost the wallpaper behind the glass. Without it the sheet can only be a flat veil, which over a dark
    /// wallpaper reads as a dark box.
    @Published var blur: Bool { didSet { UserDefaults.standard.set(blur, forKey: "glassBlur"); changed() } }
    /// The heavier of the two frosts.
    @Published var strongBlur: Bool { didSet { UserDefaults.standard.set(strongBlur, forKey: "glassBlurStrong"); changed() } }
    /// Light ink: all text, icons and graphs turn white. It inks the content only; the glass behind is the
    /// same transparent glass in both states.
    @Published var light: Bool { didSet { UserDefaults.standard.set(light, forKey: "glassLight"); changed() } }
    /// True Liquid Glass from AppKit: the real lensing and edge light, not a flat blur.
    @Published var liquid: Bool {
        didSet {
            UserDefaults.standard.set(liquid, forKey: "glassLiquid")
            changed()
            /* This switch changes how the two windows are built, so they must be rebuilt, not repainted. */
            LiquidGlassHost.rebuildWindows()
        }
    }

    init() {
        let d = UserDefaults.standard
        panel = (d.object(forKey: "glassPanel") as? Double) ?? Defaults.panel
        card = (d.object(forKey: "glassCard") as? Double) ?? Defaults.card
        /* 2.21: the card and the panel share one tint. A stored 0.45 is the old card default, and leaving it
         * there would keep the card lighter than the panel after the update, so it moves up once. */
        let storedWidget = (d.object(forKey: "glassWidget") as? Double) ?? Defaults.widget
        let movedWidget = abs(storedWidget - 0.45) < 0.001 ? Defaults.widget : storedWidget
        widget = movedWidget
        if movedWidget != storedWidget { d.set(movedWidget, forKey: "glassWidget") }
        radius = (d.object(forKey: "glassRadius") as? Double) ?? Defaults.radius
        blur = (d.object(forKey: "glassBlur") as? Bool) ?? Defaults.blur
        strongBlur = (d.object(forKey: "glassBlurStrong") as? Bool) ?? Defaults.strongBlur
        light = (d.object(forKey: "glassLight") as? Bool) ?? Defaults.light
        liquid = (d.object(forKey: "glassLiquid") as? Bool) ?? Defaults.liquid
    }

    private func save(_ value: Double, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    /// A slider moved: the glass that is already on screen repaints now, so the change is felt while dragging
    /// instead of on the next open.
    private func changed() {
        LiquidGlassHost.refresh()
    }

    func reset() {
        panel = Defaults.panel
        card = Defaults.card
        widget = Defaults.widget
        radius = Defaults.radius
        blur = Defaults.blur
        strongBlur = Defaults.strongBlur
        light = Defaults.light
        liquid = Defaults.liquid
        changed()
    }

    func setLight(_ on: Bool) {
        guard on != light else { return }
        light = on
    }
}

/// Apple's Liquid Glass around a SwiftUI view, for the panel and the widget windows.
///
/// `NSGlassEffectView` bends the wallpaper behind it and paints its own edge light, which a blur cannot do.
/// AppKit ties the glass to `contentView` with Auto Layout, so the sheet always has the size of the content.
enum LiquidGlassHost {
    /// Which Setup slider tunes the tint of a given sheet.
    enum Surface { case panel, widget }

    /// A weak box, so a closed panel is not kept alive by this list.
    private final class Live {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    /// Every glass view that is on screen. A slider in Setup repaints these at once.
    private static var lives: [Live] = []

    /// Nil on a system without Liquid Glass, or when the user turned it off in Setup.
    static func wrap(_ content: NSView, size: NSSize?, radius: CGFloat, surface: Surface) -> NSView? {
        guard GlassTuning.liquidAvailable, GlassTuning.shared.liquid else { return nil }
        if #available(macOS 26.0, *) {
            let glass = TunableGlassView()
            glass.contentView = content
            content.translatesAutoresizingMaskIntoConstraints = false
            if let size {
                content.widthAnchor.constraint(equalToConstant: size.width).isActive = true
                content.heightAnchor.constraint(equalToConstant: size.height).isActive = true
            } else {
                content.widthAnchor.constraint(equalToConstant: content.fittingSize.width).isActive = true
            }
            glass.frame = NSRect(origin: .zero, size: size ?? content.fittingSize)
            glass.applyTuning()
            lives.append(Live(glass))
            return glass
        }
        return nil
    }

    /// Paints every live glass view with the current numbers. Called on every change of `GlassTuning`.
    static func refresh() {
        lives.removeAll { $0.view == nil }
        if #available(macOS 26.0, *) {
            for live in lives { (live.view as? TunableGlassView)?.applyTuning() }
        }
    }

    /// The Liquid glass switch flips: the two windows are built differently, so they are rebuilt in place
    /// instead of waiting for the next open.
    static func rebuildWindows() {
        PanelController.shared.reinstallSheet()
        DesktopWidgetController.shared.reinstallSheet()
        ToolWindowController.shared.reinstallSheet()
        EnrollWindowController.shared.reinstallSheet()
    }
}

/// The glass view that follows `GlassTuning` while the user drags a slider.
///
/// It carries the material and the shape only. The tint is not set here: macOS applies a black tint about
/// twice as strongly to the focused window (the panel, which is key while it is open) as to a window that
/// never takes focus (the card on the desktop), so the same slider number drew two different sheets. The
/// tint is a veil drawn by SwiftUI in the content instead, which is the same on both windows. See
/// `panelGlass()` and `widgetPlate()`.
@available(macOS 26.0, *)
final class TunableGlassView: NSGlassEffectView {
    func applyTuning() {
        let t = GlassTuning.shared
        cornerRadius = CGFloat(t.radius)
        /* One material for both surfaces: Apple's `.clear` glass. `.regular` darkens the wallpaper behind it
         * by about half (measured 62 of 134 grey on the panel), which read as a grey sheet rather than clear
         * glass. `.clear` lets the wallpaper through almost untouched. The tint is what made the two surfaces
         * differ before, and there is none any more. */
        style = .clear
        /* The glass follows the appearance of its own view, not of the SwiftUI content inside it. One glass,
         * with no tint and with the same appearance in both modes: the light switch inks the content, not the
         * sheet. */
        appearance = NSAppearance(named: .darkAqua)
        tintColor = nil
    }
}

/// The frost behind the glass: a real blur of whatever is behind the window, so the panel and the widget show
/// the wallpaper instead of a flat grey sheet.
///
/// This is `NSVisualEffectView` with the behind-window blending. The view's own layer is rounded and masked,
/// so the blur stops on the curve of the plate and no square of backdrop is left in the corners.
struct BackdropBlur: NSViewRepresentable {
    var cornerRadius: CGFloat
    var strong: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        apply(to: view)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: NSVisualEffectView) {
        view.material = strong ? .hudWindow : .underWindowBackground
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        view.layer?.cornerCurve = .continuous
    }
}

/// The surface under a module, drawn by SwiftUI: a thin white veil over whatever is behind the panel.
///
/// `glassEffect` and the material blurs sample the desktop behind the window, and the window server paints
/// that backdrop in a rectangle before SwiftUI clips anything, so every corner of the plate kept a small
/// square of it. The widget was switched away for the same reason. A plate drawn here has no such layer: it
/// is only the shape, so the panel ends exactly on its curve.
private struct PaneBackground: View {
    var tint: Color?
    var shape: RoundedRectangle

    var body: some View {
        let t = GlassTuning.shared
        if let tint = tint {
            shape.fill(tint.opacity(UIFlags.glass ? min(0.9, t.card * 2.6) : 0.30))
        } else {
            let top = UIFlags.glass ? t.card : 0.085
            let shade = t.light ? Color.black : Color.white
            shape.fill(LinearGradient(colors: [shade.opacity(top), shade.opacity(top * 0.40)],
                                      startPoint: .top, endPoint: .bottom))
        }
    }
}

private struct Pane: ViewModifier {
    var tint: Color?
    var radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return content
            .background { PaneBackground(tint: tint, shape: shape) }
            .clipShape(shape)
        /* No rim: a drawn line around a plate is exactly what makes a module look like a box on the
         * panel instead of a sheet of glass in it. No shadow either: a shadow of clear content is painted
         * under the whole plate, so every module laid a black veil on the glass under it and the panel came
         * out darker than the widget, which has no such shadows. The glass itself draws the edge. */
    }
}

extension View {
    /// The panel sheet. With Liquid glass on, the window itself is the glass and this draws nothing; with it
    /// off, SwiftUI draws the plate (frost plus veil) and no waist of the window server is asked for a
    /// backdrop, so no square of backdrop can show up in the corners.
    @ViewBuilder func panelGlass() -> some View {
        let t = GlassTuning.shared
        let shape = RoundedRectangle(cornerRadius: CGFloat(t.radius), style: .continuous)
        /* With the real glass the window itself is the sheet: `NSGlassEffectView` bends the wallpaper behind
         * it and adds the edge light. Drawing a background here would cover that. */
        let liquid = UIFlags.glass && t.liquid && GlassTuning.liquidAvailable
        self.background {
            if liquid {
                /* No tint at all: the window itself is the glass, clear like Apple's, and nothing is painted
                 * over it. A tint here was what made the panel a dark slab instead of clear glass. */
                Color.clear
            } else if UIFlags.glass && t.blur {
                ZStack {
                    BackdropBlur(cornerRadius: CGFloat(t.radius), strong: t.strongBlur)
                    shape.fill((t.light ? Color.white : Color.black).opacity(t.panel))
                }
            } else if UIFlags.glass {
                shape.fill((t.light ? Color.white : Color.black).opacity(t.panel))
            } else {
                shape.fill(Color(white: 0.10))
            }
        }
        .clipShape(shape)
        /* No outer shadow. The sheet is clear inside, so a shadow of it is painted under the whole panel as a
         * 35% black veil, and the panel came out much darker than the widget over the same wallpaper. The
         * window is borderless and has no shadow either, so the sheet ends on its own curve. */
    }

    func pane(_ tint: Color? = nil, radius: CGFloat = Metrics.cardRadius) -> some View {
        modifier(Pane(tint: tint, radius: radius))
    }

    /// Kept for the desktop widget, which uses the same plate.
    func glassCard(radius: CGFloat = Metrics.cardRadius) -> some View {
        pane(nil, radius: radius)
    }

    func whiteInk(_ on: Bool) -> some View { modifier(WhiteInk(on: on)) }

    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *), UIFlags.glass {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else if prominent {
            self.buttonStyle(.borderedProminent)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}

/// Light ink: every glyph, icon and graph is drawn white, in the shape it already has. The glass behind is
/// untouched, so the switch only changes the content.
///
/// One white sheet is laid over the content with `sourceAtop`: it only lands where the content has alpha, so
/// every opaque pixel becomes white and the shapes of the text, icons and graphs stay. The content itself is
/// drawn once; an earlier version drew a second copy as a mask, which scrolled on its own and left a ghost
/// of the readings at another offset while the page was scrolled.
///
/// The white layer is always there and only changes its opacity. An `if on { ... } else { ... }` would swap
/// the view's identity on every flip, and SwiftUI would throw away the open tab, the scroll position and the
/// hover state of whatever was on screen; that was the jump when the mode changed.
private struct WhiteInk: ViewModifier {
    var on: Bool

    func body(content: Content) -> some View {
        ZStack {
            content
            Color.white
                .opacity(on ? 1 : 0)
                .blendMode(.sourceAtop)
                .allowsHitTesting(false)
        }
        .compositingGroup()
    }
}

// ---------------------------------------------------------------- small pieces

private func ns(_ color: NSColor) -> Color { Color(nsColor: color) }

/// A small reading pill. Used for state, never for a number the user came for.
private struct Pill: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule(style: .continuous).fill(tint.opacity(0.20)))
            .foregroundStyle(tint)
            .fixedSize()
    }
}

/// A module: a small plate of glass with a label on top and its content under it. This is the one container
/// the whole panel is built from, so every section shares the same rim, radius and padding.
struct Card<Content: View>: View {
    var title: String?
    var tint: Color?
    var accessory: AnyView?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, tint: Color? = nil, accessory: AnyView? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.tint = tint
        self.accessory = accessory
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.row) {
            if title != nil || accessory != nil {
                HStack(spacing: 6) {
                    if let title {
                        Text(title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let accessory { accessory }
                }
            }
            content
        }
        .padding(Metrics.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane(tint)
    }
}

/// One reading row: icon, label, optional bar, optional note, value. Rows inside a module are separated by a
/// hairline, so a list of six readings does not run together.
private struct Line: View {
    var icon: String
    var label: String
    var value: String
    var color: Color = .primary
    var fraction: Double? = nil
    var barColor: Color = .blue
    var trailing: String? = nil
    var divider = true

    var body: some View {
        VStack(spacing: 0) {
            if divider {
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
            }
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                    .frame(width: 15)
                    .foregroundStyle(.tertiary)
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let fraction {
                    Meter(fraction: fraction, color: barColor).frame(width: 52)
                }
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                Text(value)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
            .padding(.vertical, 5)
        }
    }
}

/// A capsule bar with a white knob on its leading edge: the same slider Control Center shows for brightness
/// or volume, only read-only.
private struct Meter: View {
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

/// A dial: the headline reading of a module. A thick ring with a gradient, a big number inside and a caption
/// under it, so the value is readable without a legend.
private struct Dial: View {
    var fraction: Double
    var tint: Color
    var value: String
    var unit: String
    var caption: String
    var detail: String?
    var size: CGFloat = 92

    var body: some View {
        let f = fraction.isFinite ? max(0, min(1, fraction)) : 0
        return ZStack {
            Circle().fill(Color.white.opacity(0.05))
            Circle().stroke(Color.white.opacity(0.10), lineWidth: 8)
            Circle()
                .trim(from: 0, to: f)
                .stroke(AngularGradient(colors: [tint.opacity(0.45), tint], center: .center),
                        style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.55), radius: 4)
            VStack(spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(value)
                        .font(.system(size: size * 0.26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(unit)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(caption)
                    .font(.system(size: 8.5, weight: .semibold))
                    .kerning(0.7)
                    .foregroundStyle(.tertiary)
                if let detail {
                    Text(detail)
                        .font(.system(size: 8.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// A small history graph: the last minute of samples as a line with a soft fill under it. It answers "is this
/// going up?" at a glance, which a single number cannot.
private struct Spark: View {
    var values: [Double]
    var tint: Color
    var fixedRange: ClosedRange<Double>? = nil

    var body: some View {
        GeometryReader { geo in
            let points = self.points(in: geo.size)
            ZStack(alignment: .bottom) {
                if points.count > 1 {
                    fillPath(points, in: geo.size)
                        .fill(LinearGradient(colors: [tint.opacity(0.20), tint.opacity(0.01)],
                                             startPoint: .top, endPoint: .bottom))
                    linePath(points)
                        .stroke(LinearGradient(colors: [tint.opacity(0.65), tint],
                                               startPoint: .leading, endPoint: .trailing),
                                style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .frame(height: 32)
    }

    private func points(in size: CGSize) -> [CGPoint] {
        guard values.count > 1, size.width > 1 else { return [] }
        let low = fixedRange?.lowerBound ?? (values.min() ?? 0)
        let high = fixedRange?.upperBound ?? max((values.max() ?? 1), low + 1)
        let span = max(0.0001, high - low)
        return values.enumerated().map { index, value in
            let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
            let y = size.height - CGFloat((value - low) / span) * size.height
            return CGPoint(x: x, y: min(max(1, y), size.height - 1))
        }
    }

    private func linePath(_ points: [CGPoint]) -> Path {
        var path = Path()
        path.move(to: points[0])
        for point in points.dropFirst() { path.addLine(to: point) }
        return path
    }

    private func fillPath(_ points: [CGPoint], in size: CGSize) -> Path {
        var path = linePath(points)
        path.addLine(to: CGPoint(x: points.last!.x, y: size.height))
        path.addLine(to: CGPoint(x: points.first!.x, y: size.height))
        path.closeSubpath()
        return path
    }
}

/// A square tile: a small plate with a tinted glyph, one big number and its label. Four of them share a row,
/// which is how Control Center packs the small switches.
private struct Tile: View {
    var icon: String
    var label: String
    var value: String
    var unit: String? = nil
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.16))
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value)
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(tint == .primary ? Color.primary : tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    if let unit {
                        Text(unit)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Text(label)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane(nil, radius: Metrics.tileRadius)
    }
}

/// The seven-blade rotor drawn with SwiftUI, so it animates inside the popover and still renders in the
/// off-screen PNG.
private struct RotorGlyph: View {
    var angle: Double
    var blades = 7
    var tint: Color = .secondary

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 0.5
            guard radius > 1 else { return }
            let hub = radius * 0.33
            let pitch = 2 * Double.pi / Double(blades)
            let rIn = hub, rOut = radius * 0.96
            let width = pitch * 0.52
            let sweep = pitch * 0.30
            let sCurve = pitch * 0.16
            func edge(_ s: Double) -> Double { sweep * s - sCurve * sin(s * Double.pi * 1.1) }
            func polar(_ r: Double, _ a: Double) -> CGPoint {
                CGPoint(x: centre.x + r * cos(a), y: centre.y + r * sin(a))
            }
            for i in 0..<blades {
                let a0 = angle + Double(i) * pitch
                let steps = 20
                var path = Path()
                for k in 0...steps {
                    let s = Double(k) / Double(steps)
                    let point = polar(rIn + (rOut - rIn) * s, a0 - width / 2 + edge(s))
                    if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                for k in 0...5 {
                    path.addLine(to: polar(rOut, a0 - width / 2 + edge(1) + width * Double(k) / 5))
                }
                for k in stride(from: steps, through: 0, by: -1) {
                    let s = Double(k) / Double(steps)
                    path.addLine(to: polar(rIn + (rOut - rIn) * s, a0 + width / 2 + edge(s)))
                }
                path.closeSubpath()
                context.fill(path, with: .color(tint))
            }
            let ring = Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius,
                                              width: radius * 2, height: radius * 2))
            context.stroke(ring, with: .color(tint), lineWidth: max(0.8, radius * 0.07))
            let hubPath = Path(ellipseIn: CGRect(x: centre.x - hub, y: centre.y - hub,
                                                 width: hub * 2, height: hub * 2))
            context.fill(hubPath, with: .color(tint))
        }
    }
}

private struct FanRowView: View {
    var name: String
    var rpm: Int
    var maxRPM: Int

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            HStack(spacing: 9) {
                RotorGlyph(angle: angle(at: context.date),
                           tint: rpm > 0 ? Color.secondary : Color.secondary.opacity(0.4))
                    .frame(width: 18, height: 18)
                Text(name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if maxRPM > 0, rpm > 0 {
                    Text("\(Int((Double(rpm) / Double(maxRPM) * 100).rounded()))%")
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                Text(rpm > 0 ? "\(rpm) RPM" : L("停转", "停轉", "Stopped"))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(rpm > 0 ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .frame(width: 80, alignment: .trailing)
            }
        }
    }

    private func angle(at date: Date) -> Double {
        let revsPerSecond = Double(rpm) / 60.0
        let scaled = FanSettings.useTrueSpeed ? revsPerSecond : min(2.5, revsPerSecond / 10.0)
        let turns = date.timeIntervalSinceReferenceDate * scaled
        return (turns - turns.rounded(.down)) * 2 * Double.pi
    }
}

private struct ZoneStrip: View {
    var rgb: RGB
    var on: Bool

    var body: some View {
        Capsule()
            .fill(on ? Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 0.92)
                     : Color.primary.opacity(0.10))
            .frame(height: 10)
            .shadow(color: on ? Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 0.5) : .clear,
                    radius: 5)
    }
}

/// One tool in the Clean grid: symbol, title, subtitle. Two lines of text under one icon, so eight tools take
/// four rows instead of eight.
private struct ToolTile: View {
    var symbol: String
    var title: String
    var detail: String
    var tint: Color
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.18))
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 27, height: 27)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pane(nil, radius: Metrics.tileRadius)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One menu bar field: label on the left, switch on the trailing edge.
private struct OptionRow: View {
    var title: String
    var key: String
    @ObservedObject var model: MonitorModel

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11.5))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 2)
            Toggle("", isOn: Binding(get: { model.option(key) }, set: { model.setOption(key, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 26)
    }
}

/// A switch row with a custom binding, used by the fan, startup and lighting modules.
private struct SwitchRow: View {
    var title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11.5))
                if let detail {
                    Text(detail).font(.system(size: 9.5)).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .frame(minHeight: 24)
    }
}

/// Small status chip on the face unlock hero card: a dot and a short label.
private struct FacePill: View {
    var text: String
    var ok: Bool

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 5, height: 5)
            Text(text)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(ok ? 0.07 : 0.04)))
    }
}

/// A round button with a glass plate: copy, refresh, quit.
private struct GlassIconButton: View {
    var symbol: String
    var help: String
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 26, height: 26)
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .background(Circle().fill(Color.white.opacity(hovering ? 0.12 : 0.0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}

// ---------------------------------------------------------------- dashboard

struct DashboardView: View {
    @ObservedObject var model: MonitorModel
    @State private var tab: Tab
    var flatRender = false
    /* The sliders in Setup write here; reading it in this view is what makes a change show at once. */
    @ObservedObject var tuning = GlassTuning.shared
    @ObservedObject private var face = FaceStore.shared
    @ObservedObject private var unlock = FaceUnlockController.shared
    @ObservedObject private var pam = FaceAuthServer.shared
    @ObservedObject private var notch = NotchHUDController.shared
    @State private var facePassword = ""
    @State private var hasPassword = PasswordStore.shared.hasPassword
    @State private var diagnosticsCopied = false
    @ObservedObject private var scroll = SmoothScrollSettings.shared
    @ObservedObject private var inputSources = InputSourceManager.shared
    @ObservedObject private var shortcuts = ShortcutMap.shared
    @ObservedObject private var mouseMacros = MouseMacroMap.shared
    @State private var mouseBatteries: [MouseBatteryInfo] = []
    @State private var trusted = InputPermission.trusted
    @State private var newRuleBundle = ""
    @State private var newRuleDomain = ""
    @State private var newRuleSource = ""
    @State private var shortcutAction = "scroll.toggle"
    @State private var shortcutPayload = ""
    @State private var shortcutBundle = ""
    @State private var macroAction = "scroll.toggle"
    @State private var macroPayload = ""
    @State private var macroBundle = ""
    @State private var keyMonitor: Any?

    enum Tab: String, CaseIterable, Identifiable {
                 case overview, system, lighting, face, mouse, input, macro, ntfs, clean, settings
        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview:  return L("概览", "概覽", "Overview")
            case .system:    return L("系统", "系統", "System")
            case .lighting:  return L("灯效", "燈效", "Lighting")
            case .face:      return L("人脸", "臉部", "Face")
            case .mouse:     return L("鼠标", "滑鼠", "Mouse")
            case .input:     return L("输入", "輸入", "Input")
            case .macro:     return L("宏", "宏", "Macro")
            case .ntfs:      return "NTFS"
            case .clean:     return L("清理", "清理", "Clean")
            case .settings:  return L("设置", "設定", "Settings")
            }
        }

        /// What fits under a 15 pt glyph in the switch strip.
        var shortTitle: String {
            switch self {
            case .overview:  return L("现在", "現在", "Now")
            case .system:    return L("系统", "系統", "System")
            case .lighting:  return L("灯效", "燈效", "Lights")
            case .face:      return L("人脸", "臉部", "Face")
            case .mouse:     return L("鼠标", "滑鼠", "Mouse")
            case .input:     return L("输入", "輸入", "Input")
            case .macro:     return L("宏", "宏", "Macro")
            case .ntfs:      return "NTFS"
            case .clean:     return L("清理", "清理", "Clean")
            case .settings:  return L("设置", "設定", "Setup")
            }
        }

        var symbol: String {
            switch self {
            case .overview: return "gauge.medium"
            case .system:   return "cpu"
            case .lighting: return "keyboard"
            case .face:     return "faceid"
            case .mouse:    return "computermouse"
            case .input:    return "character.cursor.ibeam"
            case .macro:    return "cursorarrow.click.2"
            case .ntfs:     return "externaldrive"
            case .clean:    return "sparkles"
            case .settings: return "slider.horizontal.3"
            }
        }
    }

    init(model: MonitorModel, initialTab: Tab = .overview, flatRender: Bool = false) {
        self._model = ObservedObject(wrappedValue: model)
        self._tab = State(initialValue: initialTab)
        self.flatRender = flatRender
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            switchStrip
            contentArea
        }
        .frame(width: PanelSize.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .panelGlass()
        /* The content is always drawn for a dark glass; the light switch only inks it white (see whiteInk). */
        .environment(\.colorScheme, .dark)
        .whiteInk(tuning.light)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            /* Coming back from System Settings: pick up freshly granted permissions at once. */
            trusted = InputPermission.trusted
            mouseMacros.refreshPermission()
            inputSources.refresh()
        }
    }

    // ---- header

    private var header: some View {
        let s = model.snapshot
        let live: Color = s.loaded ? .green : .red
        return HStack(spacing: 10) {
            ZStack {
                Circle().fill(Color.white.opacity(0.07)).frame(width: 26, height: 26)
                Image(systemName: "memorychip.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(Computer.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Circle()
                        .fill(live)
                        .frame(width: 5, height: 5)
                        .shadow(color: live.opacity(0.7), radius: 2.5)
                    Text(s.loaded ? "LIVE" : "OFF")
                        .font(.system(size: 8, weight: .bold))
                        .kerning(0.6)
                        .foregroundStyle(.tertiary)
                }
                Text("\(gpuShort) · \(cpuShort)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            HStack(spacing: 0) {
                GlassIconButton(symbol: "doc.on.doc",
                                help: L("复制全部读数", "複製全部讀數", "Copy all readings")) {
                    model.app?.copyAll()
                }
                GlassIconButton(symbol: "arrow.clockwise",
                                help: L("刷新", "重新整理", "Refresh")) {
                    model.refresh()
                }
                GlassIconButton(symbol: "power",
                                help: L("退出", "結束", "Quit")) {
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
            .pane(nil, radius: 999)
        }
        .padding(.horizontal, Metrics.outer)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // ---- switch strip

    private var switchStrip: some View {
        HStack(spacing: 7) {
            ForEach(Tab.allCases) { item in
                switchButton(item)
            }
        }
        .padding(.horizontal, Metrics.outer)
        .padding(.bottom, 14)
    }

    private func switchButton(_ item: Tab) -> some View {
        let selected = tab == item
        return Button {
            withAnimation(.snappy(duration: 0.22)) { tab = item }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: item.symbol)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                Text(item.shortTitle)
                    .font(.system(size: 9, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background {
                let shape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                shape.fill(selected ? Color.accentColor.opacity(0.88) : Color.white.opacity(0.08))
                    .shadow(color: selected ? Color.accentColor.opacity(0.35) : .clear, radius: 7, y: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // ---- content

    private var contentArea: some View {
        GeometryReader { geo in
            if flatRender {
                content.frame(width: geo.size.width, height: geo.size.height, alignment: .top).clipped()
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    content
                        .padding(.bottom, Metrics.outer)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .clipped()
    }

    private var content: some View {
        VStack(spacing: Metrics.gap) {
            switch tab {
            case .overview: overview
            case .system:   systemTab
            case .lighting: lightingTab
            case .face:     faceTab
            case .mouse:    mouseTab
            case .input:    inputTab
            case .macro:    macroTab
            case .ntfs:     ntfsTab
            case .clean:    cleanTab
            case .settings: settingsTab
            }
        }
        .padding(.horizontal, Metrics.outer)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var macroTab: some View {
        let macros = mouseMacros
        let sources = inputSources.sources
        let choices = ActionCatalog.choices(sources: sources)
        let selected = choices.first { $0.type == macroAction } ?? choices[0]
        return VStack(alignment: .leading, spacing: 14) {
            Card(L("鼠标宏", "滑鼠巨集", "Mouse macros")) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker(L("动作", "動作", "Action"), selection: $macroAction) {
                        ForEach(choices, id: \.type) { choice in
                            Text(choice.title).tag(choice.type)
                        }
                    }
                    .controlSize(.small)
                    if let label = selected.payloadLabel {
                        TextField(label, text: $macroPayload)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.system(size: 11))
                    }
                    Picker(L("应用", "應用程式", "App"), selection: $macroBundle) {
                        Text(L("任意应用", "任意應用", "Any app")).tag("")
                        ForEach(runningApps(), id: \.bundle) { app in
                            Text(app.name).tag(app.bundle)
                        }
                    }
                    .controlSize(.small)
                    Button(macros.recording ? L("请按一个鼠标键…", "請按一個滑鼠鍵…", "Press a mouse button…") : L("开始录制", "開始錄製", "Start recording")) {
                        if macros.recording { macros.stopRecording() }
                        else { macros.startRecording(action: ActionCatalog.make(type: macroAction, payload: macroPayload), bundle: macroBundle) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled((!mouseMacros.inputMonitoringGranted || !trusted) && !macros.recording)
                    if macros.recording {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(L("录制中：按下任意鼠标键（含修饰键组合）…", "錄製中：按下任意滑鼠鍵（含修飾鍵組合）…", "Recording: press any mouse button (with modifiers)…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !mouseMacros.inputMonitoringGranted {
                        faceWarning(L("Allow Input Monitoring so the app can record mouse buttons.",
                                      "允許輸入監控，應用程式才能錄製滑鼠按鍵。",
                                      "Allow Input Monitoring so the app can record mouse buttons."),
                                    actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                                NSWorkspace.shared.open(url)
                            }
                            mouseMacros.refreshPermission()
                        }
                    }
                    Text(L("录制时按下的下一个鼠标键会保存为宏（也支持映射为按键的侧键）。", "錄製時按下的下一個滑鼠鍵會儲存為巨集（也支援對應為按鍵的側鍵）。", "The next mouse button (or side-button key) you press while recording is saved as a macro."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        FacePill(text: L("辅助功能", "輔助使用", "Accessibility"), ok: trusted)
                        FacePill(text: L("输入监控", "輸入監控", "Input monitoring"), ok: mouseMacros.inputMonitoringGranted)
                    }
                    if !trusted {
                        faceWarning(L("Allow Accessibility so the app can record and run mouse macros.",
                                      "允許輔助使用，應用程式才能錄製與執行滑鼠巨集。",
                                      "Allow Accessibility so the app can record and run mouse macros."),
                                    actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                            InputPermission.request()
                            InputPermission.openSettings()
                            trusted = InputPermission.trusted
                        }
                    }
                    if macros.macros.isEmpty {
                        Text(L("还没有宏。", "還沒有巨集。", "No macros yet."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(macros.macros) { macro in
                            HStack {
                                Text(macros.triggerName(macro))
                                Text(macro.bundle.isEmpty ? L("任意应用", "任意應用", "Any app") : appName(macro.bundle))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(ActionCatalog.title(macro.action, sources: sources))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button(L("删除", "刪除", "Delete"), role: .destructive) {
                                    macros.macros.removeAll { $0.id == macro.id }
                                    macros.macros = macros.macros
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var ntfsTab: some View { NTFSTab() }

    // ---- mouse (Mos-style smooth scrolling)

    private var mouseTab: some View {
        VStack(spacing: Metrics.gap) {
            Card(tint: scroll.enabled ? .accentColor : nil) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        Circle().fill(Color.accentColor.opacity(0.16)).frame(width: 42, height: 42)
                        Image(systemName: "computermouse.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("平滑滚动", "平滑滾動", "Smooth scrolling"))
                            .font(.system(size: 14, weight: .semibold))
                        Text(L("把滚轮一格一格的滚动变成柔和的滑动", "把滾輪一格一格的滾動變成柔和的滑動",
                               "Turn wheel notches into a soft glide"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Toggle("", isOn: $scroll.enabled)
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                }
                HStack(spacing: 6) {
                    FacePill(text: L("辅助功能", "輔助使用", "Accessibility"), ok: trusted)
                    FacePill(text: L("逆向：", "反向：", "Reverse: ")
                             + (scroll.reverseVertical ? "V" : "–")
                             + (scroll.reverseHorizontal ? "H" : "–"), ok: true)
                }
                if !trusted {
                    faceWarning(L("Allow Accessibility so the app can smooth mouse scrolling.",
                                  "允許輔助使用，應用程式才能平滑滑鼠滾動。",
                                  "Allow Accessibility so the app can smooth mouse scrolling."),
                                actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                        InputPermission.request()
                        InputPermission.openSettings()
                        trusted = InputPermission.trusted
                    }
                }
            }

            Card(L("手感", "手感", "Feel"),
                 accessory: AnyView(Button(L("重置", "重設", "Reset")) { scroll.reset() }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary))) {
                GlassSlider(title: L("最小步长", "最小步長", "Min step"),
                            detail: L("滚轮每一格至少滚动的距离", "滾輪每一格至少滾動的距離",
                                       "Smallest scroll for one wheel notch"),
                            value: $scroll.minStep, range: 0.2...5, format: "%.1f")
                GlassSlider(title: L("增益", "增益", "Speed gain"),
                            detail: L("滚动距离的倍数", "滾動距離的倍數", "Multiplier for the scroll distance"),
                            value: $scroll.gain, range: 0.3...4, format: "%.2f")
                GlassSlider(title: L("时长", "時長", "Duration"),
                            detail: L("滑动停下所需的时间（毫秒）", "滑動停下所需的時間（毫秒）",
                                       "How long the glide takes (ms)"),
                            value: $scroll.duration, range: 80...900, format: "%.0f ms")
                GlassSlider(title: L("速度", "速度", "Speed"),
                            detail: L("滑动开始的快慢", "滑動開始的快慢", "How fast the glide starts"),
                            value: $scroll.speed, range: 0.3...3, format: "%.2f×")
                GlassSlider(title: L("平滑度", "平滑度", "Smoothness"),
                            detail: L("数值越大，尾部越绵长", "數值越大，尾部越綿長", "Higher: a longer tail"),
                            value: $scroll.smoothness, range: 0...1, format: "%.2f")
            }

            Card(L("方向", "方向", "Direction")) {
                SwitchRow(title: L("平滑垂直滚动", "平滑垂直滾動", "Smooth vertical scrolling"),
                          detail: L("关闭后垂直滚动保持系统原生", "關閉後垂直滾動保持系統原生",
                                    "Off: vertical scrolling stays native"),
                          isOn: $scroll.smoothVertical)
                SwitchRow(title: L("平滑水平滚动", "平滑水平滾動", "Smooth horizontal scrolling"),
                          detail: L("关闭后水平滚动保持系统原生", "關閉後水平滾動保持系統原生",
                                    "Off: horizontal scrolling stays native"),
                          isOn: $scroll.smoothHorizontal)
                SwitchRow(title: L("反转垂直滚动", "反轉垂直滾動", "Reverse vertical"),
                          detail: L("上下方向相反，像触控板的自然滚动", "上下方向相反，像觸控板的自然滾動",
                                    "Flip up and down, like natural trackpad scrolling"),
                          isOn: $scroll.reverseVertical)
                SwitchRow(title: L("反转水平滚动", "反轉水平滾動", "Reverse horizontal"),
                          detail: L("左右方向相反", "左右方向相反", "Flip left and right"),
                          isOn: $scroll.reverseHorizontal)
                SwitchRow(title: L("也平滑触控板", "也平滑觸控板", "Smooth the trackpad too"),
                          detail: L("关闭时只处理鼠标滚轮", "關閉時只處理滑鼠滾輪", "Off: only mouse wheels are smoothed"),
                          isOn: $scroll.smoothTrackpad)
            }

            Card(L("按住热键", "按住熱鍵", "Hold hotkeys")) {
                SwitchRow(title: L("按住修饰键临时改变滚动", "按住修飾鍵暫時改變滾動", "Hold a modifier to change scrolling"),
                          detail: L("Option 加速 · Shift 反转平滑 · Command 临时停用", "Option 加速 · Shift 反轉平滑 · Command 暫時停用",
                                    "Option accelerates · Shift inverts smoothing · Command bypasses"),
                          isOn: $scroll.hotkeysEnabled)
                if scroll.hotkeysEnabled {
                    GlassSlider(title: L("加速倍数", "加速倍數", "Boost factor"),
                                detail: L("按住 Option 时滚动距离的倍数", "按住 Option 時滾動距離的倍數", "Distance multiplier while Option is held"),
                                value: $scroll.boostFactor, range: 1.2...5, format: "%.1f×")
                }
            }

            Card(L("鼠标电池", "滑鼠電池", "Mouse battery"),
                 accessory: AnyView(Button(L("刷新", "重新整理", "Refresh")) { mouseBatteries = MouseBattery.read() }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary))) {
                if mouseBatteries.isEmpty {
                    Text(L("没有找到带电池的鼠标", "沒有找到帶電池的滑鼠", "No mouse with a battery found"))
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                } else {
                    ForEach(mouseBatteries) { mouse in
                        HStack(spacing: 8) {
                            Image(systemName: "computermouse")
                                .font(.system(size: 11)).foregroundStyle(.tertiary).frame(width: 16)
                            Text(mouse.name).font(.system(size: 11.5)).lineLimit(1)
                            Spacer(minLength: 6)
                            if mouse.charging {
                                Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(.green)
                            }
                            Text("\(mouse.percent)%")
                                .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                                .foregroundStyle(mouse.percent <= 20 ? Color.red : Color.primary)
                        }
                        .frame(minHeight: 22)
                    }
                }
            }

            Card(L("例外应用", "例外應用", "Passthrough apps")) {
                SwitchRow(title: L("白名单模式", "白名單模式", "Allowlist mode"),
                          detail: L("打开后只对列表里的应用使用平滑滚动", "開啟後只對列表裡的應用程式使用平滑滾動",
                                    "On: smooth scrolling only applies to the listed apps"),
                          isOn: $scroll.allowlistMode)
                if scroll.bypass.isEmpty {
                    Text(scroll.allowlistMode
                         ? L("列表为空：没有应用使用平滑滚动", "列表為空：沒有應用程式使用平滑滾動", "List is empty: no app uses smooth scrolling")
                         : L("没有例外：所有应用都使用平滑滚动", "沒有例外：所有應用都使用平滑滾動", "None: every app uses smooth scrolling"))
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                ForEach(scroll.bypass, id: \.self) { bundle in
                    HStack(spacing: 8) {
                        Image(systemName: "app").font(.system(size: 10)).foregroundStyle(.tertiary)
                        Text(appName(bundle)).font(.system(size: 11.5)).lineLimit(1)
                        Text(bundle).font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
                        Spacer(minLength: 6)
                        Button(L("移除", "移除", "Remove")) {
                            scroll.bypass.removeAll { $0 == bundle }
                        }
                        .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 22)
                }
                Menu {
                    ForEach(runningApps(), id: \.bundle) { app in
                        Button(app.name) {
                            if !scroll.bypass.contains(app.bundle) { scroll.bypass.append(app.bundle) }
                        }
                    }
                } label: {
                    Text(L("添加应用…", "加入應用程式…", "Add app…"))
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .onAppear {
            trusted = InputPermission.trusted
            mouseBatteries = MouseBattery.read()
        }
    }

    // ---- input (LinguaX-style input source rules and shortcuts)

    private var inputTab: some View {
        VStack(spacing: Metrics.gap) {
            Card(tint: trusted ? nil : .orange) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        Circle().fill(Color.purple.opacity(0.16)).frame(width: 42, height: 42)
                        Image(systemName: "character.cursor.ibeam")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.purple)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("输入源与快捷键", "輸入來源與快捷鍵", "Input sources & shortcuts"))
                            .font(.system(size: 14, weight: .semibold))
                        Text(L("按应用自动切换输入法，并用快捷键切换输入源", "依應用程式自動切換輸入法，並用快捷鍵切換輸入來源",
                               "Switch the input source per app, and by shortcut"))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                }
                HStack(spacing: 6) {
                    FacePill(text: L("辅助功能", "輔助使用", "Accessibility"), ok: trusted)
                    FacePill(text: L("当前：", "目前：", "Now: ") + currentSourceName, ok: true)
                }
                if !trusted {
                    faceWarning(L("Allow Accessibility so shortcuts can switch input sources.",
                                  "允許輔助使用，快捷鍵才能切換輸入來源。",
                                  "Allow Accessibility so shortcuts can switch input sources."),
                                actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                        InputPermission.request()
                        InputPermission.openSettings()
                        trusted = InputPermission.trusted
                    }
                }
            }

            Card(L("默认输入源", "預設輸入來源", "Default input source")) {
                SwitchRow(title: L("无规则时切换到默认输入源", "無規則時切換到預設輸入來源", "Use the default when no app rule matches"),
                          detail: L("切换应用后自动回到默认输入法", "切換應用程式後自動回到預設輸入法",
                                    "Return to the default source after an app switch"),
                          isOn: $inputSources.useDefault)
                Picker(L("默认", "預設", "Default"), selection: $inputSources.defaultID) {
                    Text(L("无", "無", "None")).tag("")
                    ForEach(inputSources.sources) { src in
                        Text(src.name).tag(src.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card(L("按应用规则", "依應用程式規則", "App rules")) {
                if inputSources.rules.isEmpty {
                    Text(L("还没有规则", "還沒有規則", "No rules yet"))
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                ForEach(inputSources.rules) { rule in
                    HStack(spacing: 8) {
                        Image(systemName: "app").font(.system(size: 10)).foregroundStyle(.tertiary)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(appName(rule.bundle) + (rule.domain.isEmpty ? "" : " · \(rule.domain)"))
                                .font(.system(size: 11.5)).lineLimit(1)
                            Text(sourceName(rule.source)).font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Button(L("移除", "移除", "Remove")) {
                            inputSources.rules.removeAll { $0.id == rule.id }
                        }
                        .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 26)
                }
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.vertical, 2)
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Picker("", selection: $newRuleBundle) {
                            Text(L("任意应用", "任意應用", "Any app")).tag("")
                            ForEach(runningApps(), id: \.bundle) { app in
                                Text(app.name).tag(app.bundle)
                            }
                        }
                        .labelsHidden().controlSize(.small).frame(maxWidth: .infinity)
                        TextField(L("网站域名（可选）", "網站網域（可選）", "Website domain (optional)"), text: $newRuleDomain)
                            .textFieldStyle(.roundedBorder).controlSize(.small).font(.system(size: 10.5))
                            .frame(width: 130)
                    }
                    HStack(spacing: 6) {
                        Picker("", selection: $newRuleSource) {
                            Text(L("输入源", "輸入來源", "Source")).tag("")
                            ForEach(inputSources.sources) { src in
                                Text(src.name).tag(src.id)
                            }
                        }
                        .labelsHidden().controlSize(.small).frame(maxWidth: .infinity)
                        Button(L("添加", "加入", "Add")) {
                            let domain = newRuleDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            guard !newRuleSource.isEmpty, !newRuleBundle.isEmpty || !domain.isEmpty else { return }
                            inputSources.rules.removeAll { $0.bundle == newRuleBundle && $0.domain == domain }
                            inputSources.rules.append(InputRule(bundle: newRuleBundle, domain: domain, source: newRuleSource))
                            newRuleBundle = ""
                            newRuleDomain = ""
                            newRuleSource = ""
                        }
                        .glassButton()
                        .font(.system(size: 10.5))
                        .disabled(newRuleSource.isEmpty || (newRuleBundle.isEmpty && newRuleDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
                Text(L("域名规则优先于应用规则；域名包含子域名（mail.google.com → google.com）。",
                       "網域規則優先於應用程式規則；網域包含子網域（mail.google.com → google.com）。",
                       "Domain rules beat app rules; parent domains also match (mail.google.com → google.com)."))
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Card(L("快捷键映射", "快捷鍵對應", "Shortcut mapping"),
                 accessory: AnyView(Button(L("刷新输入源", "重新整理輸入來源", "Reload sources")) {
                     inputSources.refresh()
                 }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary))) {
                if shortcuts.maps.isEmpty {
                    Text(L("还没有快捷键", "還沒有快捷鍵", "No shortcuts yet"))
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                ForEach(shortcuts.maps) { map in
                    HStack(spacing: 8) {
                        Text(KeyName.text(keyCode: map.keyCode, flags: map.flags))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.10)))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(actionTitle(map.action)).font(.system(size: 11)).lineLimit(1)
                            if !map.bundle.isEmpty {
                                Text(appName(map.bundle)).font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        Button(L("移除", "移除", "Remove")) {
                            shortcuts.maps.removeAll { $0.id == map.id }
                        }
                        .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 24)
                }
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.vertical, 2)
                let choices = ActionCatalog.choices(sources: inputSources.sources)
                let selected = choices.first { $0.type == shortcutAction } ?? choices[0]
                Picker(L("动作", "動作", "Action"), selection: $shortcutAction) {
                    ForEach(choices, id: \.type) { item in
                        Text(item.title).tag(item.type)
                    }
                }
                .controlSize(.small)
                if let label = selected.payloadLabel {
                    TextField(label, text: $shortcutPayload)
                        .textFieldStyle(.roundedBorder).controlSize(.small).font(.system(size: 10.5))
                }
                HStack(spacing: 6) {
                    Picker(L("应用", "應用程式", "App"), selection: $shortcutBundle) {
                        Text(L("任意应用", "任意應用", "Any app")).tag("")
                        ForEach(runningApps(), id: \.bundle) { app in
                            Text(app.name).tag(app.bundle)
                        }
                    }
                    .controlSize(.small).frame(maxWidth: .infinity)
                    Button(shortcuts.recording ? L("请按键…", "請按鍵…", "Press a key…") : L("录制", "錄製", "Record")) {
                        if shortcuts.recording { stopRecording() } else { startRecording() }
                    }
                    .glassButton(prominent: shortcuts.recording)
                    .font(.system(size: 10.5))
                }
                Text(L("录制时按下一个组合键；按 Esc 取消。快捷键可以只对某个应用生效。",
                       "錄製時按下一個組合鍵；按 Esc 取消。快捷鍵可以只對某個應用程式生效。",
                       "While recording, press a key combo; Esc cancels."))
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { trusted = InputPermission.trusted; inputSources.refresh() }
        .onDisappear { stopRecording() }
    }

    private var currentSourceName: String {
        inputSources.sources.first { $0.id == inputSources.currentID }?.name ?? inputSources.currentID
    }

    private func appName(_ bundle: String) -> String {
        if bundle.isEmpty { return L("任何应用", "任何應用程式", "Any app") }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundle
    }

    private func sourceName(_ id: String) -> String {
        inputSources.sources.first { $0.id == id }?.name ?? id
    }

    private func runningApps() -> [(bundle: String, name: String)] {
        let own = Bundle.main.bundleIdentifier ?? ""
        var seen: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard let bundle = app.bundleIdentifier, !bundle.isEmpty, bundle != own else { continue }
            if seen[bundle] == nil {
                seen[bundle] = app.localizedName ?? bundle
            }
        }
        return seen.map { (bundle: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func actionTitle(_ action: String) -> String {
        ActionCatalog.title(action, sources: inputSources.sources)
    }

    private func startRecording() {
        shortcuts.recording = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53 && mods.isEmpty {
                stopRecording()
                return nil
            }
            var cg: UInt64 = 0
            if mods.contains(.command) { cg |= CGEventFlags.maskCommand.rawValue }
            if mods.contains(.shift) { cg |= CGEventFlags.maskShift.rawValue }
            if mods.contains(.option) { cg |= CGEventFlags.maskAlternate.rawValue }
            if mods.contains(.control) { cg |= CGEventFlags.maskControl.rawValue }
            if mods.contains(.function) { cg |= CGEventFlags.maskSecondaryFn.rawValue }
            let action = ActionCatalog.make(type: shortcutAction, payload: shortcutPayload)
            let mapping = KeyMapping(keyCode: Int(event.keyCode), flags: cg, bundle: shortcutBundle, action: action)
            shortcuts.maps.append(mapping)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        shortcuts.recording = false
    }

    // ---- shared strings

    private var gpuName: String { GPUIdentity.current()?.name ?? "NVIDIA GPU" }

    private var gpuShort: String {
        gpuName.replacingOccurrences(of: "NVIDIA GeForce ", with: "")
            .replacingOccurrences(of: " Laptop GPU", with: " Laptop")
    }

    private var cpuShort: String {
        let brand = model.cpu.brand
            .replacingOccurrences(of: " CPU", with: "")
            .replacingOccurrences(of: "(R)", with: "")
            .replacingOccurrences(of: "(TM)", with: "")
            .replacingOccurrences(of: "13th Gen Intel Core ", with: "")
            .replacingOccurrences(of: "12th Gen Intel Core ", with: "")
        return brand.isEmpty ? "CPU" : brand
    }

    /// Read from the bundle so the label can never drift from the version that shipped.
    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        return "v" + (version ?? "—")
    }

    // ---- overview

    private var overview: some View {
        let s = model.snapshot
        let c = model.cpu
        let sys = model.system
        let vramFraction = s.vramTotalMB > 0 ? Double(s.vramUsedMB) / Double(s.vramTotalMB) : 0
        let load = Double(s.util) / 100.0
        return VStack(spacing: Metrics.gap) {
            Card(tint: ns(loadColor(load))) {
                HStack(alignment: .center, spacing: 16) {
                    Dial(fraction: load,
                         tint: ns(loadColor(load)),
                         value: "\(s.util)",
                         unit: "%",
                         caption: "GPU",
                         detail: "\(TempUnit.value(s.temp)) \(TempUnit.mark)")
                    VStack(alignment: .leading, spacing: 9) {
                        heroStat(L("温度", "溫度", "Temperature"),
                                 "\(TempUnit.value(s.temp)) \(TempUnit.mark)", ns(tempColor(s.temp)))
                        heroStat(L("功耗", "功耗", "Power"), watts(s.powerMW), .orange)
                        heroStat(L("核心频率", "核心頻率", "Core clock"), "\(s.gpcMHz) MHz", .secondary)
                        heroStat(L("显存", "顯存", "VRAM"),
                                 "\(s.vramUsedMB) / \(s.vramTotalMB) MB", .secondary)
                        Meter(fraction: vramFraction, color: ns(loadColor(vramFraction)))
                    }
                }
            }

            HStack(spacing: Metrics.gap) {
                Card(L("处理器", "處理器", "Processor")) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(Int((sys.cpuLoad * 100).rounded()))")
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(ns(loadColor(sys.cpuLoad)))
                        Text("%")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let t = c.temp {
                            Text("\(TempUnit.value(t)) \(TempUnit.mark)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(ns(tempColor(t)))
                        }
                    }
                    Meter(fraction: sys.cpuLoad, color: ns(loadColor(sys.cpuLoad)))
                        .padding(.top, 2)
                }

                Card(L("内存", "記憶體", "Memory")) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(Int((sys.memFraction * 100).rounded()))")
                            .font(.system(size: 24, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.purple)
                        Text("%")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(ByteFormat.size(Int64(sys.memTotal)))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    Meter(fraction: sys.memFraction, color: .purple)
                        .padding(.top, 2)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 4), spacing: 7) {
                Tile(icon: "thermometer.medium", label: L("温度", "溫度", "Temp"),
                     value: "\(TempUnit.value(s.temp))", unit: TempUnit.mark, tint: ns(tempColor(s.temp)))
                Tile(icon: "bolt.fill", label: L("功耗", "功耗", "Power"),
                     value: String(format: "%.1f", Double(s.powerMW) / 1000), unit: "W", tint: .orange)
                Tile(icon: "speedometer", label: L("频率", "頻率", "Clock"),
                     value: "\(s.gpcMHz)", unit: "MHz", tint: .secondary)
                Tile(icon: "internaldrive", label: L("显存", "顯存", "VRAM"),
                     value: "\(s.vramUsedMB)", unit: "MB", tint: ns(loadColor(vramFraction)))
            }

            /* The numbers say what is happening now; this says which way it is going. */
            Card(model.graphRange.title, accessory: AnyView(rangePicker)) {
                sparkRow(L("GPU 负载", "GPU 負載", "GPU load"),
                         value: "\(s.util)%", history: model.loadWindow,
                         tint: ns(loadColor(load)))
                sparkRow(L("CPU 负载", "CPU 負載", "CPU load"),
                         value: "\(Int((sys.cpuLoad * 100).rounded()))%", history: model.cpuWindow,
                         tint: ns(loadColor(sys.cpuLoad)), divider: true)
                sparkRow(L("GPU 温度", "GPU 溫度", "GPU temp"),
                         value: "\(TempUnit.value(s.temp)) \(TempUnit.mark)",
                         history: model.tempWindow, tint: ns(tempColor(s.temp)),
                         range: 30...100, divider: true)
            }

            Card(L("温度", "溫度", "Temperatures")) {
                Line(icon: "thermometer.medium", label: L("GPU 核心", "GPU 核心", "GPU core"),
                     value: "\(TempUnit.value(s.temp)) \(TempUnit.mark)",
                     color: ns(tempColor(s.temp)), fraction: Double(s.temp) / 100.0,
                     barColor: ns(tempColor(s.temp)), divider: false)
                if s.vramTemp > 0 {
                    Line(icon: "memorychip", label: L("显存", "顯存", "VRAM"),
                         value: "\(TempUnit.value(s.vramTemp)) \(TempUnit.mark)",
                         color: ns(vramTempColor(s.vramTemp)), fraction: Double(s.vramTemp) / 110.0,
                         barColor: ns(vramTempColor(s.vramTemp)))
                }
                if let t = c.temp {
                    Line(icon: "cpu", label: L("CPU 封装", "CPU 封裝", "CPU package"),
                         value: "\(TempUnit.value(t)) \(TempUnit.mark)",
                         color: ns(tempColor(t)), fraction: Double(t) / 110.0,
                         barColor: ns(tempColor(t)))
                }
            }

            Card(L("频率与显存", "頻率與顯存", "Clocks & memory")) {
                Line(icon: "cpu", label: L("核心频率", "核心頻率", "Core clock"),
                     value: "\(s.gpcMHz) MHz", divider: false)
                Line(icon: "memorychip", label: L("显存频率", "顯存頻率", "Memory clock"),
                     value: "\(s.dramMHz) MHz")
                if s.nvdMHz > 0 {
                    Line(icon: "waveform.path", label: "NVD", value: "\(s.nvdMHz) MHz")
                }
                if s.vramTotalMB > 0 {
                    Line(icon: "internaldrive", label: L("显存占用", "顯存佔用", "VRAM"),
                         value: "\(s.vramUsedMB) / \(s.vramTotalMB) MB",
                         fraction: vramFraction, barColor: ns(loadColor(vramFraction)))
                }
            }

            Card(fanTitle, accessory: s.fanBoost >= 0 ? AnyView(
                Pill(text: s.fanBoost == 1 ? L("加速", "加速", "boost") : L("标准", "標準", "normal"),
                     tint: s.fanBoost == 1 ? .orange : .secondary)
            ) : nil) {
                if fanEntries.isEmpty {
                    Text(L("显卡与 EC 都没有上报风扇", "顯卡與 EC 都沒有上報風扇",
                           "Neither the card nor the EC reports a fan"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                ForEach(Array(fanEntries.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
                    FanRowView(name: entry.name, rpm: entry.rpm, maxRPM: entry.max)
                        .padding(.vertical, 4)
                }
            }

            Card(L("引擎", "引擎", "Engines")) {
                HStack(spacing: 12) {
                    engine("FB", s.fb)
                    engine(L("编码", "編碼", "enc"), s.enc)
                    engine(L("解码", "解碼", "dec"), s.dec)
                    engine("JPG", s.jpg)
                    engine("OFA", s.ofa)
                }
            }
        }
    }

    /// One big reading in the hero module: label, value, coloured value.
    private func heroStat(_ label: String, _ value: String, _ tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(width: 74, alignment: .leading)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    /// One labelled history strip: name and current value on the first line, the graph under it.
    private func sparkRow(_ label: String, value: String, history: [Double], tint: Color,
                          range: ClosedRange<Double>? = 0...100, divider: Bool = false) -> some View {
        VStack(spacing: 2) {
            if divider { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(value)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spark(values: history, tint: tint, fixedRange: range)
        }
        .padding(.top, divider ? 6 : 0)
    }

    /// Three small pills that pick how much history the graphs show. A Picker cannot be used here: the
    /// off-screen render draws it as an empty box.
    private var rangePicker: some View {
        HStack(spacing: 2) {
            ForEach(GraphRange.allCases) { range in
                let on = model.graphRange == range
                Button { model.setGraphRange(range) } label: {
                    Text(range.shortTitle)
                        .font(.system(size: 9, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.white : Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background {
                            Capsule(style: .continuous)
                                .fill(on ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.06))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var fanTitle: String {
        model.snapshot.fans.isEmpty && !model.snapshot.systemFans.isEmpty
            ? L("风扇（系统）", "風扇（系統）", "Fans (system)")
            : L("风扇", "風扇", "Fans")
    }

    private var fanEntries: [(name: String, rpm: Int, max: Int)] {
        let s = model.snapshot
        if s.fans.isEmpty {
            return s.systemFans.map { ($0.name, $0.rpm, 0) }
        }
        return s.fans.enumerated().map {
            (L("风扇", "風扇", "Fan") + " \($0.offset + 1)", $0.element, s.fanMax)
        }
    }

    private func engine(_ label: String, _ value: Int) -> some View {
        VStack(spacing: 5) {
            Text("\(value)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Meter(fraction: Double(value) / 100.0, color: ns(loadColor(Double(value) / 100.0)))
            Text(label).font(.system(size: 8.5)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    // ---- system

    private var systemTab: some View {
        let s = model.snapshot
        let c = model.cpu
        let sys = model.system
        return VStack(spacing: Metrics.gap) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 4), spacing: 7) {
                Tile(icon: "cpu", label: L("CPU 温度", "CPU 溫度", "CPU temp"),
                     value: c.temp.map { "\(TempUnit.value($0))" } ?? "—", unit: TempUnit.mark,
                     tint: c.temp.map { ns(tempColor($0)) } ?? .secondary)
                Tile(icon: "gauge.with.needle", label: L("CPU 负载", "CPU 負載", "CPU load"),
                     value: "\(Int((sys.cpuLoad * 100).rounded()))", unit: "%",
                     tint: ns(loadColor(sys.cpuLoad)))
                Tile(icon: "memorychip", label: L("内存", "記憶體", "Memory"),
                     value: ByteFormat.size(Int64(sys.memUsed)),
                     unit: "/ \(ByteFormat.size(Int64(sys.memTotal)))", tint: .purple)
                Tile(icon: "internaldrive", label: L("硬盘剩余", "硬碟剩餘", "Disk free"),
                     value: ByteFormat.size(sys.diskFree), tint: .teal)
            }

            Card("CPU", accessory: c.pluginLoaded ? nil : AnyView(
                Pill(text: L("未加载", "未載入", "not loaded"), tint: .red)
            )) {
                HStack(spacing: 8) {
                    Text(c.brand.isEmpty ? "CPU" : cpuShort)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let mode = c.mode {
                        Pill(text: L("模式 \(mode)", "模式 \(mode)", "mode \(mode)"))
                    }
                }
                .padding(.bottom, 2)
                if let t = c.temp, t >= 0 {
                    Line(icon: "thermometer.medium", label: L("封装温度", "封裝溫度", "Package"),
                         value: "\(TempUnit.value(t)) \(TempUnit.mark)", color: ns(tempColor(t)),
                         fraction: Double(t) / 110.0, barColor: ns(tempColor(t)), divider: false)
                }
                if let p = c.pMHz, p > 0 {
                    Line(icon: "bolt.fill", label: L("性能核峰值", "效能核峰值", "P-core peak"),
                         value: "\(p) MHz", color: .orange)
                }
                if let e = c.eMHz, e > 0 {
                    Line(icon: "bolt", label: L("能效核峰值", "效率核峰值", "E-core peak"),
                         value: "\(e) MHz", color: .teal)
                }
                if c.ac >= 0 {
                    Line(icon: "powerplug", label: L("供电", "供電", "Power source"),
                         value: c.ac > 0 ? L("交流电", "交流電", "mains") : L("电池", "電池", "battery"))
                }
                if c.writable {
                    HStack(spacing: 5) {
                        ForEach(0..<CPUStatus.profileNames.count, id: \.self) { index in
                            Button {
                                model.setProfile(index)
                            } label: {
                                Text(profileName(index))
                                    .font(.system(size: 10.5, weight: c.profile == index ? .semibold : .regular))
                                    .foregroundStyle(c.profile == index ? AnyShapeStyle(Color.white)
                                                                       : AnyShapeStyle(.secondary))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                                    .background {
                                        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        shape.fill(c.profile == index
                                                   ? Color.accentColor.opacity(0.85)
                                                   : Color.white.opacity(0.08))
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
            }

            Card(L("内存与存储", "記憶體與儲存", "Memory & storage")) {
                if sys.memTotal > 0 {
                    Line(icon: "memorychip", label: L("内存占用", "記憶體佔用", "Memory"),
                         value: ByteFormat.size(Int64(sys.memUsed)) + " / " + ByteFormat.size(Int64(sys.memTotal)),
                         color: ns(ReadingColor.of(sys.memFraction * 100, warn: 75, hot: 90, base: .labelColor)),
                         fraction: sys.memFraction,
                         barColor: ns(ReadingColor.of(sys.memFraction * 100, warn: 75, hot: 90,
                                                     base: .systemBlue)),
                         divider: false)
                }
                if sys.diskTotal > 0 {
                    Line(icon: "internaldrive", label: L("硬盘剩余", "硬碟剩餘", "Storage free"),
                         value: ByteFormat.size(sys.diskFree),
                         color: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90,
                                                   base: .labelColor)),
                         fraction: sys.diskUsedFraction,
                         barColor: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90,
                                                      base: .systemBlue)),
                         trailing: "\(Int((sys.diskUsedFraction * 100).rounded()))%")
                }
            }

            Card(L("网络与电源", "網路與電源", "Network & power")) {
                Line(icon: "arrow.down", label: L("下载", "下載", "Download"),
                     value: ByteFormat.rate(sys.netDown), divider: false)
                Line(icon: "arrow.up", label: L("上传", "上傳", "Upload"), value: ByteFormat.rate(sys.netUp))
                if sys.battery >= 0 {
                    Line(icon: sys.charging ? "bolt.fill" : "battery.100",
                         label: L("电池", "電池", "Battery"),
                         value: "\(sys.battery) %",
                         color: sys.battery <= 20 ? .red : (sys.battery <= 40 ? .orange : .primary),
                         fraction: Double(sys.battery) / 100.0,
                         barColor: sys.battery <= 20 ? .red : .green,
                         trailing: sys.charging ? L("充电", "充電", "charging") : nil)
                }
                Line(icon: "clock", label: L("运行时间", "運行時間", "Uptime"),
                     value: "\(Int(sys.uptime) / 3600)h \((Int(sys.uptime) % 3600) / 60)m")
                Line(icon: "cpu", label: L("CPU 负载", "CPU 負載", "CPU load"),
                     value: "\(Int((sys.cpuLoad * 100).rounded())) %",
                     fraction: sys.cpuLoad, barColor: ns(loadColor(sys.cpuLoad)))
            }

            Card(L("限制与链路", "限制與鏈路", "Limits & link")) {
                Line(icon: isThrottling(s.throttle) ? "exclamationmark.triangle" : "checkmark.circle",
                     label: L("降频原因", "降頻原因", "Throttle reason"),
                     value: throttleText(s.throttle),
                     color: isThrottling(s.throttle) ? .orange : .primary, divider: false)
                if s.limitMW > 0 {
                    Line(icon: "speedometer", label: L("功率上限", "功率上限", "Power limit"),
                         value: limitText(s))
                }
                if s.tgpPresent {
                    Line(icon: "powerplug", label: L("电源预算", "電源預算", "Power budget"), value: budgetText(s))
                }
                if s.pcieGen > 0 || s.pcieWidth > 0 {
                    Line(icon: "rectangle.split.3x1", label: "PCIe",
                         value: "\(s.pcieGen > 0 ? "Gen\(s.pcieGen)" : "") \(s.pcieWidth > 0 ? "x\(s.pcieWidth)" : "") · \(gts(s.pcieGen))")
                }
                if let v = s.vbios { Line(icon: "doc.text", label: "VBIOS", value: v) }
                if s.eccCorr > 0 || s.eccUncorr > 0 {
                    Line(icon: "checkmark.shield", label: "ECC",
                         value: L("校正 \(s.eccCorr) · 未校正 \(s.eccUncorr)",
                                  "校正 \(s.eccCorr) · 未校正 \(s.eccUncorr)",
                                  "cor \(s.eccCorr) · uncor \(s.eccUncorr)"))
                }
                if s.bar1Total > 0 {
                    Line(icon: "memorychip", label: "BAR1", value: bar1Text(s))
                }
            }

            Card(L("占用最高的进程", "佔用最高的進程", "Top GPU processes")) {
                if s.procList.isEmpty {
                    Text(L("没有活动客户端", "沒有活動客戶端", "No active clients"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                ForEach(Array(s.procList.prefix(5).enumerated()), id: \.offset) { index, entry in
                    let percent = Double(entry.raw) / 100.0
                    VStack(spacing: 0) {
                        if index > 0 { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
                        HStack(spacing: 9) {
                            if let icon = GPUProcess.icon(for: entry.pid) {
                                Image(nsImage: icon).resizable().frame(width: 15, height: 15)
                            } else {
                                Image(systemName: "app.dashed").font(.system(size: 10)).frame(width: 15)
                            }
                            Text(GPUProcess.name(for: entry.pid))
                                .font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 6)
                            Meter(fraction: percent / 100.0,
                                  color: percent >= 80 ? .red : (percent >= 50 ? .orange : .accentColor))
                                .frame(width: 46)
                            Text(String(format: "%.1f%%", percent))
                                .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                                .foregroundStyle(percent >= 80 ? Color.red
                                                 : (percent >= 50 ? Color.orange : Color.secondary))
                                .frame(width: 46, alignment: .trailing)
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    private func budgetText(_ s: Snapshot) -> String {
        if s.tgpEnable == 0 { return L("固定", "固定", "fixed") }
        if s.tgpAC < 0 { return L("跟随电源 · 未知", "跟隨電源 · 未知", "follows source · unknown") }
        if s.tgpAC > 0 { return L("跟随电源 · 交流", "跟隨電源 · 交流", "follows source · mains") }
        return L("跟随电源 · 电池", "跟隨電源 · 電池", "follows source · battery")
    }

    private func limitText(_ s: Snapshot) -> String {
        s.limitReqMW > 0 && s.limitReqMW != s.limitMW
            ? "\(watts(s.limitMW)) ← \(watts(s.limitReqMW))" : watts(s.limitMW)
    }

    private func profileName(_ index: Int) -> String {
        switch index {
        case 1:  return L("加速", "加速", "Boost")
        case 2:  return L("保护", "保護", "Safeguard")
        default: return L("普通", "普通", "Normal")
        }
    }

    private func gts(_ generation: Int) -> String {
        let table: [Int: Double] = [1: 2.5, 2: 5.0, 3: 8.0, 4: 16.0, 5: 32.0, 6: 64.0]
        guard let rate = table[generation] else { return "" }
        return String(format: "%.1f GT/s", rate)
    }

    // ---- lighting

    private var lightingTab: some View {
        VStack(spacing: Metrics.gap) {
            if !model.lightAvailable {
                Card(L("灯效", "燈效", "Lighting")) {
                    Text(L("找不到 MysticLight MS-1565。确认键盘灯效控制器已枚举（VID 1462 / PID 1601）。",
                           "找不到 MysticLight MS-1565。確認鍵盤燈效控制器已列舉（VID 1462 / PID 1601）。",
                           "MysticLight MS-1565 not present. Check that the keyboard lighting controller enumerates (VID 1462 / PID 1601)."))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Card(L("键盘", "鍵盤", "Keyboard")) {
                    HStack(spacing: 8) {
                        Text(L("效果", "效果", "Effect"))
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Picker("", selection: Binding(get: { model.light.effect },
                                                      set: { model.light.effect = $0 })) {
                            ForEach(LightEffect.allCases) { effect in
                                Text(effect.title).tag(effect.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                    }
                    sliderRow(L("速度", "速度", "Speed"),
                              value: Binding(get: { model.light.speed },
                                             set: { model.light.speed = $0 }),
                              range: 3...12, step: 1,
                              text: "\(Int(model.light.speed))s")
                    sliderRow(L("亮度", "亮度", "Brightness"),
                              value: Binding(get: { model.light.brightness },
                                             set: { model.light.brightness = $0 }),
                              range: 0.15...1.0, step: nil,
                              text: "\(Int(model.light.brightness * 100))%")
                }

                Card(L("灯区", "燈區", "Zones")) {
                    ForEach(0..<4, id: \.self) { index in
                        if index > 0 { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
                        HStack(spacing: 9) {
                            Text(L("灯区 \(index + 1)", "燈區 \(index + 1)", "Zone \(index + 1)"))
                                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .leading)
                            ColorPicker("", selection: colorBinding(index), supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 36)
                            ZoneStrip(rgb: model.light.zones[index].color, on: model.light.zones[index].on)
                            Toggle("", isOn: Binding(get: { model.light.zones[index].on },
                                                     set: { model.light.zones[index].on = $0 }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                .frame(width: 34)
                        }
                        .frame(height: 30)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        model.applyLighting()
                    } label: {
                        Label(L("应用", "套用", "Apply"), systemImage: "paintbrush.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)

                    Button {
                        model.restoreLighting()
                    } label: {
                        Label(L("交回 MSI Center", "交回 MSI Center", "Hand back to MSI Center"),
                              systemImage: "arrow.uturn.backward")
                            .font(.system(size: 11))
                    }
                    .glassButton()
                    .controlSize(.small)
                }

                Card(nil) {
                    if let message = model.lightMessage {
                        Text(message)
                            .font(.system(size: 10.5))
                            .foregroundStyle(model.lightOK ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SwitchRow(title: L("启动时应用已保存的灯效", "啟動時套用已儲存的燈效",
                                       "Apply the saved lighting at launch"),
                              isOn: Binding(
                                get: {
                                    UserDefaults.standard.object(forKey: "lightAutoApply") == nil
                                        ? true : UserDefaults.standard.bool(forKey: "lightAutoApply")
                                },
                                set: { UserDefaults.standard.set($0, forKey: "lightAutoApply") }))
                    Text(L("只写控制器的 RAM：闪存里 MSI Center 的配置不会被修改，Windows 启动时仍读取它自己的设置。",
                           "只寫控制器的 RAM：快閃裡 MSI Center 的設定不會被修改，Windows 啟動時仍讀取它自己的設定。",
                           "RAM only: the profile MSI Center saved in the controller's flash is never written, so Windows keeps its own settings at boot."))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double?, text: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 62, alignment: .leading)
            if let step {
                Slider(value: value, in: range, step: step)
            } else {
                Slider(value: value, in: range)
            }
            Text(text)
                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    private func colorBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: {
                let c = model.light.zones[index].color
                return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
            },
            set: { new in
                let ns = NSColor(new).usingColorSpace(.sRGB) ?? .white
                model.light.zones[index].color = RGB(r: Double(ns.redComponent),
                                                     g: Double(ns.greenComponent),
                                                     b: Double(ns.blueComponent))
            }
        )
    }

    // ---- clean

    private var cleanTab: some View {
        let sys = model.system
        return VStack(spacing: Metrics.gap) {
            Card(L("智能清理", "智慧清理", "Smart Care"),
                 tint: model.cleanable > 0 ? .accentColor : nil,
                 accessory: model.scanning ? AnyView(ProgressView().controlSize(.mini)) : nil) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if model.scanning {
                        Text(L("正在扫描…", "正在掃描…", "Scanning…"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else if model.cleanable >= 0 {
                        Text(ByteFormat.size(model.cleanable))
                            .font(.system(size: 26, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text(L("可清理", "可清理", "ready to clean"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text(L("尚未扫描", "尚未掃描", "Not scanned yet"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if model.cleanable >= 0 && !model.scanning {
                        Text("\(model.cleanCount) " + L("项", "項", "items"))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }

                /* How the junk is spread: one bar per group, scaled to the biggest group. */
                if !model.cleanGroups.isEmpty && !model.scanning {
                    let biggest = max(1, model.cleanGroups.map { $0.bytes }.max() ?? 1)
                    VStack(spacing: 6) {
                        ForEach(Array(model.cleanGroups.enumerated()), id: \.offset) { _, group in
                            HStack(spacing: 8) {
                                Text(group.title)
                                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .frame(width: 108, alignment: .leading)
                                Meter(fraction: Double(group.bytes) / Double(biggest), color: .accentColor)
                                Text(ByteFormat.size(group.bytes))
                                    .font(.system(size: 10)).monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 60, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                HStack(spacing: 8) {
                    Button {
                        model.scanCleanable()
                    } label: {
                        Label(L("扫描", "掃描", "Scan"), systemImage: "magnifyingglass")
                            .font(.system(size: 11.5)).frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .controlSize(.small)

                    Button {
                        model.app?.smartCare()
                        PanelController.shared.close()
                    } label: {
                        Label(L("一键清理", "一鍵清理", "Smart Care"), systemImage: "sparkles")
                            .font(.system(size: 11.5, weight: .medium)).frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(model.scanning)
                }
                .padding(.top, 4)
            }

            if sys.diskTotal > 0 {
                Card(L("存储", "儲存", "Storage")) {
                    Line(icon: "internaldrive", label: L("已用", "已用", "Used"),
                         value: ByteFormat.size(sys.diskTotal - sys.diskFree) + " / "
                             + ByteFormat.size(sys.diskTotal),
                         color: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90,
                                                   base: .labelColor)),
                         fraction: sys.diskUsedFraction,
                         barColor: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90,
                                                      base: .systemBlue)),
                         divider: false)
                    Line(icon: "memorychip", label: L("内存", "記憶體", "Memory"),
                         value: ByteFormat.size(Int64(sys.memUsed)) + " / " + ByteFormat.size(Int64(sys.memTotal)),
                         fraction: sys.memFraction, barColor: .purple)
                }
            }

            Card(L("工具", "工具", "Tools")) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                          spacing: 8) {
                    tool("trash.slash", L("系统垃圾", "系統垃圾", "System junk"),
                         L("缓存、日志、废纸篓", "快取、日誌、垃圾桶", "Caches, logs, Trash"), .blue) {
                        model.app?.scanJunk()
                    }
                    tool("doc.zipper", L("大文件", "大檔案", "Large files"),
                         L("超过 200 MB", "超過 200 MB", "over 200 MB"), .indigo) {
                        model.app?.showLargeFiles()
                    }
                    tool("chart.pie", L("存储分析", "儲存分析", "Space lens"),
                         L("按文件夹统计", "按檔案夾統計", "folder sizes"), .teal) {
                        model.app?.showSpaceLens()
                    }
                    tool("minus.square", L("卸载应用", "解除安裝", "Uninstall"),
                         L("连同支持文件", "連同支援檔案", "with leftovers"), .pink) {
                        model.app?.showUninstaller()
                    }
                    tool("shield.lefthalf.filled", L("广告软件", "廣告軟體", "Adware"),
                         L("检查启动项", "檢查啟動項", "startup check"), .orange) {
                        model.app?.showThreats()
                    }
                    tool("list.bullet.rectangle", L("登录项", "登入項目", "Login items"),
                         L("后台代理", "背景代理", "background agents"), .green) {
                        model.app?.showLoginItems()
                    }
                    tool("trash", L("清空废纸篓", "清空垃圾桶", "Empty Trash"),
                         L("不可撤销", "無法復原", "not reversible"), .red) {
                        model.app?.emptyTrashNow()
                    }
                    tool("scissors", L("文件粉碎", "檔案粉碎", "Shredder"),
                         L("覆盖后删除", "覆寫後刪除", "overwrite"), .brown) {
                        model.app?.openShredder()
                    }
                }
            }

            Card(L("维护", "維護", "Maintenance")) {
                ForEach(Array(maintenanceItems.enumerated()), id: \.offset) { index, item in
                    Button {
                        model.app?.runMaintenance(item)
                        PanelController.shared.close()
                    } label: {
                        VStack(spacing: 0) {
                            if index > 0 {
                                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
                            }
                            HStack(spacing: 9) {
                                Image(systemName: "wrench.and.screwdriver")
                                    .font(.system(size: 10.5)).frame(width: 15).foregroundStyle(.tertiary)
                                Text(item.title).font(.system(size: 11.5))
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// One glass slider: name on the left, value on the right, slider under it, note under that.
private struct GlassSlider: View {
    var title: String
    var detail: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format: String = "%.2f"
    var onChange: ((Double) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                Text(String(format: format, value))
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Slider(value: $value, in: range)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .onChange(of: value) { newValue in onChange?(newValue) }
            Text(detail)
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
        }
        .padding(.vertical, 1)
    }
}

/// One preset tile: glyph, name and what it changes.
    private func presetButton(_ preset: PerformancePreset) -> some View {
        let on = model.preset == preset
        return Button {
            withAnimation(.snappy(duration: 0.2)) { model.apply(preset) }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: preset.symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(preset.title)
                    .font(.system(size: 10.5, weight: on ? .semibold : .medium))
                Text(preset.detail)
                    .font(.system(size: 8))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(on ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background {
                let shape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                shape.fill(on ? preset.tint.opacity(0.58) : Color.white.opacity(0.08))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var maintenanceItems: [NSMenuItem] {
        Cleaner.Maintenance.allCases.map { task in
            let item = NSMenuItem(title: task.title, action: nil, keyEquivalent: "")
            item.tag = task.rawValue
            return item
        }
    }

    private func tool(_ symbol: String, _ title: String, _ detail: String, _ tint: Color,
                      _ action: @escaping () -> Void) -> some View {
        ToolTile(symbol: symbol, title: title, detail: detail, tint: tint) {
            action()
            PanelController.shared.close()
        }
    }

    // ---- settings

    /// One line for the face unlock card: what the controller is doing, or what is still missing.
    private var unlockStatusText: String {
        switch unlock.state {
        case .scanning: return L("正在扫描…", "正在掃描…", "Scanning…")
        case .unlocked: return L("匹配成功，已输入密码", "符合成功，已輸入密碼", "Matched; password typed")
        case .timedOut: return L("未匹配，摄像头已关闭", "未符合，攝影機已關閉", "No match; camera off")
        case .idle:
            if face.enrolledCount == 0 || !hasPassword {
                return L("请先登记人脸并保存密码", "請先登記臉部並儲存密碼", "Enroll a face and save the password first")
            }
            if !unlock.accessibilityTrusted {
                return L("等待“辅助功能”权限", "等待「輔助使用」權限", "Waiting for Accessibility permission")
            }
            return L("等待锁定屏幕", "等待鎖定畫面", "Waiting for the lock screen")
        }
    }

    // ---- face

    /// Overall readiness of face unlock, shown in the hero card.
    private var faceReadiness: (title: String, detail: String, symbol: String, tint: Color) {
        if !FaceEngineBox.shared.isReady {
            return (L("Face engine not ready", "臉部引擎未就緒", "Face engine not ready"),
                    FaceEngineBox.shared.loadError ?? L("The face models could not be loaded.",
                                                       "無法載入臉部模型。", "The face models could not be loaded."),
                    "exclamationmark.triangle.fill", .orange)
        }
        if face.enrolledCount == 0 {
            return (L("Set up Face Unlock", "設定臉部解鎖", "Set up Face Unlock"),
                    L("Enroll your face to unlock the lock screen and approve sudo.",
                       "登記臉部以解鎖鎖定畫面並核准 sudo。",
                       "Enroll your face to unlock the lock screen and approve sudo."),
                    "faceid", .accentColor)
        }
        if !unlock.cameraAuthorized {
            return (L("Camera permission needed", "需要攝影機權限", "Camera permission needed"),
                    L("Allow Camera for this app so face unlock can scan.",
                       "允許本應用程式使用攝影機，臉部解鎖才能掃描。",
                       "Allow Camera for this app so face unlock can scan."),
                    "camera.fill", .orange)
        }
        if !unlock.accessibilityTrusted {
            return (L("Accessibility permission needed", "需要輔助使用權限", "Accessibility permission needed"),
                    L("Allow Accessibility so the app can type your password.",
                       "允許輔助使用，應用程式才能替你輸入密碼。",
                       "Allow Accessibility so the app can type your password."),
                    "hand.raised.fill", .orange)
        }
        if !hasPassword {
            return (L("Save your login password", "儲存登入密碼", "Save your login password"),
                    L("The lock screen needs it to sign you in after a match.",
                       "比對成功後需要它來登入鎖定畫面。",
                       "The lock screen needs it to sign you in after a match."),
                    "lock.fill", .orange)
        }
        return (L("Face unlock is ready", "臉部解鎖已就緒", "Face unlock is ready"),
                L("Use your face to unlock the lock screen and approve sudo.",
                   "用臉部解鎖鎖定畫面並核准 sudo。",
                   "Use your face to unlock the lock screen and approve sudo."),
                "faceid", .green)
    }

    private func faceSectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 8.5, weight: .semibold))
            .kerning(0.5)
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
    }

    private var faceTab: some View {
        let ready = faceReadiness
        return VStack(spacing: Metrics.gap) {
            /* Hero: state, requirements and enrollment actions. */
            Card(tint: ready.tint) {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        Circle().fill(ready.tint.opacity(0.16)).frame(width: 46, height: 46)
                        Image(systemName: ready.symbol)
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(ready.tint)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ready.title)
                            .font(.system(size: 14, weight: .semibold))
                        Text(ready.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                }
                HStack(spacing: 7) {
                    FacePill(text: face.enrolledCount > 0
                             ? L("\(face.enrolledCount) samples", "\(face.enrolledCount) 個樣本", "\(face.enrolledCount) samples")
                             : L("No face yet", "尚未登記", "No face yet"),
                             ok: face.enrolledCount >= 5)
                    FacePill(text: L("Camera", "攝影機", "Camera"), ok: unlock.cameraAuthorized)
                    FacePill(text: L("Accessibility", "輔助使用", "Accessibility"), ok: unlock.accessibilityTrusted)
                    FacePill(text: L("Password", "密碼", "Password"), ok: hasPassword)
                }
                if let message = face.error {
                    faceWarning(message, actionTitle: nil, action: nil)
                }
                if !unlock.cameraAuthorized {
                    faceWarning(L("Allow Camera for this app so face unlock can scan.",
                                  "允許本應用程式使用攝影機，臉部解鎖才能掃描。",
                                  "Allow Camera for this app so face unlock can scan."),
                                actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                        unlock.openCameraSettings()
                    }
                }
                if !unlock.accessibilityTrusted {
                    faceWarning(L("Allow Accessibility so the app can type the password for you.",
                                  "允許輔助使用，應用程式才能替你輸入密碼。",
                                  "Allow Accessibility so the app can type the password for you."),
                                actionTitle: L("Open Settings", "開啟設定", "Open Settings")) {
                        unlock.openAccessibilitySettings()
                    }
                }
                HStack(spacing: 8) {
                    Button(L("Enroll face…", "登記臉部…", "Enroll face…")) { EnrollWindowController.shared.open() }
                        .glassButton(prominent: true)
                        .font(.system(size: 11))
                    Button(L("Remove data", "刪除資料", "Remove data")) { face.removeAll() }
                        .glassButton()
                        .font(.system(size: 11))
                        .disabled(face.enrolledCount == 0)
                    Button(diagnosticsCopied
                           ? L("Copied", "已複製", "Copied")
                           : L("Copy diagnostics", "複製診斷資訊", "Copy diagnostics")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(FaceDiagnostics.text(), forType: .string)
                        diagnosticsCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { diagnosticsCopied = false }
                    }
                    .glassButton()
                    .font(.system(size: 11))
                    Spacer(minLength: 0)
                }
                Text(L("Camera frames stay on this Mac; no photo is saved. Each face keeps 512 numbers, AES-GCM sealed with a key in a local 0600 file.",
                       "攝影機畫面只在本機處理，不儲存照片；每張臉只儲存 512 個數字，用 AES-GCM 加密，密鑰以 0600 權限儲存在本機檔案中。",
                       "Camera frames stay on this Mac; no photo is saved. Each face keeps 512 numbers, AES-GCM sealed with a key in a local 0600 file."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            /* Lock screen: switch, status, password and threshold. */
            Card(L("Lock screen", "鎖定畫面", "Lock screen")) {
                SwitchRow(title: L("Unlock the lock screen with my face", "鎖屏時刷臉解鎖", "Unlock the lock screen with my face"),
                          detail: L("Scan the camera on the lock screen and type your password after a match",
                                    "鎖屏時自動掃描攝影機，符合後替你輸入密碼",
                                    "Scan the camera on the lock screen and type your password after a match"),
                          isOn: Binding(get: { unlock.enabled }, set: { unlock.enabled = $0 }))
                if unlock.enabled || unlock.state != .idle {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(unlock.state == .unlocked ? Color.green
                                  : (unlock.state == .scanning ? Color.accentColor : Color.secondary.opacity(0.6)))
                            .frame(width: 6, height: 6)
                        Text(unlockStatusText)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.vertical, 2)
                faceSectionLabel(L("Login password", "登入密碼", "Login password"))
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    SecureField(L("Login password", "登入密碼", "Login password"), text: $facePassword)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity)
                    Button(hasPassword ? L("Update", "更新", "Update") : L("Save", "儲存", "Save")) {
                        hasPassword = PasswordStore.shared.setPassword(facePassword)
                        facePassword = ""
                    }
                    .glassButton(prominent: !hasPassword)
                    .font(.system(size: 11))
                    .disabled(facePassword.isEmpty)
                    if hasPassword {
                        FacePill(text: L("Saved", "已儲存", "Saved"), ok: true)
                        Button(L("Clear", "清除", "Clear")) {
                            PasswordStore.shared.clear()
                            hasPassword = false
                        }
                        .glassButton()
                        .font(.system(size: 11))
                    }
                }
                Text(L("AES-GCM sealed on this Mac; the key is a local 0600 file. The password is only typed after a face match.",
                       "以 AES-GCM 加密儲存，密鑰是本機 0600 檔案；只在刷臉成功後用於輸入鎖屏。",
                       "AES-GCM sealed on this Mac; the key is a local 0600 file. The password is only typed after a face match."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                GlassSlider(title: L("Match threshold", "符合門檻", "Match threshold"),
                            detail: L("Higher is stricter; the default 0.42 suits the current model",
                                       "越高越嚴格；預設 0.42 適合目前模型",
                                       "Higher is stricter; the default 0.42 suits the current model"),
                            value: Binding(get: { unlock.threshold }, set: { unlock.threshold = $0 }),
                            range: 0.30...0.65)
                if let suggested = face.suggestedThreshold {
                    HStack(spacing: 8) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(L("Suggested from your samples: \(String(format: "%.2f", suggested))",
                               "依你的樣本建議：\(String(format: "%.2f", suggested))",
                               "Suggested from your samples: \(String(format: "%.2f", suggested))"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button(L("Use", "套用", "Use")) { unlock.threshold = Double(suggested) }
                            .glassButton()
                            .font(.system(size: 10))
                            .disabled(abs(unlock.threshold - Double(suggested)) < 0.005)
                    }
                }
                SwitchRow(title: L("Require a slight head movement (liveness)",
                                   "需要輕微移動頭部（活體檢測）",
                                   "Require a slight head movement (liveness)"),
                          detail: L("A still photo cannot pass; move your head a little during the scan",
                                    "靜止照片無法通過；掃描時頭部稍微動一下",
                                    "A still photo cannot pass; move your head a little during the scan"),
                          isOn: Binding(get: { unlock.livenessEnabled }, set: { unlock.livenessEnabled = $0 }))
            }

            /* Notch HUD: live preview and tuning, two columns. */
            Card(L("Notch HUD", "瀏海 HUD", "Notch HUD"),
                 accessory: AnyView(Button(L("Preview", "預覽", "Preview")) { notch.previewNotch() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary))) {
                SwitchRow(title: L("Show the notch while scanning", "掃描時顯示瀏海", "Show the notch while scanning"),
                          detail: L("An island-style scanner at the top of the screen",
                                    "在螢幕頂端顯示動態島式掃描動畫",
                                    "An island-style scanner at the top of the screen"),
                          isOn: Binding(get: { notch.enabled }, set: { notch.enabled = $0 }))
                if notch.enabled {
                    faceSectionLabel(L("Scanning size", "掃描尺寸", "Scanning size"))
                    HStack(alignment: .top, spacing: 14) {
                        GlassSlider(title: L("Width", "寬度", "Width"),
                                    detail: L("Width of the notch while scanning", "掃描時瀏海的寬度", "Width of the notch while scanning"),
                                    value: Binding(get: { notch.notchOpenWidth }, set: { notch.notchOpenWidth = $0 }),
                                    range: 180...340, format: "%.0f")
                        GlassSlider(title: L("Height", "高度", "Height"),
                                    detail: L("Height of the notch while scanning", "掃描時瀏海的高度", "Height of the notch while scanning"),
                                    value: Binding(get: { notch.notchOpenHeight }, set: { notch.notchOpenHeight = $0 }),
                                    range: 32...72, format: "%.0f")
                    }
                    faceSectionLabel(L("Idle size", "閒置尺寸", "Idle size"))
                    HStack(alignment: .top, spacing: 14) {
                        GlassSlider(title: L("Width", "寬度", "Width"),
                                    detail: L("Width of the notch at rest", "閒置時瀏海的寬度", "Width of the notch at rest"),
                                    value: Binding(get: { notch.notchClosedWidth }, set: { notch.notchClosedWidth = $0 }),
                                    range: 120...220, format: "%.0f")
                        GlassSlider(title: L("Height", "高度", "Height"),
                                    detail: L("Height of the notch at rest", "閒置時瀏海的高度", "Height of the notch at rest"),
                                    value: Binding(get: { notch.notchClosedHeight }, set: { notch.notchClosedHeight = $0 }),
                                    range: 18...40, format: "%.0f")
                    }
                    faceSectionLabel(L("Shape and glass", "形狀與玻璃", "Shape and glass"))
                    HStack(alignment: .top, spacing: 14) {
                        GlassSlider(title: L("Top corner radius", "頂部圓角", "Top corner radius"),
                                    detail: L("Rounding of the top flare", "瀏海頂部凹陷的圓角", "Rounding of the top flare"),
                                    value: Binding(get: { notch.notchTopRadiusOpen }, set: { notch.notchTopRadiusOpen = $0; notch.notchTopRadiusClosed = min($0, notch.notchTopRadiusClosed) }),
                                    range: 6...24, format: "%.0f")
                        GlassSlider(title: L("Bottom corner radius", "底部圓角", "Bottom corner radius"),
                                    detail: L("Rounding of the bottom corners", "瀏海底部的圓角", "Rounding of the bottom corners"),
                                    value: Binding(get: { notch.notchBottomRadiusOpen }, set: { notch.notchBottomRadiusOpen = $0; notch.notchBottomRadiusClosed = min($0, notch.notchBottomRadiusClosed) }),
                                    range: 10...32, format: "%.0f")
                    }
                    HStack(alignment: .top, spacing: 14) {
                        GlassSlider(title: L("Glass darkness", "玻璃濃度", "Glass darkness"),
                                    detail: L("How dark the notch background is", "瀏海背景的深色濃度", "How dark the notch background is"),
                                    value: Binding(get: { notch.notchSmoke }, set: { notch.notchSmoke = $0 }),
                                    range: 0.10...0.60)
                        GlassSlider(title: L("Glass highlight", "玻璃高光", "Glass highlight"),
                                    detail: L("Strength of the top highlight", "瀏海頂部的高光強度", "Strength of the top highlight"),
                                    value: Binding(get: { notch.notchHighlight }, set: { notch.notchHighlight = $0 }),
                                    range: 0.05...0.45)
                    }
                }
            }

            /* sudo through PAM. */
            Card("sudo") {
                SwitchRow(title: L("Approve sudo with my face", "用臉部核准 sudo", "Approve sudo with my face"),
                          detail: L("Works for sudo in Terminal; GUI admin prompts do not use PAM and still ask for the password",
                                    "只對終端機裡的 sudo 有效；圖形介面的管理員提示不走 PAM，仍要密碼",
                                    "Works for sudo in Terminal; GUI admin prompts do not use PAM and still ask for the password"),
                          isOn: Binding(get: { pam.enabled }, set: { pam.enabled = $0 }))
                if pam.enabled {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(pam.listening ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(pam.listening
                             ? L("PAM service is listening", "PAM 服務正在監聽", "PAM service is listening")
                             : L("PAM module missing or service not running", "PAM 模組未安裝或服務未啟動", "PAM module missing or service not running"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func faceWarning(_ text: String, actionTitle: String?, action: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .glassButton()
                    .font(.system(size: 10))
            }
        }
    }

    private var settingsTab: some View {
        VStack(spacing: Metrics.gap) {
            Card(L("预设", "預設", "Presets")) {
                HStack(spacing: 7) {
                    ForEach(PerformancePreset.allCases) { preset in
                        presetButton(preset)
                    }
                }
                if let message = model.presetMessage {
                    Text(message)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .padding(.top, 1)
                }
            }

            Card(L("提醒", "提醒", "Alerts")) {
                SwitchRow(title: L("温度提醒", "溫度提醒", "Temperature alert"),
                          detail: L("达到上限时发送一条系统通知", "達到上限時傳送一則系統通知",
                                    "One system notification at the limit"),
                          isOn: Binding(get: { model.tempAlertCelsius > 0 },
                                        set: { on in
                                            let current = model.tempAlertCelsius > 0
                                                ? model.tempAlertCelsius : 85
                                            model.setTempAlert(on ? current : 0)
                                        }))
                if model.tempAlertCelsius > 0 {
                    HStack(spacing: 2) {
                        ForEach([80, 85, 90], id: \.self) { celsius in
                            let on = model.tempAlertCelsius == celsius
                            Button { model.setTempAlert(celsius) } label: {
                                Text("\(celsius) °C")
                                    .font(.system(size: 9.5, weight: on ? .semibold : .regular))
                                    .foregroundStyle(on ? Color.white : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background {
                                        Capsule(style: .continuous)
                                            .fill(on ? Color.accentColor.opacity(0.85)
                                                     : Color.white.opacity(0.06))
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 1)
                }
                SwitchRow(title: L("降频提醒", "降頻提醒", "Throttling alert"),
                          detail: L("GPU 开始降频时提醒", "GPU 開始降頻時提醒",
                                    "Warn when the card starts to throttle"),
                          isOn: Binding(get: { model.throttleAlertOn },
                                        set: { model.setThrottleAlert($0) }))
            }

            Card(L("菜单栏字段", "選單列欄位", "Menu bar fields")) {
                let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 3) {
                    OptionRow(title: L("GPU 温度", "GPU 溫度", "GPU temperature"), key: "showTemp", model: model)
                    OptionRow(title: L("GPU 负载", "GPU 負載", "GPU load"), key: "showUtil", model: model)
                    OptionRow(title: L("频率", "頻率", "Clocks"), key: "showClocks", model: model)
                    OptionRow(title: L("功耗", "功耗", "Power"), key: "showPower", model: model)
                    OptionRow(title: L("显存", "顯存", "VRAM"), key: "showVRAM", model: model)
                    OptionRow(title: L("风扇", "風扇", "Fans"), key: "showFan", model: model)
                    OptionRow(title: L("CPU 负载", "CPU 負載", "CPU load"), key: "showCPULoad", model: model)
                    OptionRow(title: L("CPU 温度", "CPU 溫度", "CPU temperature"), key: "showCPUTemp", model: model)
                    OptionRow(title: L("内存", "記憶體", "Memory"), key: "showRAM", model: model)
                    OptionRow(title: L("硬盘剩余", "硬碟剩餘", "Storage free"), key: "showDisk", model: model)
                    OptionRow(title: L("网络", "網路", "Network"), key: "showNet", model: model)
                    OptionRow(title: L("电池", "電池", "Battery"), key: "showBattery", model: model)
                }
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.vertical, 3)
                OptionRow(title: L("按数值着色", "依數值著色", "Colour by value"), key: "colorReadings", model: model)
            }

            Card(L("风扇", "風扇", "Fans")) {
                SwitchRow(title: L("按真实转速旋转", "依真實轉速旋轉", "Spin at the true speed"),
                          detail: L("关闭后转子只用缓慢的示意速度", "關閉後轉子只用緩慢的示意速度",
                                    "Off: the rotor turns at a slow sample speed"),
                          isOn: Binding(get: { FanSettings.useTrueSpeed },
                                        set: {
                                            FanSettings.useTrueSpeed = $0
                                            UserDefaults.standard.set($0, forKey: "fanTrueSpeed")
                                        }))
            }

            Card(L("液态玻璃", "液態玻璃", "Liquid glass"),
                 accessory: AnyView(Button(L("重置", "重設", "Reset")) { tuning.reset() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary))) {
                SwitchRow(title: L("液态玻璃", "液態玻璃", "Liquid glass"),
                          detail: L("使用系统的液态玻璃效果", "使用系統的液態玻璃效果",
                                    "Use the system Liquid Glass material"),
                          isOn: $tuning.liquid)
                SwitchRow(title: L("白色内容", "白色內容", "White ink"),
                          detail: L("文字、图标和图表全部变白；玻璃不变", "文字、圖示和圖表全部變白；玻璃不變",
                                    "Text, icons and graphs all turn white; the glass does not change"),
                          isOn: Binding(get: { tuning.light },
                                        set: { tuning.setLight($0) }))
                /* The two frosts only exist in the fallback plate. With the system glass the wallpaper is
                 * already bent by the glass, so these switches would do nothing and are hidden. */
                if !(tuning.liquid && GlassTuning.liquidAvailable) {
                    SwitchRow(title: L("背景模糊", "背景模糊", "Backdrop blur"),
                              detail: L("把面板和小组件后面的壁纸磨砂", "把面板和小工具後面的桌布磨砂",
                                        "Frost the wallpaper behind the panel and the widget"),
                              isOn: $tuning.blur)
                    if tuning.blur {
                        SwitchRow(title: L("更强的模糊", "更強的模糊", "Stronger blur"),
                                  detail: L("磨砂更浓，文字更清楚", "磨砂更濃，文字更清楚",
                                            "Heavier frost, easier to read"),
                                  isOn: $tuning.strongBlur)
                    }
                }
                /* The two sheet sliders are the veil of the fallback plate. Real glass has no tint, so with
                 * the system glass they would do nothing and are hidden, like the blur switches above. */
                if !(tuning.liquid && GlassTuning.liquidAvailable) {
                GlassSlider(title: L("面板", "面板", "Panel"),
                            detail: L("面板底色的浓度", "面板底色的濃度",
                                    "How dark the panel sheet is"),
                            value: $tuning.panel, range: 0.05...0.80)
                }
                GlassSlider(title: L("模块", "模組", "Modules"),
                            detail: L("每个模块的底色浓度", "每個模組的底色濃度",
                                       "How strong the veil under a module is"),
                            value: $tuning.card, range: 0.02...0.24)
                if !(tuning.liquid && GlassTuning.liquidAvailable) {
                GlassSlider(title: L("小组件", "小工具", "Widget"),
                            detail: L("桌面小组件的底色浓度", "桌面小工具的底色濃度",
                                       "How strong the desktop widget plate is"),
                            value: $tuning.widget, range: 0.02...0.30)
                }
                GlassSlider(title: L("圆角", "圓角", "Corner radius"),
                            detail: L("面板和小组件的圆角", "面板和小工具的圓角",
                                       "Panel and widget corners"),
                            value: $tuning.radius, range: 14...36, format: "%.0f")
            }

            Card(L("应用", "應用程式", "Application")) {
                SwitchRow(title: L("开机自启动", "開機自動啟動", "Start at login"),
                          isOn: Binding(get: { model.loginEnabled },
                                        set: { _ in model.toggleLoginItem() }))
                Text(L("右键菜单栏图标可打开全部工具；左键打开这个面板。",
                       "右鍵選單列圖示可開啟全部工具；左鍵開啟這個面板。",
                       "Right-click the menu bar icon for every tool; left-click opens this panel."))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Card(L("关于", "關於", "About")) {
                Line(icon: "display", label: "GPU", value: gpuShort, divider: false)
                Line(icon: "cpu", label: "CPU", value: cpuShort)
                Line(icon: "memorychip", label: L("内存", "記憶體", "Memory"),
                     value: ByteFormat.size(Int64(model.system.memTotal)))
                Line(icon: "gearshape", label: L("版本", "版本", "Version"), value: versionText)
            }
        }
    }
}

// ---------------------------------------------------------------- off-screen render

/// Draws one dashboard tab into a PNG, used by --dashboard-png to check the layout from a terminal.
@MainActor
func renderDashboard(to path: String, tab: String) -> Bool {
    UIFlags.glass = false      // ImageRenderer draws plain fills instead of the glass effect
    let model = MonitorModel()
    model.alertsEnabled = false      // a render must never post a notification
    model.refresh()
    model.refresh()            // two samples, so the graphs have something to draw
    let view: DashboardView
    switch tab {
    case "system":   view = DashboardView(model: model, initialTab: .system, flatRender: true)
    case "lighting": view = DashboardView(model: model, initialTab: .lighting, flatRender: true)
    case "face":     view = DashboardView(model: model, initialTab: .face, flatRender: true)
    case "mouse":    view = DashboardView(model: model, initialTab: .mouse, flatRender: true)
    case "input":    view = DashboardView(model: model, initialTab: .input, flatRender: true)
    case "macro":    view = DashboardView(model: model, initialTab: .macro, flatRender: true)
    case "ntfs":     view = DashboardView(model: model, initialTab: .ntfs, flatRender: true)
    case "clean":    view = DashboardView(model: model, initialTab: .clean, flatRender: true)
    case "settings": view = DashboardView(model: model, initialTab: .settings, flatRender: true)
    default:         view = DashboardView(model: model, initialTab: .overview, flatRender: true)
    }
    let renderer = ImageRenderer(content: view.frame(width: PanelSize.width, height: PanelSize.height)
        .environment(\.colorScheme, .dark))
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
