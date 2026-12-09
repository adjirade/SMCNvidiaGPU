// SMCNvidiaGPUStatus — menu bar readout for SMCNvidiaGPU.kext + smcnvgpud.
//
// Everything comes from the sysctls the kext publishes (kern.nvgpu*): power, fan, temperature, clocks,
// utilisation, VRAM, P-State, PCIe link, throttle reasons, ECC/BAR1 when the firmware fills them, and the
// VBIOS version when kern.nvgpuvbios_override is set.
//
// Build:   app/build.sh      → app/build/SMCNvidiaGPUStatus.app
// Install: sudo app/install.sh (copies to /Applications and starts it at login)

import Cocoa
import Metal

// ---------------------------------------------------------------- Metal

/// What the GPU's Metal feature set is called, the way System Information words it.
///
/// There is no "Metal version" API: Metal 4 and Metal 3 are GPU families (MTLGPUFamily raw values 5002 and
/// 5001). Probing them by raw value keeps this buildable against the macOS 12 deployment target, where the
/// Swift enum cases themselves are unavailable.
enum MetalInfo {
    static let version: String? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        func supports(_ rawValue: Int) -> Bool {
            guard let family = MTLGPUFamily(rawValue: rawValue) else { return false }
            return device.supportsFamily(family)
        }
        if supports(5002) { return "Metal 4" }
        if supports(5001) { return "Metal 3" }
        if device.supportsFamily(.mac2) { return "Metal 2" }
        return nil
    }()

    /// The bare number ("4"), for the copy-all dump.
    static var number: String? {
        version.map { $0.replacingOccurrences(of: "Metal ", with: "") }
    }
}

// ---------------------------------------------------------------- sysctls

private func sysctlInt(_ name: String) -> Int? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
    if size == 4 {
        var v: Int32 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    if size == 8 {
        var v: Int64 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    return nil
}

private func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size + 1)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    let s = String(cString: buf)
    return s.isEmpty ? nil : s
}

struct Snapshot {
    var loaded = false
    var temp = 0, vramTemp = 0, powerMW = 0, instMW = 0, tgpMW = 0, limitMW = 0
    var fanRPM = 0, fanCount = 0, fanMax = 3500
    var fans: [Int] = []
    var systemFans: [SMCFan] = []      // fallback for laptop GPUs that expose no fan of their own
    var fanBoost = -1                  // EC Cooler Boost bit, -1 when the EC kext is not there
    var gpcMHz = 0, dramMHz = 0, nvdMHz = 0
    var util = 0, fb = 0, enc = 0, dec = 0
    var jpg = 0, ofa = 0
    var limitReqMW = 0
    var procUtil = 0, procPid = 0           // busiest GPU client, from RUSD procUtil
    var procList: [(pid: Int, raw: Int)] = []    // top clients, busiest first (raw = pct*100)
    var vramUsedMB = 0, vramTotalMB = 0
    var pstate = 0
    var tgpPresent = false, tgpState = 0, tgpEnable = 0, tgpAC = -1
    var pcieGen = 0, pcieWidth = 0
    var throttle = -1
    var eccCorr = 0, eccUncorr = 0
    var bar1Total = 0, bar1Free = 0
    var vbios: String?
    var state = ""
    var live = 0, poll = 0, layout = 0
}

func readSnapshot() -> Snapshot {
    var s = Snapshot()
    guard let temp = sysctlInt("kern.nvgputemp") else { return s }
    s.loaded = true
    s.temp = temp
    s.vramTemp = sysctlInt("kern.nvgpuvramtemp") ?? 0
    s.powerMW = sysctlInt("kern.nvgpupower") ?? 0
    s.instMW = sysctlInt("kern.nvgpuinstpower") ?? 0
    s.tgpMW = sysctlInt("kern.nvgputgp") ?? 0
    s.limitMW = sysctlInt("kern.nvgpupwrlimit") ?? 0
    s.limitReqMW = sysctlInt("kern.nvgpupwrlimit_req") ?? 0
    s.fanRPM = sysctlInt("kern.nvgpufan") ?? 0
    s.fanCount = sysctlInt("kern.nvgpufancount") ?? 0
    s.fanMax = sysctlInt("kern.nvgpufanmax") ?? 3500
    /* Every slot the card reports gets a row, including one that is momentarily stopped (0 RPM), so a
     * three-fan card always shows three fans instead of hiding the idle one. The high-water mark is
     * remembered across launches because the firmware only reports fans that are actually turning. */
    let fanCountKey = "fanSlotsSeen"
    let rememberedSlots = UserDefaults.standard.integer(forKey: fanCountKey)
    if s.fanCount > rememberedSlots {
        UserDefaults.standard.set(s.fanCount, forKey: fanCountKey)
    }
    let slots = max(s.fanCount, rememberedSlots, 1)
    for i in 0..<min(slots, 8) {
        if let v = sysctlInt("kern.nvgpufan\(i)") { s.fans.append(v) }
    }
    if s.fans.allSatisfy({ $0 == 0 }) {
        s.fanRPM = s.fans.max() ?? 0
    }
    if s.fans.isEmpty && s.fanRPM > 0 { s.fans = [s.fanRPM] }
    /* Only when the card reports no fan of its own (laptops usually hand the cooler to the EC): fall back to
     * the system fans. A desktop card whose fans are simply stopped keeps showing its own two fans as
     * "stopped" — other case fans must not appear there. */
    /* Fall back only for a card that has never reported a fan of its own. A desktop card whose fans are
     * stopped reports count 0 on that tick, which used to flip the whole fan section over to the case fans;
     * the remembered high-water mark rules that out once the card has spun its fans even once. */
    let forceSystemFans = ProcessInfo.processInfo.environment["SMCNVIDIA_FORCE_SYSTEM_FANS"] == "1"
    let cardHasOwnFans = rememberedSlots > 0 || s.fanCount > 0
    /* Three signals decide whether the system fans are relevant: the card model (desktop parts never fall
     * back), a battery (a real laptop), and whether this card ever reported a fan of its own. */
    let form = GPUForm.classify(model: GPUIdentity.current()?.name)
    let laptop = Machine.hasBattery
    let allowSystemFans = (form == .laptop) || (form == .unknown && laptop)
    if forceSystemFans || (s.fanCount == 0 && !cardHasOwnFans && allowSystemFans) {
        s.systemFans = SMCReader.shared.systemFans()
        /* The slot filler above always leaves at least one native entry (kern.nvgpufan0 = 0), which used to
         * keep the menu on the "Stopped (Zero RPM)" branch and hide the system fans we just read. When the
         * card reported no fan of its own those placeholder slots are not readings, so drop them. */
        s.fans = []
    }
    if s.fans.isEmpty, let first = s.systemFans.first, s.fanRPM == 0 {
        s.fanRPM = first.rpm
    }
    /* MSI Cooler Boost lives in the EC, not on the card, so it only shows up when the EC
     * fallback is active and the MSI fan kext publishes the flag. */
    if !s.systemFans.isEmpty { s.fanBoost = sysctlInt("kern.msifanboost") ?? -1 }
    s.gpcMHz = sysctlInt("kern.nvggpcclk") ?? 0
    s.dramMHz = sysctlInt("kern.nvgdramclk") ?? 0
    s.nvdMHz = sysctlInt("kern.nvgnvdclk") ?? 0
    s.util = (sysctlInt("kern.nvgutil") ?? 0) / 100
    s.procUtil = sysctlInt("kern.nvgpuprocutil") ?? 0
    s.procPid = sysctlInt("kern.nvgpuprocpid") ?? 0
    s.procList = []
    for i in 0..<5 {
        let pid = sysctlInt("kern.nvgpuprocpid\(i)") ?? 0
        let raw = sysctlInt("kern.nvgpuprocraw\(i)") ?? (sysctlInt("kern.nvgpuprocutil\(i)") ?? 0) * 100
        if pid > 0 && raw > 0 { s.procList.append((pid, raw)) }
    }
    s.fb = (sysctlInt("kern.nvgutilfb") ?? 0) / 100
    s.enc = (sysctlInt("kern.nvgutilenc") ?? 0) / 100
    s.dec = (sysctlInt("kern.nvgutildec") ?? 0) / 100
    s.jpg = (sysctlInt("kern.nvgutiljpg") ?? 0) / 100
    s.ofa = (sysctlInt("kern.nvgutilofa") ?? 0) / 100
    s.vramUsedMB = sysctlInt("kern.nvgvramused") ?? 0
    s.vramTotalMB = sysctlInt("kern.nvgvramtotal") ?? 0
    s.pstate = sysctlInt("kern.nvgpstate") ?? 0
    if let st = sysctlInt("debug.nvrm_tgp_state") {
        s.tgpPresent = true
        s.tgpState = st
        s.tgpEnable = sysctlInt("debug.nvrm_tgp_enable") ?? 0
        s.tgpAC = sysctlInt("debug.nvrm_tgp_ac") ?? -1
    }
    s.pcieGen = sysctlInt("kern.nvgpupciegen") ?? 0
    s.pcieWidth = sysctlInt("kern.nvgpupciewidth") ?? 0
    s.throttle = sysctlInt("kern.nvgputhrottle") ?? -1
    s.eccCorr = sysctlInt("kern.nvgpuecccorr") ?? 0
    s.eccUncorr = sysctlInt("kern.nvgpueccuncorr") ?? 0
    s.bar1Total = sysctlInt("kern.nvgpubar1total") ?? 0
    s.bar1Free = sysctlInt("kern.nvgpubar1free") ?? 0
    /* The RUSD BAR1 section reads zero on cards that do not describe it (this Ada laptop does not). NVRM always
     * publishes where it placed BAR1, so take the window size from there and show the real ReBAR size. */
    if s.bar1Total == 0 { s.bar1Total = NVRMBars.bar1MB() ?? 0 }
    s.vbios = sysctlString("kern.nvgpuvbios")
    s.state = sysctlString("kern.nvgpustate") ?? ""
    s.live = sysctlInt("kern.nvgpulive") ?? 0
    s.poll = sysctlInt("kern.nvgpupoll") ?? 0
    s.layout = sysctlInt("kern.nvgpulayout") ?? 0
    return s
}

func watts(_ mw: Int) -> String { String(format: "%.1f W", Double(mw) / 1000.0) }

private func throttleNames() -> [String] { [L("空载", "閒置", "idle"), L("应用限频", "應用限頻", "app clock limit"), L("软件功耗墙", "軟體功耗牆", "SW power cap"), L("硬件降频", "硬體降頻", "HW slowdown"), L("同步加速", "同步加速", "sync boost"),
                             L("软件温度墙", "軟體溫度牆", "SW thermal"), L("硬件温度墙", "硬體溫度牆", "HW thermal"), L("电源刹车", "電源剎車", "power brake"), L("显示时钟", "顯示時鐘", "display clock"), L("板级限制", "板級限制", "board limit"), L("可靠性", "可靠性", "reliability")] }

/// Bit 10 (RELIABILITY) is set permanently by this firmware — idle and under load alike — and the GPU_IDLE
/// bit never appears, so it is a static guard flag rather than a live reason. Only the power/thermal/brake
/// bits mean the card is actually being limited right now.
private let throttleRealBits = (1 << 2) | (1 << 3) | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 9)

func throttleText(_ mask: Int) -> String {
    if mask < 0 { return "—" }
    if mask == 0 { return L("无（满频）", "無（滿頻）", "none (full clocks)") }
    var parts: [String] = []
    let names = throttleNames()
    for i in 0..<names.count where mask & (1 << i) != 0 { parts.append(names[i]) }
    if mask & throttleRealBits == 0 {
        return L("无（", "無（", "none (") + parts.joined(separator: "·") + L("常态标记）", "常態標記）", " flag)")
    }
    return parts.joined(separator: " · ")
}

func isThrottling(_ mask: Int) -> Bool {
    mask >= 0 && (mask & throttleRealBits) != 0
}

/// BAR1 as the card really has it: free space when RUSD reports it, otherwise the window NVRM placed (and,
/// when that window covers all of VRAM, a note that Resizable BAR is on).
func bar1Text(_ s: Snapshot) -> String {
    if s.bar1Free > 0 { return "\(s.bar1Free) / \(s.bar1Total) MB" }
    if s.vramTotalMB > 0 && s.bar1Total >= s.vramTotalMB { return "\(s.bar1Total) MB · ReBAR (whole VRAM)" }
    return "\(s.bar1Total) MB"
}

/// Green below 60 C, amber up to 75 C, red above — the same thresholds NVIDIA tools use for "hot".
/// Follows System Settings → General → Language & Region → Temperature.
/// `.GlobalPreferences` carries the explicit choice; without one the locale decides.
enum TempUnit {
    static var isFahrenheit: Bool {
        if let explicit = UserDefaults(suiteName: ".GlobalPreferences")?.string(forKey: "AppleTemperatureUnit") {
            return explicit.lowercased() == "fahrenheit"
        }
        if #available(macOS 13.0, *), Locale.current.measurementSystem == .us { return true }
        let fahrenheitRegions: Set<String> = ["US", "LR", "MM", "BS", "BZ", "KY", "PW"]
        if #available(macOS 13.0, *), let region = Locale.current.region?.identifier {
            return fahrenheitRegions.contains(region)
        }
        return fahrenheitRegions.contains((Locale.current.identifier as NSString).pathExtension.uppercased())
    }

    /// Converts a Celsius reading to whatever the system prefers.
    static func value(_ celsius: Int) -> Int {
        isFahrenheit ? Int((Double(celsius) * 9 / 5 + 32).rounded()) : celsius
    }

    /// Just the degree mark for the menu bar, a full unit for the menu.
    static var mark: String { isFahrenheit ? "°F" : "°C" }
    static var shortMark: String { "°" }
}

/// Cool, warm, hot: the default label ink (white on a dark menu) while cold, then orange, then red.
func tempColor(_ t: Int) -> NSColor {
    if t >= 75 { return .systemRed }
    if t >= 60 { return .systemOrange }
    return .labelColor
}

/* GDDR7 idles around 60 C and sits near 80 C under a bandwidth load, so the core thresholds would paint it
 * orange all day. Same three states as the core, shifted up: green while normal, orange once it is running
 * hotter than a memory load should take it, red in throttling territory. */
func vramTempColor(_ t: Int) -> NSColor {
    if t >= 92 { return .systemRed }
    if t >= 80 { return .systemOrange }
    return .labelColor
}

func loadColor(_ fraction: Double) -> NSColor {
    if fraction >= 0.85 { return .systemRed }
    if fraction >= 0.6 { return .systemOrange }
    return .systemBlue
}

// ---------------------------------------------------------------- views

final class BarView: NSView {
    var fraction: Double = 0
    var color: NSColor = .systemBlue

    override func draw(_ dirtyRect: NSRect) {
        let h: CGFloat = 6
        let y = (bounds.height - h) / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: bounds.width, height: h),
                     xRadius: h / 2, yRadius: h / 2).fill()
        let w = max(h, bounds.width * CGFloat(min(1, max(0, fraction))))
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: w, height: h),
                     xRadius: h / 2, yRadius: h / 2).fill()
    }
}

/// Shared rotor state for one fan. The angular speed *eases* towards the target instead of snapping, so
/// spin-up and spin-down look silky, and the phase survives menu rebuilds.
private final class FanRotor {
    var angle: CGFloat = 0
    var revPerSec: Double = 0
    var targetRevPerSec: Double = 0

    /// Exponential ease with a ~0.35 s time constant: quick enough to feel responsive, smooth enough that
    /// a fan stepping from 1100 to 2200 RPM accelerates visibly instead of jumping.
    func step(dt: Double) {
        let k = 1.0 - exp(-dt / 0.35)
        revPerSec += (targetRevPerSec - revPerSec) * k
        if abs(targetRevPerSec - revPerSec) < 0.002 { revPerSec = targetRevPerSec }
        angle += CGFloat(revPerSec * dt * 2.0 * Double.pi)
        let turn = CGFloat(2.0 * Double.pi)
        if angle > turn { angle -= turn }
    }
}

/// Global animation preference: literal rotor speed, or the smooth proportional one.
enum FanSettings {
    static var useTrueSpeed = false
}


/// Draw one seven-blade rotor into `box`. Used by the menu rows and by the menu bar item, so both spin the
/// same shape at the same speed. Colour comes from the caller (template images are tinted by AppKit).
func drawFanGlyph(in box: NSRect, angle: CGFloat, blades: Int = 7) {
    let c = NSPoint(x: box.midX, y: box.midY)
    let R = min(box.width, box.height) / 2 - 0.5
    guard R > 1 else { return }
    let hub = R * 0.33
    let base = angle
    let pitch = CGFloat.pi * 2.0 / CGFloat(blades)

    func polar(_ c: NSPoint, _ r: CGFloat, _ a: CGFloat) -> NSPoint {
        NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
    }

    let rIn = hub, rOut = R * 0.965
    let width = pitch * 0.52
    let sweep = pitch * 0.30
    let sCurve = pitch * 0.16
    func edge(_ s: CGFloat) -> CGFloat {
        sweep * s - sCurve * CGFloat(sin(Double(s) * Double.pi * 1.1))
    }
    for i in 0..<blades {
        let a0 = base + CGFloat(i) * pitch
        let steps = 22
        let p = NSBezierPath()
        for k in 0...steps {
            let s = CGFloat(k) / CGFloat(steps)
            let r = rIn + (rOut - rIn) * s
            let pt = polar(c, r, a0 - width / 2 + edge(s))
            if k == 0 { p.move(to: pt) } else { p.line(to: pt) }
        }
        for k in 0...6 {
            let a = a0 - width / 2 + edge(1) + width * CGFloat(k) / 6
            p.line(to: polar(c, rOut, a))
        }
        for k in stride(from: steps, through: 0, by: -1) {
            let s = CGFloat(k) / CGFloat(steps)
            let r = rIn + (rOut - rIn) * s
            p.line(to: polar(c, r, a0 + width / 2 + edge(s)))
        }
        p.close()
        p.fill()
    }

    let ring = NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: R * 2, height: R * 2))
    ring.appendOval(in: NSRect(x: c.x - R * 0.93, y: c.y - R * 0.93, width: R * 1.86, height: R * 1.86))
    ring.windingRule = .evenOdd
    ring.fill()
    NSBezierPath(ovalIn: NSRect(x: c.x - hub, y: c.y - hub, width: hub * 2, height: hub * 2)).fill()
}

/// The small chip that opens the status item: a rounded outline with a filled core, drawn in the bar's own
/// ink so it reads on a light and on a dark menu bar alike.
func drawChipGlyph(in box: NSRect) {
    let side = min(box.width, box.height)
    let outline = NSBezierPath(roundedRect: NSRect(x: box.midX - side / 2 + 0.7, y: box.midY - side / 2 + 0.7,
                                                   width: side - 1.4, height: side - 1.4),
                               xRadius: 2.8, yRadius: 2.8)
    outline.lineWidth = 1.2
    outline.stroke()
    let core = side * 0.32
    NSBezierPath(roundedRect: NSRect(x: box.midX - core / 2, y: box.midY - core / 2,
                                     width: core, height: core),
                 xRadius: 1, yRadius: 1).fill()
}


/// Icon that can breathe / blink / show tiny animated bars, driven by the same 30 Hz menu timer.
final class LiveIconView: NSView {
    enum Effect {
        case none
        case pulse(amp: Double, hz: Double)      // scale breathing (hot / high load)
        case blink(hz: Double)                   // alpha blink (actual throttling)
        case bars(value: Double, color: NSColor) // mini bar chart (utilisation)
    }

    var symbol = "circle"
    var tint: NSColor = .secondaryLabelColor
    var effect: Effect = .none
    private static let epoch = CACurrentMediaTime()
    private var t: Double { CACurrentMediaTime() - LiveIconView.epoch }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let time = t
        switch effect {
        case .bars(let value, let color):
            /* keep a visible floor so the bars breathe even at 10-20 % load */
            let base = CGFloat(min(1, max(0.22, value)))
            let shape: [CGFloat] = [0.55, 1.0, 0.75]
            for (i, h) in shape.enumerated() {
                let shimmer = 0.72 + 0.28 * sin(time * 5.0 + Double(i) * 1.9)
                let frac = max(0.12, min(1.0, base * h * shimmer))
                let bw: CGFloat = 3.5
                let x = bounds.minX + CGFloat(i) * (bw + 1.5)
                let bh = max(2, bounds.height * frac)
                ctx.setFillColor(color.cgColor)
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: bw, height: bh),
                             xRadius: 1.2, yRadius: 1.2).fill()
            }
        default:
            var alpha: CGFloat = 1
            var scale: CGFloat = 1
            if case .pulse(let amp, let hz) = effect {
                scale = 1 + CGFloat(amp) * CGFloat(sin(time * hz * 2 * Double.pi))
            }
            if case .blink(let hz) = effect {
                alpha = 0.30 + 0.70 * CGFloat(0.5 + 0.5 * sin(time * hz * 2 * Double.pi))
            }
            let cfg = NSImage.SymbolConfiguration(paletteColors: [tint.withAlphaComponent(alpha)])
            guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                  let img = base.withSymbolConfiguration(cfg) else { return }
            /* SF Symbols have their own aspect ratio (a thermometer is tall and narrow); fit inside the
             * square instead of stretching it. */
            let maxSide = min(bounds.width, bounds.height) * scale
            let ratio = img.size.height > 0 ? img.size.width / img.size.height : 1
            var w = maxSide, h = maxSide
            if ratio > 1 { h = maxSide / ratio } else if ratio > 0 { w = maxSide * ratio }
            img.draw(in: NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h))
        }
    }
}

// ---------------------------------------------------------------- localization

enum AppLanguage: String {
    case system, zh, zhHant, en

    /// Resolve "follow the system" into a concrete language code.
    static var effective: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: "language") ?? AppLanguage.system.rawValue
        switch AppLanguage(rawValue: raw) ?? .system {
        case .zh: return .zh
        case .zhHant: return .zhHant
        case .en: return .en
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            guard preferred.hasPrefix("zh") else { return .en }
            let traditional = preferred.contains("Hant") || preferred.contains("TW")
                || preferred.contains("HK") || preferred.contains("MO")
            return traditional ? .zhHant : .zh
        }
    }
}

/// Localised literal: simplified Chinese, traditional Chinese, English.
func L(_ zh: String, _ hant: String, _ en: String) -> String {
    switch AppLanguage.effective {
    case .zh: return zh
    case .zhHant: return hant
    case .en, .system: return en
    }
}

// ---------------------------------------------------------------- menu bar glyph

/// Fine-line chip glyph for the menu bar. A vector template image, so AppKit
/// re-renders it at the display's scale (crisp on Retina) and inks it with the
/// bar's own colour for light, dark and tinted menu bars alike.
// ---------------------------------------------------------------- app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    private var timer: Timer?
    var last = Snapshot()
    var sys = SystemSnapshot()      /* memory, disk, CPU, network, battery — see SystemStats.swift */
    private var cpu = CPUStatus()      /* IntelHybridCores readout, refreshed when a menu is built */
    private var barRotors: [Int: FanRotor] = [:]   /* menu bar rotors, one per fan */
    private var barTextWidth: CGFloat = 0          /* frozen so numbers changing never resize the item */
    private var barTimer: Timer?

    let menuWidth: CGFloat = 396
    private let rowHeight: CGFloat = 22

    private let showTempKey = "showTemp", showPowerKey = "showPower"
    private let showClocksKey = "showClocks"
    private let showVRAMKey = "showVRAM"
    private let showFanKey = "showFan", showUtilKey = "showUtil"
    private let trueFanSpeedKey = "fanTrueSpeed"
    /* Whole-machine fields: CPU load and temperature, memory, disk, network and battery. Each is a separate
     * switch because the bar has room for only so much. */
    let showCPULoadKey = "showCPULoad", showCPUTempKey = "showCPUTemp", showRAMKey = "showRAM"
    let showDiskKey = "showDisk", showNetKey = "showNet", showBatteryKey = "showBattery"
    let colorKey = "colorReadings"

    private var optionsMenu: NSMenu!
    private var liveViews: [NSView] = []
    private var suppressLiveRegistration = false   /* building a throwaway menu for a value sync */
    private var animTimer: Timer?
    private var menuOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.repairIfNeeded()      /* keep the agent pointing at this copy after an update or a move */
        PanelController.shared.model.applySavedLightingAtLaunch()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleClick(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        /* True rotor speed is the default now; the menu toggle can still switch to the damped one. */
        if UserDefaults.standard.object(forKey: trueFanSpeedKey) == nil {
            FanSettings.useTrueSpeed = true
        } else {
            FanSettings.useTrueSpeed = UserDefaults.standard.bool(forKey: trueFanSpeedKey)
        }
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        /* Switching between Dark and Light while running: redraw at once instead of waiting for the next
         * 2 s refresh. The ink itself is chosen per redraw in barInk(). */
        DistributedNotificationCenter.default.addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        refresh()      /* updateTitle() draws icon, both text lines and the chart into one image */
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer!, forMode: .common)
        /* Rotor animation rate; `defaults write … barFPS 0` disables it (used to measure the CPU cost). */
        let fps = (UserDefaults.standard.object(forKey: "barFPS") as? NSNumber)?.doubleValue ?? 30
        if fps > 0 {
            barTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / fps, repeats: true) { [weak self] _ in
                guard let self else { return }
                /* Nothing to animate unless the rotors are actually on screen. */
                guard self.on(self.showFanKey, default: self.defaultFor(self.showFanKey)), !self.last.fans.isEmpty else { return }
                for rotor in self.barRotors.values { rotor.step(dt: 1.0 / fps) }
                self.updateTitle()
            }
        }
        barTimer.map { RunLoop.main.add($0, forMode: .common) }
        /* The desktop widget rides the same 2 s tick; it starts on unless it was switched off. */
        DesktopWidgetController.shared.ingest(last)
        DesktopWidgetController.shared.onOpenDashboard = { [weak self] in
            guard let self, let button = self.statusItem.button else { return }
            PanelController.shared.toggle(relativeTo: button, app: self)
        }
        DesktopWidgetController.shared.restoreAtLaunch()
        /* A read-write NTFS mount must not outlive the app that switched it on: if the last run ended with one
         * open, put the volume back to read-only now. */
        NTFSController.shared.restoreStale()
    }

    func applicationWillTerminate(_ notification: Notification) {
        DesktopWidgetController.shared.close(remember: true)
        NTFSController.shared.restoreAll()
    }

    func refresh() {
        last = readSnapshot()
        sys = SystemStats.shared.read()
        PanelController.shared.refreshIfVisible()
        DesktopWidgetController.shared.ingest(last)
        updateTitle()
        /* The closed menus are deliberately not rebuilt here: handleClick() builds the one that is about to
         * open, so a build on this 2 s tick only repeated work on the main thread (it also spawned
         * launchctl for the login-item tick every time). */
    }

    // ---- menu delegate: animate the live icons only while the menu is on screen

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        animTimer?.invalidate()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            for v in self.liveViews { v.needsDisplay = true }
        }
        RunLoop.main.add(animTimer!, forMode: .common)
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        animTimer?.invalidate()
        animTimer = nil
    }

    /// Left click shows readings only; right click (or ctrl-click) shows the actions.
    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let right = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false)
        if right {
            optionsMenu = buildOptionsMenu()
            optionsMenu.delegate = self
            statusItem.menu = optionsMenu
        } else {
            /* Left click opens the glass dashboard panel; state changes and the tools live in the
             * right-click menu. */
            PanelController.shared.toggle(relativeTo: sender, app: self)
            return
        }
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // ---- status bar text

    /// Single source of truth for the menu-bar display defaults. The menu checkmarks and the renderer both
    /// read this, so they can never disagree (the fan rotors are the one item that is off by default).
    func defaultFor(_ key: String) -> Bool {
        switch key {
        case showFanKey, showNetKey: return false
        default: return true
        }
    }

    func on(_ key: String, default def: Bool) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil { return def }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// Ink for the menu bar: white on a dark bar, black on a light one, nothing else. AppKit's own tinting
    /// is not usable here — this machine's status button reports NSAppearanceNameVibrantLight even in Dark
    /// Mode (macOS 26), so a template image is inked black on a dark bar and the readings disappear. The
    /// colour is drawn into the image itself instead. Temperature colours stay in the menu rows only, so the
    /// bar keeps one calm colour.
    private func barInk() -> NSColor {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? .white : .black
    }

    func updateTitle() {
        guard let button = statusItem.button else { return }
        if !last.loaded {
            button.image = nil
            button.attributedTitle = NSAttributedString(
                string: " " + L("未加载", "未載入", "not loaded"),
                attributes: [.font: button.font ?? NSFont.systemFont(ofSize: 10.5),
                             .foregroundColor: barInk()])
            return
        }

        /* Everything — icon, both text lines and the chart — is drawn into one image, already in the bar's
         * own ink (see barInk()), so the readings stay readable on a light or a dark menu bar. */
        let image = menuBarImage()
        button.title = ""
        button.attributedTitle = NSAttributedString(string: "")
        button.image = image
        button.imagePosition = .imageOnly
        statusItem.length = image.size.width
    }

    /// N spinning rotors (one per detected fan) plus two compact text lines. Drawn into a template image so
    /// AppKit tints it like any system status item.
    func menuBarImage() -> NSImage {
        let iconSide: CGFloat = 17      // same size as the rotor drawn in the menu rows
        let iconGap: CGFloat = 2
        let line1Font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

        func width(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }

        /* Fixed slots: each field reserves the width of its widest plausible value, so a reading going
         * 9 → 10 or 99 → 100 never changes the item's width. */
        struct Slot { let text: String; let width: CGFloat; let font: NSFont; let color: NSColor?; let lead: CGFloat; let divider: Bool }
        var slots: [Slot] = []
        let ink = barInk()
        let colored = on(colorKey, default: defaultFor(colorKey))

        /* Cool readings keep the bar's own ink (white on a dark bar, black on a light one), warm ones turn
         * orange and hot ones red — the same rule the panel uses, so both surfaces agree. */
        func reading(_ value: Double, warn: Double, hot: Double) -> NSColor {
            colored ? ReadingColor.of(value, warn: warn, hot: hot, base: ink) : ink
        }
        func slot(_ text: String, _ reserve: String, _ color: NSColor,
                  lead: CGFloat = 0, divider: Bool = false) -> Slot {
            Slot(text: text, width: width(reserve, line1Font), font: line1Font, color: color,
                 lead: lead, divider: divider)
        }
        func gigabytes(_ bytes: Int64) -> Int { Int((Double(bytes) / 1_073_741_824).rounded()) }

        /* One line, four groups: the card's core trio, its memory and clock, the machine, the network.
         * Every group starts with a hairline divider, so the run of numbers stays readable without a second
         * row pushing the item taller than the menu bar. */
        if on(showTempKey, default: defaultFor(showTempKey)) {
            slots.append(slot("\(TempUnit.value(last.temp))°", "88°",
                              reading(Double(last.temp), warn: 60, hot: 75)))
        }
        if on(showUtilKey, default: defaultFor(showUtilKey)) {
            slots.append(slot("\(last.util)%", "888%", reading(Double(last.util), warn: 60, hot: 85)))
        }
        if on(showPowerKey, default: defaultFor(showPowerKey)) {
            let fraction = last.limitMW > 0 ? Double(last.powerMW) / Double(last.limitMW) * 100 : 0
            slots.append(slot("\(last.powerMW / 1000)W", "999W", reading(fraction, warn: 60, hot: 85)))
        }
        if on(showClocksKey, default: defaultFor(showClocksKey)) {
            slots.append(slot("\(last.gpcMHz)MHz", "9999MHz", ink, lead: 4, divider: !slots.isEmpty))
        }
        if on(showVRAMKey, default: defaultFor(showVRAMKey)), last.vramUsedMB > 0 {
            let usedGB = Double(last.vramUsedMB) / 1024.0
            let usedText = usedGB < 10 ? String(format: "%.1f", usedGB) : String(format: "%.0f", usedGB)
            let fraction = last.vramTotalMB > 0 ? Double(last.vramUsedMB) / Double(last.vramTotalMB) * 100 : 0
            slots.append(slot("\(usedText)G", "8.8G", reading(fraction, warn: 60, hot: 85)))
        }
        if on(showRAMKey, default: defaultFor(showRAMKey)), sys.memTotal > 0 {
            slots.append(slot("\(gigabytes(Int64(sys.memUsed)))G", "128G",
                              reading(sys.memFraction * 100, warn: 75, hot: 90),
                              lead: 4, divider: !slots.isEmpty))
        }
        if on(showDiskKey, default: defaultFor(showDiskKey)), sys.diskTotal > 0 {
            slots.append(slot("\(gigabytes(sys.diskFree))G", "999G",
                              reading(sys.diskUsedFraction * 100, warn: 75, hot: 90)))
        }
        if on(showCPULoadKey, default: defaultFor(showCPULoadKey)) {
            slots.append(slot("\(Int((sys.cpuLoad * 100).rounded()))%", "100%",
                              reading(sys.cpuLoad * 100, warn: 60, hot: 85)))
        }
        if let cpuTemp = sys.cpuTemp, on(showCPUTempKey, default: defaultFor(showCPUTempKey)) {
            slots.append(slot("\(TempUnit.value(cpuTemp))°", "88°",
                              reading(Double(cpuTemp), warn: 75, hot: 90)))
        }
        if on(showBatteryKey, default: defaultFor(showBatteryKey)), sys.battery >= 0 {
            slots.append(slot("\(sys.battery)%", "100%",
                              reading(Double(100 - sys.battery), warn: 50, hot: 80),
                              lead: 4, divider: !slots.isEmpty))
        }
        if on(showNetKey, default: defaultFor(showNetKey)) {
            /* The arrow is part of the reading, so an idle link shows "↓0" instead of a bare "0" that reads
             * like a broken field. */
            slots.append(slot("↓" + CompactRate.text(sys.netDown), "↓9.9M", ink,
                              lead: 4, divider: !slots.isEmpty))
        }

        if slots.isEmpty {
            slots = [slot("\(TempUnit.value(last.temp))°", "88°", ink)]
        }

        /* Compact gaps inside each line, plus the extra room a group separator needs. The item width is frozen
         * once, so digits changing never resize it. */
        let slotGap: CGFloat = 2.5
        let dividerRoom: CGFloat = 4.5

        func lineWidth(_ slots: [Slot]) -> CGFloat {
            var total: CGFloat = 0
            for (index, slot) in slots.enumerated() {
                total += slot.lead + (slot.divider ? dividerRoom : 0) + slot.width
                if index < slots.count - 1 { total += slotGap }
            }
            return total
        }

        /* Frozen once, so a reading ticking over never resizes the item. */
        if barTextWidth == 0 {
            barTextWidth = ceil(lineWidth(slots)) + 6
        }
        let textWidth = barTextWidth

        /* One rotor per detected fan (capped at four so the item cannot grow unbounded). A laptop card with
         * no fan of its own shows the system fans here instead, so the menu bar matches the menu. */
        let fanSpeeds = last.fans.isEmpty ? last.systemFans.map { $0.rpm } : last.fans
        let shownFans = on(showFanKey, default: defaultFor(showFanKey)) ? min(fanSpeeds.count, 4) : 0
        for i in 0..<shownFans {
            let rotor = barRotors[i] ?? FanRotor()
            barRotors[i] = rotor
            let real = Double(max(0, fanSpeeds[i])) / 60.0
            rotor.targetRevPerSec = FanSettings.useTrueSpeed ? real : min(2.5, real / 10.0)
        }

        let chipSide: CGFloat = 13
        let chipGap: CGFloat = 4
        let fansWidth = shownFans > 0
            ? CGFloat(shownFans) * iconSide + CGFloat(shownFans - 1) * iconGap + 3
            : 0
        /* chip · fans · text: one fixed left block, so the fields never shift when the rotors appear. */
        let leading = 1 + chipSide + chipGap + fansWidth
        let width = leading + textWidth + 1
        let height: CGFloat = 22

        let rotorAngles: [CGFloat] = (0..<shownFans).map { barRotors[$0]?.angle ?? 0 }
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            ink.setFill()
            ink.setStroke()
            drawChipGlyph(in: NSRect(x: 1, y: (height - chipSide) / 2, width: chipSide, height: chipSide))
            var x: CGFloat = 1 + chipSide + chipGap
            for i in 0..<shownFans {
                let angle = i < rotorAngles.count ? rotorAngles[i] : 0
                drawFanGlyph(in: NSRect(x: x, y: (height - iconSide) / 2, width: iconSide, height: iconSide),
                             angle: angle)
                x += iconSide + iconGap
            }

            func drawLine(_ slots: [Slot], baselineY: CGFloat) {
                guard !slots.isEmpty else { return }
                var cursor = leading
                for slot in slots {
                    cursor += slot.lead
                    if slot.divider {
                        ink.withAlphaComponent(0.28).setFill()
                        NSBezierPath(rect: NSRect(x: cursor + 1, y: (height - 12) / 2,
                                                  width: 0.6, height: 12)).fill()
                        ink.setFill()
                        cursor += dividerRoom
                    }
                    (slot.text as NSString).draw(at: NSPoint(x: cursor, y: baselineY),
                                                 withAttributes: [.font: slot.font, .foregroundColor: slot.color ?? ink])
                    cursor += slot.width + slotGap
                }
            }

            /* One row: centre the cap band rather than the font's full line box, so the digits sit in the
             * middle of the bar instead of a few points low. */
            /* NSString.draw(at:) anchors the bottom of the line box, not the baseline, and the digits use only
             * the upper part of that box. Centring the whole line box (measured: ink rows 7…14 of 22) puts
             * the digits on row 10.5 — the same middle line as the chip glyph and the rotors. */
            let lineBox = line1Font.ascender - line1Font.descender
            let baseline = ((height - lineBox) / 2).rounded(.down)
            drawLine(slots, baselineY: baseline)
            return true
        }
        /* Not a template: the ink is already drawn, so AppKit must not re-tint it. */
        image.isTemplate = false
        return image
    }

    func sectionHeader(_ text: String) -> NSMenuItem {
        let width = menuWidth, height: CGFloat = 20
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        l.frame = NSRect(x: 14, y: 3, width: width - 28, height: height - 5)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    /// A group that belongs to the section above it (the process list under GPU utilisation). Same type as a
    /// section header, but padded on top so the two levels read differently.
    func subHeader(_ text: String) -> NSMenuItem {
        let width = menuWidth, height: CGFloat = 24
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        l.frame = NSRect(x: 14, y: 2, width: width - 28, height: 14)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    func row(_ label: String, _ value: String,
                     color: NSColor = .labelColor,
                     symbol: String? = nil,
                     labelColor: NSColor = .secondaryLabelColor,
                     labelWeight: NSFont.Weight = .regular,
                     icon: NSImage? = nil,
                     iconTint: NSColor = .secondaryLabelColor,
                     effect: LiveIconView.Effect = .none,
                     bar: (fraction: Double, color: NSColor)? = nil,
                     detail: String? = nil) -> NSMenuItem {
        let width = menuWidth, height = rowHeight
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        var labelX: CGFloat = 14
        if let icon {
            let iv = NSImageView(frame: NSRect(x: 12, y: (height - 16) / 2, width: 16, height: 16))
            iv.image = icon
            iv.imageScaling = .scaleProportionallyUpOrDown
            v.addSubview(iv)
            labelX = 34
        } else if let name = symbol {
            let iv = LiveIconView(frame: NSRect(x: 12, y: (height - 15) / 2, width: 16, height: 15))
            iv.symbol = name
            iv.tint = iconTint
            iv.effect = effect
            v.addSubview(iv)
            if !suppressLiveRegistration { liveViews.append(iv) }
            labelX = 34
        }

        let l = NSTextField(labelWithString: label)
        l.font = NSFont.systemFont(ofSize: 12, weight: labelWeight)
        l.textColor = labelColor
        l.lineBreakMode = .byTruncatingTail
        l.frame = NSRect(x: labelX, y: 3, width: 150, height: height - 6)
        v.addSubview(l)

        /* The value column keeps one right edge whether or not the row carries a bar, so numbers line up down
         * the whole menu; a bar is tucked in to the left of its number instead of pushing it out. */
        let barWidth: CGFloat = 44
        let valueRight: CGFloat = width - 14
        /* An optional secondary string (the process name) sits between the label and the value and gives up
         * space to the number instead of pushing it around. */
        if let detail, !detail.isEmpty {
            let d = NSTextField(labelWithString: detail)
            d.font = NSFont.systemFont(ofSize: 12)
            d.textColor = .tertiaryLabelColor
            d.lineBreakMode = .byTruncatingMiddle
            let x = labelX + 76
            d.frame = NSRect(x: x, y: 3, width: max(40, valueRight - 62 - x), height: height - 6)
            v.addSubview(d)
        }
        let r = NSTextField(labelWithString: value)
        r.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        r.textColor = color
        r.alignment = .right
        r.frame = NSRect(x: labelX + 118, y: 3, width: max(60, valueRight - labelX - 118), height: height - 6)
        v.addSubview(r)

        if let b = bar {
            let valueW = r.intrinsicContentSize.width
            let x = max(labelX + 120, valueRight - valueW - 8 - barWidth)
            let bv = BarView(frame: NSRect(x: x, y: 0, width: barWidth, height: height))
            bv.fraction = b.fraction
            bv.color = b.color
            v.addSubview(bv)
        }

        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    func action(_ title: String, _ sel: Selector, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        if let s = symbol, let img = NSImage(systemSymbolName: s, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        return item
    }

    func toggleItem(_ title: String, key: String, default def: Bool? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(toggleTitleOption(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = key
        item.state = on(key, default: def ?? defaultFor(key)) ? .on : .off
        return item
    }



    /// Right-click menu: everything that changes state or leaves the app.
    func buildOptionsMenu() -> NSMenu {
        cpu = CPUStatus.read()
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(sectionHeader(L("操作", "操作", "Actions")))
        menu.addItem(action(L("打开面板…", "開啟面板…", "Open dashboard…"), #selector(openDashboard), symbol: "rectangle.on.rectangle"))
        if last.loaded {
            menu.addItem(action(L("复制全部", "複製全部", "Copy all"), #selector(copyAll), symbol: "doc.on.doc"))
            menu.addItem(action(L("立即刷新", "立即重新整理", "Refresh now"), #selector(refreshNow), symbol: "arrow.clockwise"))
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("设置", "設定", "Settings")))
        let enabledNow = LoginItem.isEnabled
        let loginItem = NSMenuItem(title: enabledNow ? L("开机自启动", "開機自動啟動", "Start at login") : L("开机自启动（已关闭）", "開機自動啟動（已關閉）", "Start at login (off)"),
                                   action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.image = NSImage(systemSymbolName: "power.circle", accessibilityDescription: nil)
        loginItem.state = enabledNow ? .on : .off
        menu.addItem(loginItem)

        /* The desktop widget: the same readings the bar carries, plus the detail that does not fit there. */
        let widgetItem = NSMenuItem(title: L("桌面小组件", "桌面小工具", "Desktop widget"),
                                    action: #selector(toggleDesktopWidget(_:)), keyEquivalent: "")
        widgetItem.target = self
        widgetItem.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        widgetItem.state = DesktopWidgetController.shared.isShown ? .on : .off
        menu.addItem(widgetItem)

        /* The plate variety Apple offers for widgets: frosted (default) or clear. */
        let glassMenu = NSMenu()
        let storedGlass = UserDefaults.standard.string(forKey: "desktopWidgetGlass") ?? WidgetGlassStyle.regular.rawValue
        for style in [WidgetGlassStyle.regular, .clear] {
            let item = NSMenuItem(title: style.title, action: #selector(setWidgetGlass(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = storedGlass == style.rawValue ? .on : .off
            glassMenu.addItem(item)
        }
        let glassItem = NSMenuItem(title: L("小组件外观", "小工具外觀", "Widget appearance"), action: nil, keyEquivalent: "")
        glassItem.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil)
        glassItem.submenu = glassMenu
        menu.addItem(glassItem)

        let titleMenu = NSMenu()
        titleMenu.addItem(toggleItem(L("温度", "溫度", "Temperature"), key: showTempKey))
        titleMenu.addItem(toggleItem(L("功耗", "功耗", "Power"), key: showPowerKey))
        titleMenu.addItem(toggleItem(L("风扇", "風扇", "Fan"), key: showFanKey))
        titleMenu.addItem(toggleItem(L("频率", "頻率", "Clocks"), key: showClocksKey))
        titleMenu.addItem(toggleItem(L("显存", "顯存", "VRAM"), key: showVRAMKey))
        titleMenu.addItem(toggleItem(L("利用率", "使用率", "Utilization"), key: showUtilKey))
        titleMenu.addItem(toggleItem(L("CPU 负载", "CPU 負載", "CPU load"), key: showCPULoadKey))
        titleMenu.addItem(toggleItem(L("CPU 温度", "CPU 溫度", "CPU temperature"), key: showCPUTempKey))
        titleMenu.addItem(toggleItem(L("内存", "記憶體", "Memory"), key: showRAMKey))
        titleMenu.addItem(toggleItem(L("硬盘剩余", "硬碟剩餘", "Storage free"), key: showDiskKey))
        titleMenu.addItem(toggleItem(L("网络", "網路", "Network"), key: showNetKey))
        titleMenu.addItem(toggleItem(L("电池", "電池", "Battery"), key: showBatteryKey))
        titleMenu.addItem(.separator())
        titleMenu.addItem(toggleItem(L("按数值着色", "依數值著色", "Colour by value"), key: colorKey))
        let langMenu = NSMenu()
        let stored = UserDefaults.standard.string(forKey: "language") ?? AppLanguage.system.rawValue
        for (title, value) in [("跟随系统 / 跟隨系統 / System", AppLanguage.system.rawValue),
                               ("简体中文", AppLanguage.zh.rawValue),
                               ("繁體中文", AppLanguage.zhHant.rawValue),
                               ("English", AppLanguage.en.rawValue)] {
            let item = NSMenuItem(title: title, action: #selector(setLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = stored == value ? .on : .off
            langMenu.addItem(item)
        }
        let langItem = NSMenuItem(title: L("语言", "語言", "Language"), action: nil, keyEquivalent: "")
        langItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        langItem.submenu = langMenu
        menu.addItem(langItem)

        let titleItem = NSMenuItem(title: L("菜单栏显示", "選單列顯示", "Menu bar"), action: nil, keyEquivalent: "")
        titleItem.image = NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil)
        titleItem.submenu = titleMenu
        menu.addItem(titleItem)

        /* IntelHybridCores profile switch: one sysctl write, no reboot. Disabled when the plugin does not
         * publish debug.hc_profile (older builds), so the entry never lies about what it can do. */
        let cpuMenu = NSMenu()
        for i in 0..<CPUStatus.profileNames.count {
            let item = NSMenuItem(title: cpuProfileTitle(i), action: #selector(setCPUProfile(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = cpu.profile == i ? .on : .off
            cpuMenu.addItem(item)
        }
        let cpuItem = NSMenuItem(title: L("CPU 功耗配置", "CPU 功耗設定", "CPU power profile"), action: nil, keyEquivalent: "")
        cpuItem.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil)
        cpuItem.submenu = cpuMenu
        cpuItem.isEnabled = cpu.writable
        menu.addItem(cpuItem)

        menu.addItem(.separator())
        menu.addItem(sectionHeader(L("清理与工具", "清理與工具", "Cleanup & tools")))
        for item in buildCleanMenuItems() { menu.addItem(item) }

        if last.loaded {
            menu.addItem(.separator())
            menu.addItem(sectionHeader(L("状态", "狀態", "Status")))
            menu.addItem(row(L("驱动数据", "驅動數據", "Driver data"), "live \(last.live) · poll \(last.poll) · layout \(last.layout)",
                             color: .tertiaryLabelColor, symbol: "waveform.path.ecg",
                             effect: last.live == 1 ? .pulse(amp: 0.20, hz: 0.7) : .none))
        }

        menu.addItem(.separator())
        menu.addItem(action(L("退出", "結束", "Quit"), #selector(quit), symbol: "power"))
        return menu
    }

    // ---- actions

    // ---- autostart (the LaunchAgent installed by app/install.sh; enabled/disabled per user domain)

    @objc private func setWidgetGlass(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = WidgetGlassStyle(rawValue: raw) else { return }
        UserDefaults.standard.set(raw, forKey: "desktopWidgetGlass")
        DesktopWidgetController.shared.setGlassStyle(style)
    }

    @objc private func toggleDesktopWidget(_ sender: NSMenuItem) {
        DesktopWidgetController.shared.toggle()
        sender.state = DesktopWidgetController.shared.isShown ? .on : .off
    }

    @objc private func toggleFanSpeedMode(_ sender: NSMenuItem) {
        FanSettings.useTrueSpeed.toggle()
        UserDefaults.standard.set(FanSettings.useTrueSpeed, forKey: trueFanSpeedKey)
        sender.state = FanSettings.useTrueSpeed ? .on : .off
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        if LoginItem.isEnabled {
            LoginItem.disable()
        } else if !LoginItem.enable() {
            /* Creating the agent can fail when LaunchAgents is not writable; say so instead of lying. */
            let alert = NSAlert()
            alert.messageText = L("无法设置开机自启动", "無法設定開機自動啟動", "Could not enable start at login")
            alert.informativeText = plistURLMessage()
            alert.runModal()
        }
        let enabled = LoginItem.isEnabled
        sender.state = enabled ? .on : .off
        sender.title = enabled ? L("开机自启动", "開機自動啟動", "Start at login")
                              : L("开机自启动（已关闭）", "開機自動啟動（已關閉）", "Start at login (off)")
    }

    private func plistURLMessage() -> String {
        L("请确认 \(LoginItem.plistURL.path) 可写。", "請確認 \(LoginItem.plistURL.path) 可寫。",
          "Please check that \(LoginItem.plistURL.path) is writable.")
    }

    /// Re-measures the status item after a menu bar option changed, so the new field shows up at once.
    func applyBarOptions() {
        barTextWidth = 0
        updateTitle()
    }

    /// The right-click menu is built on demand; this rebuilds it so a toggle flipped in the dashboard and
    /// the menu never disagree.
    func rebuildOptionMenus() {
        optionsMenu = buildOptionsMenu()
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
    @objc private func refreshNow() { refresh() }

    private func cpuProfileTitle(_ index: Int) -> String {
        switch index {
        case 1:  return L("加速（Boost）", "加速（Boost）", "Boost")
        case 2:  return L("保护（Safeguard）", "保護（Safeguard）", "Safeguard")
        default: return L("普通（Normal）", "普通（Normal）", "Normal")
        }
    }

    /// One sysctl write; the kext validates the index and refuses anything else, so the worst case here is
    /// a beep and an unchanged profile.
    @objc private func setCPUProfile(_ sender: NSMenuItem) {
        guard CPUStatus.setProfile(sender.tag) else { NSSound.beep(); return }
        cpu = CPUStatus.read()
        refresh()
    }

    @objc private func setLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: "language")
        optionsMenu = buildOptionsMenu()
        updateTitle()
    }

    @objc private func toggleTitleOption(_ sender: NSMenuItem) {
        barTextWidth = 0
        guard let key = sender.representedObject as? String else { return }
        let now = !on(key, default: defaultFor(key))
        UserDefaults.standard.set(now, forKey: key)
        sender.state = now ? .on : .off
        updateTitle()
    }

    @objc func copyAll() {
        var lines: [String] = ["SMCNvidiaGPU"]
        if last.vramTemp > 0 { lines.append(L("显存温度: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)", "顯存溫度: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)", "VRAM temperature: \(TempUnit.value(last.vramTemp)) \(TempUnit.mark)")) }
        lines.append(L("核心温度: \(TempUnit.value(last.temp)) \(TempUnit.mark)", "核心溫度: \(TempUnit.value(last.temp)) \(TempUnit.mark)", "Core temperature: \(TempUnit.value(last.temp)) \(TempUnit.mark)"))
        lines.append(L("功耗(平均): \(watts(last.powerMW))", "功耗(平均): \(watts(last.powerMW))", "Average power: \(watts(last.powerMW))"))
        if last.instMW > 0 { lines.append(L("功耗(瞬时): \(watts(last.instMW))", "功耗(瞬時): \(watts(last.instMW))", "Instant power: \(watts(last.instMW))")) }
        if last.tgpMW > 0 { lines.append("TGP: \(watts(last.tgpMW))") }
        if last.limitMW > 0 {
            let text = last.limitReqMW > 0 && last.limitReqMW != last.limitMW ? "\(watts(last.limitMW)) (请求 \(watts(last.limitReqMW)))" : watts(last.limitMW)
            lines.append(L("功率上限: \(text)", "功率上限: \(text)", "Power limit: \(text)"))
        }
        if last.tgpPresent {
            let v: String
            if last.tgpEnable == 0 { v = "fixed" }
            else if last.tgpAC < 0 { v = "unknown" } else if last.tgpAC > 0 { v = "mains" } else { v = "battery" }
            lines.append(L("电源预算: \(v)", "電源預算: \(v)", "Power budget: \(v)"))
        }
        for (i, rpm) in last.fans.enumerated() { lines.append(L("风扇 ", "風扇 ", "Fan ") + "\(i + 1): \(rpm) RPM") }
        for fan in last.systemFans { lines.append("\(fan.name): \(fan.rpm) RPM") }
        if last.procPid > 0 {
            lines.append(L("GPU 进程: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %",
                           "GPU 進程: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %",
                           "GPU process: \(GPUProcess.name(for: last.procPid)) \(last.procUtil) %"))
        }
        lines.append(L("GPU 利用率: \(last.util) %", "GPU 使用率: \(last.util) %", "GPU utilization: \(last.util) %"))
        lines.append(L("引擎: FB\(last.fb)% 编\(last.enc)% 解\(last.dec)% JPG\(last.jpg)% OFA\(last.ofa)%", "引擎: FB\(last.fb)% 編\(last.enc)% 解\(last.dec)% JPG\(last.jpg)% OFA\(last.ofa)%", "Engines: FB \(last.fb)% enc \(last.enc)% dec \(last.dec)% jpg \(last.jpg)% ofa \(last.ofa)%"))
        lines.append(L("核心频率: \(last.gpcMHz) MHz", "核心頻率: \(last.gpcMHz) MHz", "Core clock: \(last.gpcMHz) MHz"))
        lines.append(L("显存频率: \(last.dramMHz) MHz", "顯存頻率: \(last.dramMHz) MHz", "Memory clock: \(last.dramMHz) MHz"))
        if last.vramTotalMB > 0 { lines.append(L("显存: \(last.vramUsedMB)/\(last.vramTotalMB) MB", "顯存: \(last.vramUsedMB)/\(last.vramTotalMB) MB", "VRAM: \(last.vramUsedMB)/\(last.vramTotalMB) MB")) }
        lines.append("P-State: P\(last.pstate)")
        if last.pcieGen > 0 || last.pcieWidth > 0 {
            lines.append("PCIe: " + (last.pcieGen > 0 ? "Gen\(last.pcieGen)" : "")
                         + (last.pcieWidth > 0 ? " x\(last.pcieWidth)" : ""))
        }
        if let metal = MetalInfo.number { lines.append("Metal: " + metal) }
        lines.append(L("降频原因: ", "降頻原因: ", "Throttle reason: ") + throttleText(last.throttle))
        if let v = last.vbios { lines.append("VBIOS: \(v)") }
        lines.append(L("状态: ", "狀態: ", "Status: ") + last.state)

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

func runApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
