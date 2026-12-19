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

// ---------------------------------------------------------------- CUDA

/// The CUDA line System Information prints under "Metal Support", verbatim.
///
/// The wording is Apple's, and it changes between releases ("12.9（兼容接口）" today), so this does not build
/// the string itself: it runs `system_profiler SPDisplaysDataType`, finds the CUDA row and keeps whatever sits
/// to the right of the colon. No CUDA row means no CUDA driver, and the menu row disappears with it.
enum CUDAInfo {
    private static let queue = DispatchQueue(label: "org.nullmoth.SMCNvidiaGPUStatus.cuda")
    private static let lock = NSLock()
    private static var cached: String?
    private static var loadedAt = Date.distantPast
    private static var loading = false

    /// Called on the main queue whenever a probe finishes, so the menu and title can pick the value up.
    static var didChange: (() -> Void)?

    /// The cached value. Anything older than five minutes starts a background refresh and is returned as is.
    static func current() -> String? {
        lock.lock()
        let value = cached
        let stale = Date().timeIntervalSince(loadedAt) > 300
        lock.unlock()
        if stale { refresh() }
        return value
    }

    static func refresh() {
        lock.lock()
        if loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        queue.async {
            let value = systemValue() ?? libraryValue()
            lock.lock()
            cached = value
            loadedAt = Date()
            loading = false
            lock.unlock()
            DispatchQueue.main.async { didChange?() }
        }
    }

    /// What System Information says, character for character.
    private static func systemValue() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPDisplaysDataType"]
        task.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.lowercased().contains("cuda") {
            for separator in [":", "："] {
                guard let range = line.range(of: separator) else { continue }
                let value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    // MARK: device attributes

    struct Device {
        let index: Int
        let name: String
        let major: Int
        let minor: Int
        let sm: Int
        let totalMiB: Int
        let maxThreadsPerBlock: Int
        let warpSize: Int
        let sharedMemPerBlock: Int
        let ecc: Bool

        /// Blackwell parts carry 128 CUDA cores per SM; derived so it follows whatever the driver reports.
        var cores: Int { sm * 128 }
    }

    /// Every device the CUDA driver reports, in enumeration order. The menu grows a per-device block
    /// when this holds more than one entry, so a second card needs no new code, only testing.
    static let devices: [Device] = loadDevices()

    /// The card the rest of the menu describes today (single-GPU UI).
    static var device: Device? { devices.first }

    /// Hackintosh-cuda v0.2.9 installs one CUDA build per GPU target under
    /// `~/Library/Application Support/GeekAudio/Hackintosh-cuda-Inference/current/targets/`.
    /// Try the target that matches this card first, then the older fixed locations.
    private static var libraries: [String] {
        let root = NSHomeDirectory() + "/Library/Application Support/GeekAudio/Hackintosh-cuda-Inference/current/targets"
        var targets = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let model = (GPUIdentity.current()?.name ?? "").lowercased()
        let preferred: String?
        if model.contains("rtx 50") { preferred = "sm_120" }
        else if model.contains("rtx 40") { preferred = "sm_89" }
        else if model.contains("rtx 30") { preferred = "sm_86" }
        else if model.contains("rtx 20") || model.contains("gtx 16") { preferred = "sm_75" }
        else { preferred = nil }
        targets.sort { a, b in
            if a == preferred { return true }
            if b == preferred { return false }
            return a < b
        }
        var paths = targets.map { root + "/" + $0 + "/bin/libcuda.dylib" }
        paths += [
            NSHomeDirectory() + "/Library/Application Support/GeekAudio/NVK-CUDA-SDK/current/bin/libcuda.dylib",
            "/usr/local/cuda/lib/libcuda.dylib",
            "/usr/local/cuda/lib64/libcuda.dylib",
            "libcuda.dylib",
        ]
        return paths
    }

    private static func loadDevices() -> [Device] {
        let candidates = libraries
        typealias InitFn = @convention(c) (UInt32) -> Int32
        typealias GetCountFn = @convention(c) (UnsafeMutablePointer<Int32>) -> Int32
        typealias GetDeviceFn = @convention(c) (UnsafeMutablePointer<Int32>, Int32) -> Int32
        typealias GetAttrFn = @convention(c) (UnsafeMutablePointer<Int32>, Int32, Int32) -> Int32
        typealias GetNameFn = @convention(c) (UnsafeMutablePointer<CChar>, Int32, Int32) -> Int32

        for path in candidates {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
                  let initSym = dlsym(handle, "cuInit"),
                  let getDeviceSym = dlsym(handle, "cuDeviceGet"),
                  let getAttrSym = dlsym(handle, "cuDeviceGetAttribute"),
                  let getNameSym = dlsym(handle, "cuDeviceGetName") else { continue }

            _ = unsafeBitCast(initSym, to: InitFn.self)(0)
            var count: Int32 = 0
            if let countSym = dlsym(handle, "cuDeviceGetCount") {
                _ = unsafeBitCast(countSym, to: GetCountFn.self)(&count)
            }
            if count <= 0 { count = 1 }
            let getDevice = unsafeBitCast(getDeviceSym, to: GetDeviceFn.self)
            let getAttr = unsafeBitCast(getAttrSym, to: GetAttrFn.self)
            let getName = unsafeBitCast(getNameSym, to: GetNameFn.self)

            var found: [Device] = []
            for index in 0..<min(Int(count), 8) {
                var dev: Int32 = 0
                guard getDevice(&dev, Int32(index)) == 0 else { continue }
                func attr(_ which: Int32) -> Int {
                    var value: Int32 = 0
                    return getAttr(&value, which, dev) == 0 ? Int(value) : 0
                }
                let major = attr(75)   // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR
                let minor = attr(76)   // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR
                let sm = attr(16)      // CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT
                let threads = attr(1)  // CU_DEVICE_ATTRIBUTE_MAX_THREADS_PER_BLOCK
                let warp = attr(10)    // CU_DEVICE_ATTRIBUTE_WARP_SIZE
                let shared = attr(8)   // CU_DEVICE_ATTRIBUTE_SHARED_MEMORY_PER_BLOCK
                let ecc = attr(35)     // CU_DEVICE_ATTRIBUTE_ECC_ENABLED
                guard major > 0, sm > 0 else { continue }

                var totalBytes = 0
                if let totalSym = dlsym(handle, "cuDeviceTotalMem_v2") {
                    typealias TotalMemFn = @convention(c) (UnsafeMutablePointer<Int>, Int32) -> Int32
                    var bytes = 0
                    if unsafeBitCast(totalSym, to: TotalMemFn.self)(&bytes, dev) == 0 { totalBytes = bytes }
                }

                var nameBuffer = [CChar](repeating: 0, count: 256)
                var name = ""
                if getName(&nameBuffer, 256, dev) == 0 {
                    name = String(cString: nameBuffer)
                }
                found.append(Device(index: index, name: name,
                                    major: major, minor: minor, sm: sm,
                                    totalMiB: totalBytes / (1024 * 1024),
                                    maxThreadsPerBlock: threads,
                                    warpSize: warp,
                                    sharedMemPerBlock: shared,
                                    ecc: ecc != 0))
            }
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Used only when the profiler cannot answer: ask the CUDA driver for its version (12090 is 12.9).
    private static func libraryValue() -> String? {
        let candidates = libraries
        typealias VersionFn = @convention(c) (UnsafeMutablePointer<Int32>) -> Int32
        for path in candidates {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { continue }
            guard let symbol = dlsym(handle, "cuDriverGetVersion") else { continue }
            var raw: Int32 = 0
            if unsafeBitCast(symbol, to: VersionFn.self)(&raw) == 0, raw >= 1000 {
                return "\(raw / 1000).\((raw % 1000) / 10)"
            }
        }
        return nil
    }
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

/// All GPU telemetry, fan fallback and BAR1 lookup live in syscore (Rust); this maps the C struct.
func readSnapshot() -> Snapshot {
    var s = Snapshot()
    let fanCountKey = "fanSlotsSeen"
    let rememberedSlots = UserDefaults.standard.integer(forKey: fanCountKey)
    var raw = ScGpu()
    raw.remembered_slots = Int32(rememberedSlots)
    sc_gpu_snapshot(&raw)
    if Int(raw.fan_slots_seen) > rememberedSlots {
        UserDefaults.standard.set(Int(raw.fan_slots_seen), forKey: fanCountKey)
    }
    s.loaded = raw.loaded != 0
    s.temp = Int(raw.temp)
    s.vramTemp = Int(raw.vram_temp)
    s.powerMW = Int(raw.power_mw)
    s.instMW = Int(raw.inst_mw)
    s.tgpMW = Int(raw.tgp_mw)
    s.limitMW = Int(raw.limit_mw)
    s.limitReqMW = Int(raw.limit_req_mw)
    s.fanRPM = Int(raw.fan_rpm)
    s.fanCount = Int(raw.fan_count)
    s.fanMax = Int(raw.fan_max)
    let fanLen = min(Int(raw.fan_len), 8)
    s.fans = withUnsafeBytes(of: &raw.fans) { buf in
        (0..<fanLen).map { buf.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Int32>.size, as: Int32.self) }
            .map(Int.init)
    }
    let systemFanLen = min(Int(raw.system_fan_len), 8)
    s.systemFans = withUnsafeBytes(of: &raw.system_fans) { buf in
        let stride = MemoryLayout<ScFan>.stride
        return (0..<systemFanLen).map { i in
            let fan = buf.loadUnaligned(fromByteOffset: i * stride, as: ScFan.self)
            let name = scString(fan.name)
            return SMCFan(index: Int(fan.index), name: name.isEmpty ? "Fan \(fan.index)" : name, rpm: Int(fan.rpm))
        }
    }
    s.fanBoost = Int(raw.fan_boost)
    s.gpcMHz = Int(raw.gpc_mhz)
    s.dramMHz = Int(raw.dram_mhz)
    s.nvdMHz = Int(raw.nvd_mhz)
    s.util = Int(raw.util)
    s.fb = Int(raw.fb)
    s.enc = Int(raw.enc)
    s.dec = Int(raw.dec)
    s.jpg = Int(raw.jpg)
    s.ofa = Int(raw.ofa)
    s.procUtil = Int(raw.proc_util)
    s.procPid = Int(raw.proc_pid)
    let procLen = min(Int(raw.proc_len), 5)
    s.procList = withUnsafeBytes(of: &raw.procs) { buf in
        let stride = MemoryLayout<ScProc>.stride
        return (0..<procLen).map { i in
            let proc = buf.loadUnaligned(fromByteOffset: i * stride, as: ScProc.self)
            return (pid: Int(proc.pid), raw: Int(proc.raw))
        }
    }
    s.vramUsedMB = Int(raw.vram_used_mb)
    s.vramTotalMB = Int(raw.vram_total_mb)
    s.pstate = Int(raw.pstate)
    s.tgpPresent = raw.tgp_present != 0
    s.tgpState = Int(raw.tgp_state)
    s.tgpEnable = Int(raw.tgp_enable)
    s.tgpAC = Int(raw.tgp_ac)
    s.pcieGen = Int(raw.pcie_gen)
    s.pcieWidth = Int(raw.pcie_width)
    s.throttle = Int(raw.throttle)
    s.eccCorr = Int(raw.ecc_corr)
    s.eccUncorr = Int(raw.ecc_uncorr)
    s.bar1Total = Int(raw.bar1_total)
    s.bar1Free = Int(raw.bar1_free)
    let vbios = scString(raw.vbios)
    s.vbios = raw.has_vbios != 0 && !vbios.isEmpty ? vbios : nil
    s.state = scString(raw.state)
    s.live = Int(raw.live)
    s.poll = Int(raw.poll)
    s.layout = Int(raw.layout)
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
    private let cudaMenuWidth: CGFloat = 260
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
        /* Start watching for silently denied camera/microphone requests early, so it does not depend on
           the rest of launch finishing. */
        TCCPermissionWatcher.shared.start()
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
        /* The CUDA row mirrors System Information; the probe is slow enough to run off the main thread. */
        CUDAInfo.didChange = { [weak self] in self?.refresh() }
        CUDAInfo.refresh()
        /* The device probe initialises CUDA (~100 ms on the first call); keep it off the main thread. */
        DispatchQueue.global(qos: .utility).async { _ = CUDAInfo.device }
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
        /* Face unlock: watch for the lock screen and scan when it comes up. */
        FaceUnlockController.shared.start()
        /* Smooth scrolling, input source rules and shortcut mapping (Mos / LinguaX features). */
        SmoothScrollEngine.shared.start()
        _ = InputSourceManager.shared
    }

    func applicationWillTerminate(_ notification: Notification) {
        TCCPermissionWatcher.shared.stop()
        TCCPromptController.shared.closeAll()
        SmoothScrollEngine.shared.stop()
        FaceUnlockController.shared.shutdown()
        DesktopWidgetController.shared.close(remember: true)
        NTFSController.shared.restoreAll()
        EnrollWindowController.shared.close()
        /* ONNX Runtime aborts during tear-down (a C++ mutex is destroyed while the dylib unloads) once the
         * face engine is loaded. Leave before the C++ static destructors run. Check hasLoaded, not
         * isReady: the abort also happens when the engine was asked for but failed to become ready. */
        if FaceEngineBox.hasLoaded { appExit(0) }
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

/// The main menu keeps one CUDA line (the version); everything else the driver can answer lives in
    /// this submenu, so the top-level list stays short.
    private func cudaItem(version: String) -> NSMenuItem {
        let item = row(L("CUDA", "CUDA", "CUDA"), version, chevron: true)
        item.isEnabled = true
        item.submenu = cudaMenu()
        return item
    }

    private func cudaMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let devices = CUDAInfo.devices
        guard !devices.isEmpty else { return m }
        let w = cudaMenuWidth

        if devices.count == 1 {
            addCUDADevice(devices[0], to: m, width: w, header: nil)
        } else {
            /* Multi-GPU layout: one block per device, each introduced by its own header row. Nothing here
             * assumes a single card, so a second GPU only needs testing, not new code. */
            for (i, d) in devices.enumerated() {
                addCUDADevice(d, to: m, width: w, header: "GPU \(i) · \(splitCUDA(d.name).model)")
                if i != devices.count - 1 { m.addItem(.separator()) }
            }
        }
        return m
    }

    /// "NVIDIA GeForce RTX 5080 (NVK GB203-A)" is wider than the submenu, so the backend tag travels
    /// separately instead of being cut off.
    private func splitCUDA(_ name: String) -> (model: String, backend: String) {
        guard let open = name.range(of: " ("), name.hasSuffix(")") else { return (name, "") }
        return (String(name[..<open.lowerBound]),
                String(name[open.upperBound..<name.index(before: name.endIndex)]))
    }

    private func addCUDADevice(_ d: CUDAInfo.Device, to m: NSMenu, width: CGFloat, header: String?) {
        let parts = splitCUDA(d.name)
        m.addItem(cudaNameRow(header ?? parts.model, width: width))
        if !parts.backend.isEmpty {
            m.addItem(row(L("后端", "後端", "Backend"), parts.backend, rowWidth: width))
        }
        m.addItem(row(L("计算能力", "計算能力", "Compute capability"), "\(d.major).\(d.minor)", rowWidth: width))
        m.addItem(row(L("SM 数", "SM 數", "SMs"), "\(d.sm)", rowWidth: width))
        m.addItem(row(L("CUDA 核心", "CUDA 核心", "CUDA cores"), grouped(d.cores), rowWidth: width))
        m.addItem(row(L("显存总量", "顯存總量", "Memory"), "\(grouped(d.totalMiB)) MiB", rowWidth: width))
        m.addItem(row(L("每块线程", "每區塊執行緒", "Threads/block"), grouped(d.maxThreadsPerBlock), rowWidth: width))
        m.addItem(row(L("Warp", "Warp", "Warp"), "\(d.warpSize)", rowWidth: width))
        m.addItem(row(L("共享内存", "共享記憶體", "Shared memory"), "\(d.sharedMemPerBlock / 1024) KiB", rowWidth: width))
        m.addItem(row(L("ECC", "ECC", "ECC"), d.ecc ? L("开启", "開啟", "on") : L("关闭", "關閉", "off"), rowWidth: width))
    }

    private func cudaNameRow(_ name: String, width: CGFloat) -> NSMenuItem {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: width, height: rowHeight))
        let l = NSTextField(labelWithString: name)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .tertiaryLabelColor
        l.lineBreakMode = .byTruncatingTail
        l.frame = NSRect(x: 14, y: 3, width: width - 28, height: rowHeight - 6)
        v.addSubview(l)
        let item = NSMenuItem()
        item.view = v
        item.isEnabled = false
        return item
    }

    private func grouped(_ value: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: value)) ?? "\(value)"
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
                     detail: String? = nil,
                     chevron: Bool = false,
                     rowWidth: CGFloat? = nil) -> NSMenuItem {
        let width = rowWidth ?? menuWidth, height = rowHeight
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
        let valueRight: CGFloat = width - (chevron ? 30 : 14)
        if chevron, let arrow = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            let iv = NSImageView(frame: NSRect(x: width - 24, y: (height - 12) / 2, width: 12, height: 12))
            iv.image = arrow
            iv.contentTintColor = .tertiaryLabelColor
            iv.imageScaling = .scaleProportionallyUpOrDown
            v.addSubview(iv)
        }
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
            menu.addItem(action(NvidiaSmiTool.isInstalled
                                ? L("卸载 nvidia-smi 命令", "卸載 nvidia-smi 命令", "Uninstall nvidia-smi command")
                                : L("安装 nvidia-smi 命令", "安裝 nvidia-smi 命令", "Install nvidia-smi command"),
                                #selector(toggleNvidiaSmi), symbol: NvidiaSmiTool.isInstalled ? "trash" : "terminal"))
        }

        let cudaVersion = CUDAInfo.current()
        if cudaVersion != nil || CUDAInfo.device != nil {
            let cuda = cudaVersion ?? L("已安装", "已安裝", "installed")
            let extra = CUDAInfo.devices.count > 1 ? "  ·  \(CUDAInfo.devices.count) GPUs" : ""
            menu.addItem(.separator())
            menu.addItem(sectionHeader(L("GPU", "GPU", "GPU")))
            menu.addItem(cudaItem(version: cuda + extra))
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

        /* No "Widget appearance" submenu any more: the card has no tint, and its glass is always Apple's
         * clear glass, so a frosted/clear choice had nothing left to change. */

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

    @objc private func toggleDesktopWidget(_ sender: NSMenuItem) {
        DesktopWidgetController.shared.toggle()
        sender.state = DesktopWidgetController.shared.isShown ? .on : .off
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
    @objc private func toggleNvidiaSmi() {
        let ok = NvidiaSmiTool.isInstalled ? NvidiaSmiTool.uninstall() : NvidiaSmiTool.install()
        if !ok {
            let alert = NSAlert()
            alert.messageText = L("无法更改 nvidia-smi 命令", "無法變更 nvidia-smi 命令", "Could not change the nvidia-smi command")
            alert.informativeText = NvidiaSmiTool.bundledPath == nil
                ? L("App 包里找不到这个命令。", "App 包裡找不到這個命令。", "The command is missing from the app bundle.")
                : L("需要管理员权限，取消则没有改动。", "需要管理員權限，取消則沒有改動。", "Administrator rights are required; nothing changed.")
            alert.runModal()
        }
    }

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
        if let cuda = CUDAInfo.current() { lines.append("CUDA: " + cuda) }
        if let device = CUDAInfo.device {
            lines.append("CUDA compute: \(device.major).\(device.minor), \(device.sm) SMs")
        }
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
