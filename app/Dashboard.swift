// Dashboard.swift — the tabbed popover dashboard.
//
// Four readings tabs plus Settings: Overview (rings, clocks, fans, engines), System (CPU, memory, storage,
// network, limits, GPU clients), Lighting (MSI Mystic Light, four zones), Clean (the cleaner tools) and
// Settings (menu bar fields, fan speed, login item, saved lighting).
//
// The values are pushed in by MonitorModel, which the app delegate refreshes on the same 2 s tick that drives
// the menu bar readout, so nothing here polls on its own.

import AppKit
import SwiftUI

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
    @Published var scanning = false

    /// Set by PanelController when the popover opens, so the Clean tab can reach the app's own actions.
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
            DispatchQueue.main.async {
                self.cleanable = bytes
                self.cleanCount = count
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

    func toggleLoginItem() -> Bool {
        guard let app else { return LoginItem.isEnabled }
        if LoginItem.isEnabled { LoginItem.disable() } else { _ = LoginItem.enable() }
        app.rebuildOptionMenus()
        return LoginItem.isEnabled
    }
}

// ---------------------------------------------------------------- liquid glass

/// The panel is a transparent window and draws its own Liquid Glass sheet (macOS 26). ImageRenderer cannot
/// capture a glass effect, so the off-screen layout check turns it off and uses plain fills instead — the
/// frames and paddings are identical, only the material differs.
enum UIFlags {
    static var glass = true
}

/// One spacing scale for the whole panel, so every gap is a multiple of the same 2 pt step and nothing is
/// a number of its own: outer inset, gap between sections, padding inside a card, gap between rows.
enum Metrics {
    static let outer: CGFloat = 14
    static let section: CGFloat = 12
    static let card: CGFloat = 14
    static let row: CGFloat = 10
    static let radius: CGFloat = 22          // the panel; the cards inside are concentric with it
    static let cardRadius: CGFloat = 12
    static let pillRadius: CGFloat = 999     // capsule
}

/// The name the Mac shows in Sharing: the header names the whole machine, not only the card inside it.
enum Computer {
    static var name: String {
        if let local = Host.current().localizedName, !local.isEmpty { return local }
        return ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
    }
}

extension View {
    /// The panel is the only Liquid Glass surface in the window (Apple: Liquid Glass belongs to the floating
    /// controls, and stacking glass on glass muddies the hierarchy). The glass is drawn *behind* the clipped
    /// content and is not clipped itself, so the edge shows the material's own rim instead of a clip seam —
    /// the dark second outline the old clip-then-glass order left behind.
    @ViewBuilder func panelGlass() -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.radius, style: .continuous)
        if #available(macOS 26.0, *), UIFlags.glass {
            /* The clip goes last, over the glass too: a glass layer that reaches the window's square
             * bounds leaves a faint dark film in the four corners, and the window shadow then draws that
             * as a black rectangle poking out around the rounded panel. Clipped, the corners are empty, so
             * the shadow follows the same curve. */
            self.background { Color.clear.glassEffect(.regular, in: shape) }
                .clipShape(shape)
        } else if UIFlags.glass {
            self.background(shape.fill(.regularMaterial)).clipShape(shape)
        } else {
            self.background(shape.fill(Color(nsColor: .windowBackgroundColor))).clipShape(shape)
        }
    }

    /// The content layer: a flat fill plus one hairline, which is what Apple puts on top of glass (fills,
    /// transparency and vibrancy — not a second glass effect). Cards, tiles, pills and the selected tab all
    /// take this same surface, so they read as one family.
    func contentSurface(_ tint: Color = .white, fill: Double = 0.05, stroke: Double = 0.08,
                        radius: CGFloat = Metrics.cardRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(tint.opacity(UIFlags.glass ? fill : fill * 1.8)))
            .overlay(shape.strokeBorder(tint.opacity(UIFlags.glass ? stroke : stroke * 1.6), lineWidth: 1))
    }

    /// A card: content surface with the concentric radius (panel 22 ≙ card 12 at the 14 pt inset).
    func glassCard(radius: CGFloat = Metrics.cardRadius) -> some View {
        contentSurface(.white, fill: 0.045, stroke: 0.07, radius: radius)
    }

    /// A pill. Tinted pills are the only place a colour is allowed into the surface, and only faintly.
    func glassChip(_ tint: Color? = nil, radius: CGFloat = 8, interactive: Bool = false) -> some View {
        contentSurface(tint ?? .white,
                       fill: tint == nil ? 0.08 : 0.16,
                       stroke: tint == nil ? 0.10 : 0.28,
                       radius: radius)
    }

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

// ---------------------------------------------------------------- shared pieces

private func ns(_ color: NSColor) -> Color { Color(nsColor: color) }

private struct Chip: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .monospacedDigit()
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule(style: .continuous).fill(tint.opacity(0.15)))
            .overlay(Capsule(style: .continuous).strokeBorder(tint.opacity(0.26), lineWidth: 1))
            .foregroundStyle(tint)
            .fixedSize()
    }
}

struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.row) {
            if let title {
                Text(title.uppercased())
                    .font(.system(size: 9.5, weight: .semibold))
                    .kerning(0.8)
                    .foregroundStyle(.tertiary)
            }
            content
        }
        .padding(Metrics.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }
}

private struct StatRow: View {
    var icon: String
    var label: String
    var value: String
    var color: Color = .primary
    var fraction: Double? = nil
    var barColor: Color = .blue
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
                .frame(width: 15)
                .foregroundStyle(.secondary)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            if let fraction {
                MeterBar(fraction: fraction, color: barColor).frame(width: 46)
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
    }
}

private struct MeterBar: View {
    var fraction: Double
    var color: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(Color.white.opacity(0.10))
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: max(4, geo.size.width * CGFloat(max(0, min(1, fraction)))))
            }
        }
        .frame(height: 5)
    }
}

/// One half of the Overview summary: a big number, a thin capsule gauge and three rows. The same block is
/// used for the GPU and the CPU, so the two read as a pair instead of the card owning the whole tab.
private struct Hero: View {
    var title: String
    var value: String
    var unit: String
    var fraction: Double
    var tint: Color
    var rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.row) {
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .kerning(0.8)
                .foregroundStyle(.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value)
                    .font(.system(size: 27, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(unit)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            MeterBar(fraction: fraction, color: tint)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        Text(row.0)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(row.1)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(Metrics.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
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
                    .frame(width: 17, height: 17)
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
                    .frame(width: 74, alignment: .trailing)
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
                     : Color.primary.opacity(0.08))
            .frame(height: 8)
            .shadow(color: on ? Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 0.5) : .clear,
                    radius: 4)
    }
}

/// One tool entry in the Clean tab: symbol, title, subtitle.
private struct ToolButton: View {
    var symbol: String
    var title: String
    var detail: String
    var tint: Color = .accentColor
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tint.opacity(0.15))
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassChip(nil, radius: 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct OptionToggle: View {
    var title: String
    var key: String
    @ObservedObject var model: MonitorModel

    var body: some View {
        Toggle(isOn: Binding(get: { model.option(key) }, set: { model.setOption(key, $0) })) {
            Text(title).font(.system(size: 11.5))
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
    }
}

// ---------------------------------------------------------------- dashboard

struct DashboardView: View {
    @ObservedObject var model: MonitorModel
    @State private var tab: Tab
    var flatRender = false

    enum Tab: String, CaseIterable, Identifiable {
        case overview, system, lighting, ntfs, clean, settings
        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview:  return L("概览", "概覽", "Overview")
            case .system:    return L("系统", "系統", "System")
            case .lighting:  return L("灯效", "燈效", "Lighting")
            case .ntfs:      return "NTFS"
            case .clean:     return L("清理", "清理", "Clean")
            case .settings:  return L("设置", "設定", "Settings")
            }
        }

        var symbol: String {
            switch self {
            case .overview: return "gauge.medium"
            case .system:   return "cpu"
            case .lighting: return "keyboard"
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
            tabBar
            contentArea
            footer
        }
        .frame(width: 420)
        .frame(maxHeight: .infinity, alignment: .top)
        .panelGlass()
    }

    /// The tab body takes whatever height is left and clips itself, so a long tab can never squeeze the
    /// header or the footer — before, the tall tools list compressed the two header lines out of view.
    private var contentArea: some View {
        GeometryReader { geo in
            if flatRender {
                content.frame(width: geo.size.width, height: geo.size.height, alignment: .top).clipped()
            } else {
                ScrollView(.vertical, showsIndicators: false) { content }
            }
        }
        .frame(maxHeight: .infinity)
        .clipped()
    }

    private var content: some View {
        VStack(spacing: 10) {
            switch tab {
            case .overview: overview
            case .system:   systemTab
            case .lighting: lightingTab
            case .ntfs:     ntfsTab
            case .clean:    cleanTab
            case .settings: settingsTab
            }
        }
        .padding(.horizontal, Metrics.outer)
        .padding(.top, Metrics.section)
        .padding(.bottom, Metrics.outer)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Read-write NTFS on demand: one switch per volume, five-minute idle switch-off.
    private var ntfsTab: some View { NTFSTab() }

    // ---- header

    private var gpuName: String { GPUIdentity.current()?.name ?? "NVIDIA GPU" }

    /// Short names for the header: the whole machine has to fit on one line, not only the card.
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

    private var memoryGB: String {
        let total = model.system.memTotal
        return total > 0 ? "\(Int((Double(total) / 1_073_741_824).rounded())) GB" : ""
    }

    /// The header names the whole system — this machine, its CPU, memory, OS and the card — with live CPU, GPU,
    /// memory and storage readings as pills underneath. The 4060 is one field, not the headline.
    private var header: some View {
        let s = model.snapshot
        let sys = model.system
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let os = "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let identity = [cpuShort, gpuShort, memoryGB, os].filter { !$0.isEmpty }
        let identityText = s.loaded
            ? identity.joined(separator: "  ·  ")
            : "SMCNvidiaGPU.kext " + L("未加载", "未載入", "not loaded")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(Computer.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Circle()
                    .fill(s.loaded ? Color.green : Color.red)
                    .frame(width: 6.5, height: 6.5)
                    .shadow(color: (s.loaded ? Color.green : Color.red).opacity(0.55), radius: 3)
                Text(s.loaded ? "live" : "off")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.tertiary)
            }

            Text(identityText)
                .font(.system(size: 10))
                .foregroundStyle(s.loaded ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                .lineLimit(1)

            HStack(spacing: 4) {
                Chip(text: "CPU \(Int((sys.cpuLoad * 100).rounded()))%",
                     tint: sys.cpuLoad >= 0.85 ? .orange : .secondary)
                Chip(text: "GPU \(s.util)%",
                     tint: s.util >= 85 ? .red : (s.util >= 60 ? .orange : .secondary))
                Chip(text: "\(TempUnit.value(s.temp))\(TempUnit.mark)", tint: ns(tempColor(s.temp)))
                Chip(text: "RAM \(Int((sys.memFraction * 100).rounded()))%",
                     tint: sys.memFraction >= 0.9 ? .orange : .secondary)
                if sys.diskTotal > 0 {
                    Chip(text: "SSD \(Int(((1 - sys.diskUsedFraction) * 100).rounded()))%",
                         tint: sys.diskUsedFraction >= 0.85 ? .orange : .secondary)
                }
                if let metal = MetalInfo.number { Chip(text: "Metal \(metal)", tint: .purple) }
                Spacer(minLength: 0)
            }
            .frame(height: 17)
        }
        .padding(.horizontal, Metrics.outer)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
    }

    // ---- tab bar

    /// The frosted strip: a thin material behind the labels, a solid fill behind the selected tab. Liquid
    /// Glass stays on the panel only, which is the guidance — a second glass layer here is what made the
    /// tabs look muddy and gave them an extra outline.
    private var tabBar: some View {
        tabRow
            .padding(4)
            .background {
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.ultraThinMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
            }
            .padding(.horizontal, Metrics.outer)
            .padding(.bottom, 10)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var tabRow: some View {
        HStack(spacing: 3) {
            ForEach(Tab.allCases) { item in
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { tab = item }
                } label: {
                    tabLabel(item)
                }
                .buttonStyle(.plain)
                .foregroundStyle(tab == item ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            }
        }
    }

    @ViewBuilder
    private func tabLabel(_ item: Tab) -> some View {
        let content = VStack(spacing: 2) {
            Image(systemName: item.symbol).font(.system(size: 11, weight: tab == item ? .semibold : .regular))
            Text(item.title).font(.system(size: 10, weight: tab == item ? .semibold : .regular))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .contentShape(Rectangle())
        if tab == item {
            /* One fill and one hairline, the same surface as a card: the accent stays on the label and icon,
             * so the tab reads as selected without turning into a coloured blob. */
            content.contentSurface(.white, fill: 0.12, stroke: 0.14, radius: 9)
        } else {
            content
        }
    }

    // ---- overview

    private var overview: some View {
        let s = model.snapshot
        let c = model.cpu
        let sys = model.system
        let vramFraction = s.vramTotalMB > 0 ? Double(s.vramUsedMB) / Double(s.vramTotalMB) : 0
        return VStack(alignment: .leading, spacing: Metrics.section) {
            /* GPU and CPU side by side: the tab is about the machine, not only the card. */
            HStack(alignment: .top, spacing: Metrics.section) {
                Hero(title: "GPU",
                     value: "\(s.util)", unit: "%",
                     fraction: Double(s.util) / 100.0,
                     tint: ns(loadColor(Double(s.util) / 100.0)),
                     rows: [(L("温度", "溫度", "Temp"), "\(TempUnit.value(s.temp)) \(TempUnit.mark)"),
                            (L("功耗", "功耗", "Power"), watts(s.powerMW)),
                            (L("核心频率", "核心頻率", "Core"), "\(s.gpcMHz) MHz")])
                Hero(title: "CPU",
                     value: "\(Int((sys.cpuLoad * 100).rounded()))", unit: "%",
                     fraction: sys.cpuLoad,
                     tint: ns(loadColor(sys.cpuLoad)),
                     rows: [(L("温度", "溫度", "Temp"),
                             c.temp.map { "\(TempUnit.value($0)) \(TempUnit.mark)" } ?? "—"),
                            (L("性能核", "效能核", "P-core"), c.pMHz.map { "\($0) MHz" } ?? "—"),
                            (L("能效核", "效率核", "E-core"), c.eMHz.map { "\($0) MHz" } ?? "—")])
            }

            Card(title: L("温度", "溫度", "Temperatures")) {
                StatRow(icon: "thermometer.medium", label: L("GPU 核心", "GPU 核心", "GPU core"),
                        value: "\(TempUnit.value(s.temp)) \(TempUnit.mark)",
                        color: ns(tempColor(s.temp)),
                        fraction: Double(s.temp) / 100.0, barColor: ns(tempColor(s.temp)))
                if s.vramTemp > 0 {
                    StatRow(icon: "memorychip", label: L("显存", "顯存", "VRAM"),
                            value: "\(TempUnit.value(s.vramTemp)) \(TempUnit.mark)",
                            color: ns(vramTempColor(s.vramTemp)),
                            fraction: Double(s.vramTemp) / 110.0,
                            barColor: ns(vramTempColor(s.vramTemp)))
                }
                if let t = c.temp {
                    StatRow(icon: "cpu", label: L("CPU 封装", "CPU 封裝", "CPU package"),
                            value: "\(TempUnit.value(t)) \(TempUnit.mark)",
                            color: ns(tempColor(t)),
                            fraction: Double(t) / 110.0, barColor: ns(tempColor(t)))
                }
            }

            Card(title: L("频率与显存", "頻率與顯存", "Clocks & memory")) {
                StatRow(icon: "cpu", label: L("核心频率", "核心頻率", "Core clock"), value: "\(s.gpcMHz) MHz")
                StatRow(icon: "memorychip", label: L("显存频率", "顯存頻率", "Memory clock"), value: "\(s.dramMHz) MHz")
                if s.nvdMHz > 0 {
                    StatRow(icon: "waveform.path", label: "NVD", value: "\(s.nvdMHz) MHz")
                }
                if s.vramTotalMB > 0 {
                    StatRow(icon: "internaldrive", label: L("显存占用", "顯存佔用", "VRAM"),
                            value: "\(s.vramUsedMB) / \(s.vramTotalMB) MB",
                            fraction: vramFraction, barColor: ns(loadColor(vramFraction)))
                }
            }

            Card(title: fanTitle) {
                if fanEntries.isEmpty {
                    Text(L("显卡与 EC 都没有上报风扇", "顯卡與 EC 都沒有上報風扇",
                           "Neither the card nor the EC reports a fan"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                ForEach(Array(fanEntries.enumerated()), id: \.offset) { _, entry in
                    FanRowView(name: entry.name, rpm: entry.rpm, maxRPM: entry.max)
                }
                if s.fanBoost >= 0 {
                    StatRow(icon: "wind", label: L("风扇加速", "風扇加速", "Cooler Boost"),
                            value: s.fanBoost == 1 ? L("开启", "開啟", "on") : L("关闭", "關閉", "off"),
                            color: s.fanBoost == 1 ? .orange : .secondary)
                }
            }

            Card(title: L("引擎", "引擎", "Engines")) {
                HStack(spacing: 10) {
                    engine("FB", s.fb)
                    engine(L("编码", "編碼", "enc"), s.enc)
                    engine(L("解码", "解碼", "dec"), s.dec)
                    engine("JPG", s.jpg)
                    engine("OFA", s.ofa)
                }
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
        VStack(spacing: 4) {
            Text("\(value)")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .monospacedDigit()
            MeterBar(fraction: Double(value) / 100.0, color: ns(loadColor(Double(value) / 100.0)))
            Text(label).font(.system(size: 8.5)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // ---- system

    private var systemTab: some View {
        let s = model.snapshot
        let c = model.cpu
        let sys = model.system
        let brand = c.brand
            .replacingOccurrences(of: " CPU", with: "")
            .replacingOccurrences(of: "(R)", with: "")
            .replacingOccurrences(of: "(TM)", with: "")
            .replacingOccurrences(of: "13th Gen Intel Core ", with: "")
        return VStack(alignment: .leading, spacing: 10) {
            Card(title: "CPU") {
                HStack(spacing: 6) {
                    Text(brand.isEmpty ? "CPU" : brand)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !c.pluginLoaded {
                        Chip(text: L("未加载", "未載入", "not loaded"), tint: .red)
                    } else if let mode = c.mode {
                        Chip(text: L("模式 \(mode)", "模式 \(mode)", "mode \(mode)"), tint: .secondary)
                    }
                }
                if let t = c.temp, t >= 0 {
                    StatRow(icon: "thermometer.medium", label: L("封装温度", "封裝溫度", "Package"),
                            value: "\(TempUnit.value(t)) \(TempUnit.mark)", color: ns(tempColor(t)),
                            fraction: Double(t) / 110.0, barColor: ns(tempColor(t)))
                }
                if let p = c.pMHz, p > 0 {
                    StatRow(icon: "bolt.fill", label: L("性能核峰值", "效能核峰值", "P-core peak"),
                            value: "\(p) MHz", color: .orange)
                }
                if let e = c.eMHz, e > 0 {
                    StatRow(icon: "bolt", label: L("能效核峰值", "效率核峰值", "E-core peak"),
                            value: "\(e) MHz", color: .teal)
                }
                if c.writable {
                    HStack(spacing: 4) {
                        ForEach(0..<CPUStatus.profileNames.count, id: \.self) { index in
                            Button {
                                model.setProfile(index)
                            } label: {
                                Text(profileName(index))
                                    .font(.system(size: 10, weight: c.profile == index ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .glassChip(c.profile == index ? Color.accentColor : nil, radius: 7,
                                               interactive: true)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 1)
                }
                if c.ac >= 0 {
                    StatRow(icon: "powerplug", label: L("供电", "供電", "Power source"),
                            value: c.ac > 0 ? L("交流电", "交流電", "mains") : L("电池", "電池", "battery"))
                }
            }

            Card(title: L("内存与存储", "記憶體與儲存", "Memory & storage")) {
                if sys.memTotal > 0 {
                    StatRow(icon: "memorychip", label: L("内存占用", "記憶體佔用", "Memory"),
                            value: String(format: "%.1f / %.0f GB",
                                          Double(sys.memUsed) / 1_073_741_824,
                                          Double(sys.memTotal) / 1_073_741_824),
                            color: ns(ReadingColor.of(sys.memFraction * 100, warn: 75, hot: 90, base: .labelColor)),
                            fraction: sys.memFraction,
                            barColor: ns(ReadingColor.of(sys.memFraction * 100, warn: 75, hot: 90, base: .systemBlue)))
                }
                if sys.diskTotal > 0 {
                    StatRow(icon: "internaldrive", label: L("硬盘剩余", "硬碟剩餘", "Storage free"),
                            value: ByteFormat.size(sys.diskFree),
                            color: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90, base: .labelColor)),
                            fraction: sys.diskUsedFraction,
                            barColor: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90, base: .systemBlue)),
                            trailing: "\(Int((sys.diskUsedFraction * 100).rounded()))%")
                }
            }

            Card(title: L("网络与电源", "網路與電源", "Network & power")) {
                StatRow(icon: "arrow.down", label: L("下载", "下載", "Download"), value: ByteFormat.rate(sys.netDown))
                StatRow(icon: "arrow.up", label: L("上传", "上傳", "Upload"), value: ByteFormat.rate(sys.netUp))
                if sys.battery >= 0 {
                    StatRow(icon: sys.charging ? "bolt.fill" : "battery.100",
                            label: L("电池", "電池", "Battery"),
                            value: "\(sys.battery) %",
                            color: sys.battery <= 20 ? .red : (sys.battery <= 40 ? .orange : .primary),
                            fraction: Double(sys.battery) / 100.0,
                            barColor: sys.battery <= 20 ? .red : .green,
                            trailing: sys.charging ? L("充电", "充電", "charging") : nil)
                }
                StatRow(icon: "clock", label: L("运行时间", "運行時間", "Uptime"),
                        value: "\(Int(sys.uptime) / 3600)h \((Int(sys.uptime) % 3600) / 60)m")
                if sys.cpuTemp != nil || sys.cpuLoad > 0 {
                    StatRow(icon: "cpu", label: L("CPU 负载", "CPU 負載", "CPU load"),
                            value: "\(Int((sys.cpuLoad * 100).rounded())) %",
                            fraction: sys.cpuLoad, barColor: ns(loadColor(sys.cpuLoad)))
                }
            }

            Card(title: L("限制与链路", "限制與鏈路", "Limits & link")) {
                StatRow(icon: isThrottling(s.throttle) ? "exclamationmark.triangle" : "checkmark.circle",
                        label: L("降频原因", "降頻原因", "Throttle reason"),
                        value: throttleText(s.throttle),
                        color: isThrottling(s.throttle) ? .orange : .primary)
                if s.limitMW > 0 {
                    StatRow(icon: "speedometer", label: L("功率上限", "功率上限", "Power limit"), value: limitText(s))
                }
                if s.tgpPresent {
                    StatRow(icon: "powerplug", label: L("电源预算", "電源預算", "Power budget"), value: budgetText(s))
                }
                if s.pcieGen > 0 || s.pcieWidth > 0 {
                    StatRow(icon: "rectangle.split.3x1", label: "PCIe",
                            value: "\(s.pcieGen > 0 ? "Gen\(s.pcieGen)" : "") \(s.pcieWidth > 0 ? "x\(s.pcieWidth)" : "") · \(gts(s.pcieGen))")
                }
                if let v = s.vbios { StatRow(icon: "doc.text", label: "VBIOS", value: v) }
                if s.eccCorr > 0 || s.eccUncorr > 0 {
                    StatRow(icon: "checkmark.shield", label: "ECC",
                            value: L("校正 \(s.eccCorr) · 未校正 \(s.eccUncorr)",
                                     "校正 \(s.eccCorr) · 未校正 \(s.eccUncorr)",
                                     "cor \(s.eccCorr) · uncor \(s.eccUncorr)"))
                }
                if s.bar1Total > 0 {
                    StatRow(icon: "memorychip", label: "BAR1", value: bar1Text(s))
                }
            }

            Card(title: L("占用最高的进程", "佔用最高的進程", "Top GPU processes")) {
                if s.procList.isEmpty {
                    Text(L("没有活动客户端", "沒有活動客戶端", "No active clients"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                ForEach(Array(s.procList.prefix(5).enumerated()), id: \.offset) { _, entry in
                    let percent = Double(entry.raw) / 100.0
                    HStack(spacing: 8) {
                        if let icon = GPUProcess.icon(for: entry.pid) {
                            Image(nsImage: icon).resizable().frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "app.dashed").font(.system(size: 10)).frame(width: 14)
                        }
                        Text(GPUProcess.name(for: entry.pid))
                            .font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(String(format: "%.1f%%", percent))
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .foregroundStyle(percent >= 80 ? Color.red : (percent >= 50 ? Color.orange : Color.secondary))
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
        VStack(alignment: .leading, spacing: 10) {
            if !model.lightAvailable {
                Card(title: L("灯效", "燈效", "Lighting")) {
                    Text(L("找不到 MysticLight MS-1565。确认键盘灯效控制器已枚举（VID 1462 / PID 1601）。",
                           "找不到 MysticLight MS-1565。確認鍵盤燈效控制器已列舉（VID 1462 / PID 1601）。",
                           "MysticLight MS-1565 not present. Check that the keyboard lighting controller enumerates (VID 1462 / PID 1601)."))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Card(title: L("灯效", "燈效", "Effect")) {
                    HStack(spacing: 8) {
                        Picker("", selection: Binding(get: { model.light.effect },
                                                      set: { model.light.effect = $0 })) {
                            ForEach(LightEffect.allCases) { effect in
                                Text(effect.title).tag(effect.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 128)

                        Spacer(minLength: 0)

                        Text("\(Int(model.light.speed))s")
                            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                        Slider(value: Binding(get: { model.light.speed },
                                              set: { model.light.speed = $0 }), in: 3...12, step: 1)
                            .frame(width: 92)
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "sun.max").font(.system(size: 10)).foregroundStyle(.secondary)
                        Slider(value: Binding(get: { model.light.brightness },
                                              set: { model.light.brightness = $0 }), in: 0.15...1.0)
                        Text("\(Int(model.light.brightness * 100))%")
                            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 30, alignment: .trailing)
                    }
                }

                Card(title: L("灯区", "燈區", "Zones")) {
                    ForEach(0..<4, id: \.self) { index in
                        HStack(spacing: 9) {
                            Text(L("灯区 \(index + 1)", "燈區 \(index + 1)", "Zone \(index + 1)"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .frame(width: 58, alignment: .leading)
                            ColorPicker("", selection: colorBinding(index), supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 34)
                            ZoneStrip(rgb: model.light.zones[index].color, on: model.light.zones[index].on)
                            Toggle("", isOn: Binding(get: { model.light.zones[index].on },
                                                     set: { model.light.zones[index].on = $0 }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        model.applyLighting()
                    } label: {
                        Label(L("应用", "套用", "Apply"), systemImage: "paintbrush.fill")
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)

                    Button {
                        model.restoreLighting()
                    } label: {
                        Label(L("交回 MSI Center", "交回 MSI Center", "Hand back to MSI Center"),
                              systemImage: "arrow.uturn.backward")
                            .font(.system(size: 10.5))
                    }
                    .glassButton()
                    .controlSize(.small)
                }

                if let message = model.lightMessage {
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(model.lightOK ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                }

                Toggle(isOn: Binding(
                    get: {
                        UserDefaults.standard.object(forKey: "lightAutoApply") == nil
                            ? true : UserDefaults.standard.bool(forKey: "lightAutoApply")
                    },
                    set: { UserDefaults.standard.set($0, forKey: "lightAutoApply") })) {
                    Text(L("启动时应用已保存的灯效", "啟動時套用已儲存的燈效", "Apply the saved lighting at launch"))
                        .font(.system(size: 11))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .padding(.horizontal, 2)

                Text(L("只写控制器的 RAM：闪存里 MSI Center 的配置不会被修改，Windows 启动时仍读取它自己的设置。",
                       "只寫控制器的 RAM：快閃裡 MSI Center 的設定不會被修改，Windows 啟動時仍讀取它自己的設定。",
                       "RAM only: the profile MSI Center saved in the controller's flash is never written, so Windows keeps its own settings at boot."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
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
        return VStack(alignment: .leading, spacing: 10) {
            Card(title: L("智能清理", "智慧清理", "Smart Care")) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if model.scanning {
                        ProgressView().controlSize(.small)
                        Text(L("正在扫描…", "正在掃描…", "Scanning…"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else if model.cleanable >= 0 {
                        Text(ByteFormat.size(model.cleanable))
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text(L("可清理", "可清理", "ready to clean"))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    } else {
                        Text(L("尚未扫描", "尚未掃描", "Not scanned yet"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if model.cleanable >= 0 && !model.scanning {
                        Text("\(model.cleanCount) " + L("项", "項", "items"))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        model.scanCleanable()
                    } label: {
                        Label(L("扫描", "掃描", "Scan"), systemImage: "magnifyingglass")
                            .font(.system(size: 11)).frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .controlSize(.small)

                    Button {
                        model.app?.smartCare()
                        PanelController.shared.close()
                    } label: {
                        Label(L("一键清理", "一鍵清理", "Smart Care"), systemImage: "sparkles")
                            .font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity)
                    }
                    .glassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(model.scanning)
                }
            }

            if sys.diskTotal > 0 {
                Card(title: L("存储", "儲存", "Storage")) {
                    StatRow(icon: "internaldrive", label: L("已用", "已用", "Used"),
                            value: ByteFormat.size(sys.diskTotal - sys.diskFree) + " / " + ByteFormat.size(sys.diskTotal),
                            color: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90, base: .labelColor)),
                            fraction: sys.diskUsedFraction,
                            barColor: ns(ReadingColor.of(sys.diskUsedFraction * 100, warn: 75, hot: 90, base: .systemBlue)))
                    StatRow(icon: "memorychip", label: L("内存", "記憶體", "Memory"),
                            value: ByteFormat.size(Int64(sys.memUsed)) + " / " + ByteFormat.size(Int64(sys.memTotal)),
                            fraction: sys.memFraction, barColor: .purple)
                }
            }

            Card(title: L("工具", "工具", "Tools")) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                          spacing: 8) {
                    tool("trash.slash", L("系统垃圾", "系統垃圾", "System junk"),
                         L("缓存、日志、废纸篓", "快取、日誌、垃圾桶", "Caches, logs, Trash"), .blue) { model.app?.scanJunk() }
                    tool("doc.zipper", L("大文件", "大檔案", "Large files"),
                         L("超过 200 MB", "超過 200 MB", "over 200 MB"), .indigo) { model.app?.showLargeFiles() }
                    tool("chart.pie", L("存储分析", "儲存分析", "Space lens"),
                         L("按文件夹统计", "按檔案夾統計", "folder sizes"), .teal) { model.app?.showSpaceLens() }
                    tool("minus.square", L("卸载应用", "解除安裝", "Uninstall"),
                         L("连同支持文件", "連同支援檔案", "with leftovers"), .pink) { model.app?.showUninstaller() }
                    tool("shield.lefthalf.filled", L("广告软件", "廣告軟體", "Adware"),
                         L("检查启动项", "檢查啟動項", "startup check"), .orange) { model.app?.showThreats() }
                    tool("list.bullet.rectangle", L("登录项", "登入項目", "Login items"),
                         L("后台代理", "背景代理", "background agents"), .green) { model.app?.showLoginItems() }
                    tool("trash", L("清空废纸篓", "清空垃圾桶", "Empty Trash"),
                         L("不可撤销", "無法復原", "not reversible"), .red) { model.app?.emptyTrashNow() }
                    tool("scissors", L("文件粉碎", "檔案粉碎", "Shredder"),
                         L("覆盖后删除", "覆寫後刪除", "overwrite"), .brown) { model.app?.openShredder() }
                }
            }

            Card(title: L("维护", "維護", "Maintenance")) {
                ForEach(maintenanceItems, id: \.tag) { item in
                    Button {
                        model.app?.runMaintenance(item)
                        PanelController.shared.close()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "wrench.and.screwdriver")
                                .font(.system(size: 10.5)).frame(width: 15).foregroundStyle(.secondary)
                            Text(item.title).font(.system(size: 11.5))
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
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
        ToolButton(symbol: symbol, title: title, detail: detail, tint: tint) {
            action()
            PanelController.shared.close()
        }
    }

    // ---- settings

    private var settingsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Card(title: L("菜单栏字段", "選單列欄位", "Menu bar fields")) {
                let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
                    OptionToggle(title: L("GPU 温度", "GPU 溫度", "GPU temperature"), key: "showTemp", model: model)
                    OptionToggle(title: L("GPU 负载", "GPU 負載", "GPU load"), key: "showUtil", model: model)
                    OptionToggle(title: L("频率", "頻率", "Clocks"), key: "showClocks", model: model)
                    OptionToggle(title: L("功耗", "功耗", "Power"), key: "showPower", model: model)
                    OptionToggle(title: L("显存", "顯存", "VRAM"), key: "showVRAM", model: model)
                    OptionToggle(title: L("风扇", "風扇", "Fans"), key: "showFan", model: model)
                    OptionToggle(title: L("CPU 负载", "CPU 負載", "CPU load"), key: "showCPULoad", model: model)
                    OptionToggle(title: L("CPU 温度", "CPU 溫度", "CPU temperature"), key: "showCPUTemp", model: model)
                    OptionToggle(title: L("内存", "記憶體", "Memory"), key: "showRAM", model: model)
                    OptionToggle(title: L("硬盘剩余", "硬碟剩餘", "Storage free"), key: "showDisk", model: model)
                    OptionToggle(title: L("网络", "網路", "Network"), key: "showNet", model: model)
                    OptionToggle(title: L("电池", "電池", "Battery"), key: "showBattery", model: model)
                }
                Divider().opacity(0.4)
                OptionToggle(title: L("按数值着色", "依數值著色", "Colour by value"), key: "colorReadings", model: model)
            }

            Card(title: L("风扇", "風扇", "Fans")) {
                Toggle(isOn: Binding(get: { FanSettings.useTrueSpeed },
                                     set: {
                                         FanSettings.useTrueSpeed = $0
                                         UserDefaults.standard.set($0, forKey: "fanTrueSpeed")
                                     })) {
                    Text(L("按真实转速旋转", "依真實轉速旋轉", "Spin at the true speed"))
                        .font(.system(size: 11.5))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            Card(title: L("应用", "應用程式", "Application")) {
                Toggle(isOn: Binding(get: { LoginItem.isEnabled },
                                     set: { _ in _ = model.toggleLoginItem() })) {
                    Text(L("开机自启动", "開機自動啟動", "Start at login"))
                        .font(.system(size: 11.5))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                Text(L("右键菜单栏图标可打开全部设置与工具。", "右鍵選單列圖示可開啟全部設定與工具。",
                       "Right-click the menu bar icon for every tool and setting."))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // ---- footer

    private var footer: some View {
        HStack(spacing: 16) {
            Button {
                model.app?.copyAll()
            } label: {
                Label(L("复制", "複製", "Copy"), systemImage: "doc.on.doc")
                    .font(.system(size: 11))
                    .imageScale(.small)
            }
            .buttonStyle(.plain)

            Button {
                model.refresh()
            } label: {
                Label(L("刷新", "重新整理", "Refresh"), systemImage: "arrow.clockwise")
                    .font(.system(size: 11))
                    .imageScale(.small)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Text("v2.4")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .help(L("退出", "結束", "Quit"))
        }
        /* One 18 pt row inside a 46 pt bar: every item centres on the same line, which the icons and the
         * version label did not do before. */
        .frame(height: 18)
        .padding(.horizontal, Metrics.outer)
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .background(Color.white.opacity(0.03))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
        }
    }
}

// ---------------------------------------------------------------- off-screen render

/// Draws one dashboard tab into a PNG, used by --dashboard-png to check the layout from a terminal.
@MainActor
func renderDashboard(to path: String, tab: String) -> Bool {
    UIFlags.glass = false      // ImageRenderer draws plain fills instead of the glass effect
    let model = MonitorModel()
    model.refresh()
    let view: DashboardView
    switch tab {
    case "system":   view = DashboardView(model: model, initialTab: .system, flatRender: true)
    case "lighting": view = DashboardView(model: model, initialTab: .lighting, flatRender: true)
    case "ntfs":     view = DashboardView(model: model, initialTab: .ntfs, flatRender: true)
    case "clean":    view = DashboardView(model: model, initialTab: .clean, flatRender: true)
    case "settings": view = DashboardView(model: model, initialTab: .settings, flatRender: true)
    default:         view = DashboardView(model: model, initialTab: .overview, flatRender: true)
    }
    let renderer = ImageRenderer(content: view.frame(width: 420, height: 670).environment(\.colorScheme, .dark))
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
