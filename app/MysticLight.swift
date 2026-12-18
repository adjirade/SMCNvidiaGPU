// MysticLight.swift — the keyboard's RGB controller, driven straight from user space.
//
// The 4-zone backlight is not in the EC: it is a separate USB HID device that this machine enumerates as
// "MysticLight MS-1565" (vendor 0x1462, product 0x1601, vendor usage page 0xFF00). No kext is needed — one
// IOHIDManager match and 64-byte feature reports with report ID 2.
//
// Packet layout (reverse engineered by natanalt for the B12V, same MS-1565 controller):
//   packet 1        select the zones the next effect applies to (bits 0..3 = zones left to right)
//   packet 2        effect for the selected zones: animation type, speed, direction, colour keyframes
//   packet 176      load the effects saved in the controller's flash
//   packet 160      save the current effects to flash  ← deliberately never sent (see below)
//
// Windows safety: MSI Center keeps its profile in the controller's flash. This file only writes RAM
// (packets 1 and 2) and can hand the keyboard back with packet 176, so nothing macOS does can survive a
// power cycle or change what MSI Center applies in Windows. There is no call that writes flash.

import Foundation
import IOKit
import IOKit.hid

// ---------------------------------------------------------------- model

enum LightEffect: Int, CaseIterable, Identifiable {
    case off = 0, steady = 1, breath = 2, cycle = 3, wave = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off:    return L("关闭", "關閉", "Off")
        case .steady: return L("常亮", "常亮", "Steady")
        case .breath: return L("呼吸", "呼吸", "Breath")
        case .cycle:  return L("循环", "循環", "Cycle")
        case .wave:   return L("波浪", "波浪", "Wave")
        }
    }
}

struct RGB: Codable, Equatable {
    var r: Double
    var g: Double
    var b: Double

    static let iceBlue = RGB(r: 0.20, g: 0.55, b: 1.00)
}

struct LightZone: Codable, Equatable, Identifiable {
    var id: Int
    var on: Bool
    var color: RGB
}

struct LightConfig: Codable, Equatable {
    var effect: Int = LightEffect.steady.rawValue
    var speed: Double = 6          // seconds per animation cycle (MSI allows 3..12)
    var brightness: Double = 0.85  // 0.15..1; there is no brightness byte, colours are scaled instead
    var zones: [LightZone] = [
        LightZone(id: 0, on: true, color: RGB.iceBlue),
        LightZone(id: 1, on: true, color: RGB.iceBlue),
        LightZone(id: 2, on: true, color: RGB.iceBlue),
        LightZone(id: 3, on: true, color: RGB.iceBlue),
    ]

    static let defaultsKey = "mysticLightConfig"

    static func load() -> LightConfig {
        guard let data = UserDefaults.standard.data(forKey: LightConfig.defaultsKey),
              let cfg = try? JSONDecoder().decode(LightConfig.self, from: data) else { return LightConfig() }
        return cfg
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: LightConfig.defaultsKey)
    }

    var effectValue: LightEffect { LightEffect(rawValue: effect) ?? .steady }
}

enum LightError: LocalizedError {
    case notFound
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return L("找不到 MysticLight MS-1565（VID 1462 / PID 1601）",
                     "找不到 MysticLight MS-1565（VID 1462 / PID 1601）",
                     "MysticLight MS-1565 not found (VID 1462 / PID 1601)")
        case .transport(let s):
            return s
        }
    }
}

// ---------------------------------------------------------------- transport

final class MysticLight {
    static let shared = MysticLight()

    static let vendorID = 0x1462
    static let productID = 0x1601

    private let selectPacket: UInt8 = 0x01
    private let effectPacket: UInt8 = 0x02
    private let loadFlashPacket: UInt8 = 176

    private static let reportID: CFIndex = 2
    private static let reportBytes = 63          // feature report 2 is 63 payload bytes (64 with the ID)

    private var device: IOHIDDevice?

    /// True when the controller is present *and* could be opened.
    var isAvailable: Bool { openDevice() }

    /// Walks IORegistry for the controller instead of going through IOHIDManager: the manager only hands
    /// out its device set once it has been scheduled on a run loop, which a command-line test does not have.
    private func openDevice() -> Bool {
        if device != nil { return true }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) ?? -1
            let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) ?? -1
            guard vid == Self.vendorID, pid == Self.productID else { continue }
            if IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
                device = dev
                return true
            }
        }
        return false
    }

    /// Every HID device the registry knows, for --lighting-scan when the controller is missing.
    static func registryList() -> [String] {
        var lines: [String] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS else {
            return ["IOHIDDevice enumeration failed"]
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int) ?? -1
            let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int) ?? -1
            let usage = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? -1
            let product = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "?"
            lines.append(String(format: "%04X:%04X usage 0x%04X  %@", vid, pid, usage, product))
        }
        return lines
    }

    /// One feature report. The buffer carries the payload only; macOS passes the report ID separately.
    ///
    /// Every packet is followed by a short pause and a read of feature report 1. That read is the controller's
    /// acknowledgement: without it the next packet is sometimes applied to the previously selected zone,
    /// which is exactly the "zones sometimes light up wrong" symptom.
    @discardableResult
    private func send(_ body: [UInt8]) -> Bool {
        guard openDevice(), let dev = device else { return false }
        var bytes = Array(body.prefix(Self.reportBytes))
        bytes += [UInt8](repeating: 0, count: max(0, Self.reportBytes - bytes.count))
        var status = bytes.withUnsafeBufferPointer { buf in
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, Self.reportID,
                                 buf.baseAddress!, CFIndex(buf.count))
        }
        if status != kIOReturnSuccess {
            /* A few vendor stacks expect the report ID inside the buffer as well; try that before failing. */
            let withID: [UInt8] = [UInt8(Self.reportID)] + bytes
            status = withID.withUnsafeBufferPointer { buf in
                IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 0,
                                     buf.baseAddress!, CFIndex(buf.count))
            }
        }
        guard status == kIOReturnSuccess else { return false }
        usleep(6_000)
        _ = readbackHex()
        usleep(3_000)
        return true
    }

    /// Reads feature report 1 back — the controller echoes the head of the last accepted packet, which makes
    /// a silent rejection visible in the log.
    func readbackHex() -> String? {
        guard openDevice(), let dev = device else { return nil }
        var buf = [UInt8](repeating: 0, count: Self.reportBytes)
        var length = CFIndex(buf.count)
        let status = buf.withUnsafeMutableBufferPointer { p in
            IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 1, p.baseAddress!, &length)
        }
        guard status == kIOReturnSuccess, length > 0 else { return nil }
        return buf.prefix(Int(length)).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // ---- packets

    private func select(_ mask: Int) -> Bool {
        send([selectPacket, UInt8(mask & 0x0F)])
    }

    private func byte(_ v: Double) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }

    /// Scales a zone colour by the master brightness.
    private func scaled(_ c: RGB, _ brightness: Double) -> (UInt8, UInt8, UInt8) {
        (byte(c.r * brightness), byte(c.g * brightness), byte(c.b * brightness))
    }

    /// Builds packet 2 for one zone: effect type, speed, direction and up to ten colour keyframes at +9.
    private func effectBody(_ effect: LightEffect, zone: LightZone, cfg: LightConfig) -> [UInt8] {
        var body = [UInt8](repeating: 0, count: Self.reportBytes)
        body[0] = effectPacket
        body[1] = UInt8(effect.rawValue)
        let speed = UInt16(max(100, min(3600, cfg.speed * 100)))
        body[2] = UInt8(speed & 0xFF)          // little endian
        body[3] = UInt8(speed >> 8)
        body[4] = 0
        body[5] = 0
        body[6] = 15
        body[7] = 1
        body[8] = 1                            // wave direction: left to right
        if effect == .off { return body }

        var frames: [(UInt8, (UInt8, UInt8, UInt8))] = []
        switch effect {
        case .off:
            break
        case .steady:
            /* Mystic Light always sends two frames for a steady colour: the second pins the end of the
             * cycle, so the MCU does not interpolate towards whatever was there before. */
            let colour = scaled(zone.color, cfg.brightness)
            frames = [(0, colour), (100, colour)]
        case .breath:
            let colour = scaled(zone.color, cfg.brightness)
            let dim = scaled(RGB(r: zone.color.r * 0.12, g: zone.color.g * 0.12, b: zone.color.b * 0.12),
                             cfg.brightness)
            frames = [(0, colour), (100, dim)]
        case .cycle:
            /* A hue walk that returns to its start, so the cycle does not jump at the wrap. */
            frames = [0, 25, 50, 75, 100].map { t in
                (UInt8(t), scaled(hue(Double(t) / 100.0, sat: 0.9, val: 1.0), cfg.brightness))
            }
        case .wave:
            frames = [(0, scaled(zone.color, cfg.brightness)),
                      (50, scaled(RGB(r: zone.color.b, g: zone.color.r, b: zone.color.g), cfg.brightness)),
                      (100, scaled(zone.color, cfg.brightness))]
        }
        for (i, frame) in frames.prefix(10).enumerated() {
            let at = 9 + i * 4
            guard at + 3 < body.count else { break }
            body[at] = frame.0
            body[at + 1] = frame.1.0
            body[at + 2] = frame.1.1
            body[at + 3] = frame.1.2
        }
        return body
    }

    private func hue(_ h: Double, sat: Double, val: Double) -> RGB {
        let i = Int(h * 6)
        let f = h * 6 - Double(i)
        let p = val * (1 - sat)
        let q = val * (1 - f * sat)
        let t = val * (1 - (1 - f) * sat)
        switch i % 6 {
        case 0: return RGB(r: val, g: t, b: p)
        case 1: return RGB(r: q, g: val, b: p)
        case 2: return RGB(r: p, g: val, b: t)
        case 3: return RGB(r: p, g: q, b: val)
        case 4: return RGB(r: t, g: p, b: val)
        default: return RGB(r: val, g: p, b: q)
        }
    }

    // ---- public

    /// Applies the whole config: one packet pair per zone that is on, one "off" pair per zone that is not.
    @discardableResult
    func apply(_ cfg: LightConfig) -> Result<String, LightError> {
        guard openDevice() else { return .failure(.notFound) }
        let effect = cfg.effectValue
        let zones = Array(cfg.zones.prefix(4))

        /* One colour on every zone is what a single Mystic Light preset does: select all four and send one
         * effect packet, instead of four select/effect pairs that each depend on the previous handshake. */
        let allOn = zones.allSatisfy(\.on)
        let sameColour = Set(zones.map { "\($0.color.r),\($0.color.g),\($0.color.b)" }).count == 1
        if allOn && sameColour, effect != .off {
            guard select(0x0F) else {
                return .failure(.transport(L("控制器拒绝选择全部灯区", "控制器拒絕選擇全部燈區",
                                             "The controller rejected selecting all zones")))
            }
            guard send(effectBody(effect, zone: zones[0], cfg: cfg)) else {
                return .failure(.transport(L("控制器拒绝应用灯效", "控制器拒絕套用燈效",
                                             "The controller rejected the effect")))
            }
            return .success(L("已应用 4/4 灯区 · \(effect.title) · \(Int(cfg.brightness * 100))%",
                              "已套用 4/4 燈區 · \(effect.title) · \(Int(cfg.brightness * 100))%",
                              "Applied 4/4 zones · \(effect.title) · \(Int(cfg.brightness * 100))%"))
        }

        for zone in zones {
            guard select(1 << zone.id) else {
                return .failure(.transport(L("控制器拒绝选择灯区 \(zone.id + 1)",
                                             "控制器拒絕選擇燈區 \(zone.id + 1)",
                                             "The controller rejected zone \(zone.id + 1)")))
            }
            let body = effectBody(zone.on ? effect : .off, zone: zone, cfg: cfg)
            guard send(body) else {
                return .failure(.transport(L("控制器拒绝应用灯效", "控制器拒絕套用燈效",
                                             "The controller rejected the effect")))
            }
        }
        guard select(0x0F) else { return .failure(.transport("zone restore failed")) }
        let on = cfg.zones.filter(\.on).count
        let text = L("已应用 \(on)/4 灯区 · \(effect.title) · \(Int(cfg.brightness * 100))%",
                     "已套用 \(on)/4 燈區 · \(effect.title) · \(Int(cfg.brightness * 100))%",
                     "Applied \(on)/4 zones · \(effect.title) · \(Int(cfg.brightness * 100))%")
        return .success(text)
    }

    /// Hands the keyboard back to whatever MSI Center saved in flash (and what Windows loads at boot).
    @discardableResult
    func restoreFromFlash() -> Bool {
        guard send([loadFlashPacket]) else { return false }
        _ = select(0x0F)
        return true
    }

    func close() {
        if let dev = device { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }
        device = nil
    }
}
