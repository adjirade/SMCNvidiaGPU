// InputCore.swift — Mos-style smooth scrolling and LinguaX-style input source rules, shortcut mapping
// and mouse battery. The math and matching live in Rust (syscore/inputcore.rs); this file holds the
// event taps, the input source switching and the stored settings.

import AppKit
import ApplicationServices
import Carbon
import IOKit
import Combine

// ---------------------------------------------------------------- smooth scroll settings

final class SmoothScrollSettings: ObservableObject {
    static let shared = SmoothScrollSettings()

    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "scrollEnabled") } }
    @Published var smoothVertical: Bool { didSet { defaults.set(smoothVertical, forKey: "scrollSmoothV") } }
    @Published var smoothHorizontal: Bool { didSet { defaults.set(smoothHorizontal, forKey: "scrollSmoothH") } }
    @Published var smoothTrackpad: Bool { didSet { defaults.set(smoothTrackpad, forKey: "scrollTrackpad") } }
    @Published var reverseVertical: Bool { didSet { defaults.set(reverseVertical, forKey: "scrollReverseV") } }
    @Published var reverseHorizontal: Bool { didSet { defaults.set(reverseHorizontal, forKey: "scrollReverseH") } }
    /// Mos allowlist mode: smooth only the listed apps instead of every app except the list.
    @Published var allowlistMode: Bool { didSet { defaults.set(allowlistMode, forKey: "scrollAllowlist") } }
    /// Mos-style hold hotkeys: Option = accelerate, Shift = invert smoothing, Command = bypass.
    @Published var hotkeysEnabled: Bool { didSet { defaults.set(hotkeysEnabled, forKey: "scrollHotkeys") } }
    @Published var boostFactor: Double { didSet { defaults.set(boostFactor, forKey: "scrollBoost") } }
    @Published var minStep: Double { didSet { defaults.set(minStep, forKey: "scrollMinStep") } }
    @Published var gain: Double { didSet { defaults.set(gain, forKey: "scrollGain") } }
    @Published var duration: Double { didSet { defaults.set(duration, forKey: "scrollDuration") } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "scrollSpeed") } }
    @Published var smoothness: Double { didSet { defaults.set(smoothness, forKey: "scrollSmoothness") } }
    /// Bundle ids where smooth scrolling is left off (LinguaX-style passthrough).
    @Published var bypass: [String] { didSet { defaults.set(bypass, forKey: "scrollBypass") } }

    private let defaults = UserDefaults.standard

    private init() {
        let d = UserDefaults.standard
        func number(_ key: String, _ fallback: Double) -> Double {
            (d.object(forKey: key) as? NSNumber)?.doubleValue ?? fallback
        }
        enabled = (d.object(forKey: "scrollEnabled") as? Bool) ?? true
        smoothVertical = (d.object(forKey: "scrollSmoothV") as? Bool) ?? true
        smoothHorizontal = (d.object(forKey: "scrollSmoothH") as? Bool) ?? true
        smoothTrackpad = (d.object(forKey: "scrollTrackpad") as? Bool) ?? false
        reverseVertical = d.bool(forKey: "scrollReverseV")
        reverseHorizontal = d.bool(forKey: "scrollReverseH")
        allowlistMode = d.bool(forKey: "scrollAllowlist")
        hotkeysEnabled = (d.object(forKey: "scrollHotkeys") as? Bool) ?? true
        boostFactor = number("scrollBoost", 2.5)
        /* Mos-like defaults: a small gain, a short glide and a light tail. */
        minStep = number("scrollMinStep", 1.0)
        gain = number("scrollGain", 1.0)
        duration = number("scrollDuration", 220)
        speed = number("scrollSpeed", 1.0)
        smoothness = number("scrollSmoothness", 0.35)
        bypass = (d.stringArray(forKey: "scrollBypass")) ?? []
    }

    func reset() {
        minStep = 1.0
        gain = 1.0
        duration = 220
        speed = 1.0
        smoothness = 0.35
    }

    /// Whether smoothing applies in this app (bypass list or allowlist mode).
    func applies(to bundle: String) -> Bool {
        let listed = bypass.contains(bundle)
        return allowlistMode ? listed : !listed
    }

    func config() -> ScScrollConfig {
        var cfg = ScScrollConfig()
        sc_scroll_default(&cfg)
        cfg.enabled = enabled ? 1 : 0
        cfg.reverse_vertical = reverseVertical ? 1 : 0
        cfg.reverse_horizontal = reverseHorizontal ? 1 : 0
        cfg.min_step = minStep
        cfg.gain = gain
        cfg.duration_ms = duration
        cfg.speed = speed
        cfg.smoothness = smoothness
        return cfg
    }

}

/// True when this process may tap the keyboard and mouse events (Accessibility).
enum InputPermission {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func request() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// ---------------------------------------------------------------- smooth scroll engine

final class SmoothScrollEngine {
    static let shared = SmoothScrollEngine()
    static let magic: Int64 = 0x5343_4D31

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: DispatchSourceTimer?
    private var permissionTimer: DispatchSourceTimer?
    private var rawY: Double = 0
    private var rawX: Double = 0
    private var residualY: Double = 0
    private var residualX: Double = 0
    /// True while Shift-invert is smoothing even though the global smoothing switch is off.
    private var invertGlide = false
    private var lastTick = Date()
    private var started = false
    private var lastTrusted = false
    /// Counters for --scroll-test: raw wheel events taken over and smoothed events sent.
    var consumedScrollEvents = 0
    var emittedScrollEvents = 0
    var consumedKeyEvents = 0
    /// Mouse buttons whose mouse-down was consumed by a macro; their mouse-up is also swallowed.
    private var consumedButtons = Set<Int>()

    func start() {
        started = true
        restart()
        /* Accessibility can be granted while the app is already running: poll for it and turn the tap on
         * without a restart. A tap that failed or that the system disabled is also recreated here. */
        if permissionTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.checkPermission() }
            t.resume()
            permissionTimer = t
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.checkPermission() }
        }
    }

    func checkPermission() {
        let trusted = AXIsProcessTrusted()
        if trusted != lastTrusted || (started && trusted && tap == nil) {
            lastTrusted = trusted
            restart()
        }
    }

    var tapActive: Bool { tap != nil }

    func restart() {
        stopTap()
        sc_scroll_reset()
        rawY = 0
        rawX = 0
        residualY = 0
        residualX = 0
        invertGlide = false
        consumedButtons.removeAll()
        lastTick = Date()
        guard started else { return }
        lastTrusted = AXIsProcessTrusted()
        guard lastTrusted else { return }
        var mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue) | (1 << CGEventType.keyDown.rawValue)
        mask |= (1 << CGEventType.leftMouseDown.rawValue)
        mask |= (1 << CGEventType.rightMouseDown.rawValue)
        mask |= (1 << CGEventType.otherMouseDown.rawValue)
        mask |= (1 << CGEventType.leftMouseUp.rawValue)
        mask |= (1 << CGEventType.rightMouseUp.rawValue)
        mask |= (1 << CGEventType.otherMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: CGEventMask(mask),
                                          callback: scrollTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        startTimer()
    }

    /// Make sure the tap exists (recording and macros need it even when smoothing is off).
    func ensureTap() {
        if started && tap == nil && AXIsProcessTrusted() {
            restart()
        }
    }

    private func stopTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    func stop() {
        started = false
        stopTap()
        permissionTimer?.cancel()
        permissionTimer = nil
        timer?.cancel()
        timer = nil
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if MouseMacroMap.trace { print("mouse-trace: handle type=\(type.rawValue)"); fflush(nil) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MouseLog.write("main tap disabled type=\(type.rawValue), re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == SmoothScrollEngine.magic {
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags.rawValue
            if MouseMacroMap.shared.recording {
                MouseLog.write("keyDown while recording keyCode=\(keyCode) flags=\(flags)")
                /* Some mice map their extra buttons to keyboard keys. Record that key as the trigger too. */
                if keyCode == 53 {
                    MouseMacroMap.shared.stopRecording()
                    return Unmanaged.passUnretained(event)
                }
                let modifierKeys: Set<Int> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
                if !modifierKeys.contains(keyCode) {
                    MouseMacroMap.shared.captureKey(keyCode: keyCode, flags: flags)
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
            /* While recording a key in the panel the event must reach the local monitor, so never consume it. */
            if ShortcutMap.shared.recording { return Unmanaged.passUnretained(event) }
            let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            if ShortcutMap.shared.perform(keyCode: keyCode, flags: flags, bundle: bundle) {
                consumedKeyEvents += 1
                return nil
            }
            if MouseMacroMap.shared.performKey(keyCode: keyCode, flags: flags, bundle: bundle) {
                consumedKeyEvents += 1
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if MouseMacroMap.trace {
                print("mouse-trace: mouseDown button=\(button) flags=\(event.flags.rawValue) recording=\(MouseMacroMap.shared.recording) macros=\(MouseMacroMap.shared.macros.count) trusted=\(AXIsProcessTrusted())")
                fflush(nil)
            }
            if MouseMacroMap.shared.recording {
                MouseLog.write("main tap mouseDown button=\(button) flags=\(event.flags.rawValue)")
            }
            if MouseMacroMap.shared.recording {
                if MouseMacroMap.trace { print("mouse-trace: capturing"); fflush(nil) }
                MouseMacroMap.shared.capture(button: button, flags: event.flags.rawValue)
                return Unmanaged.passUnretained(event)
            }
            let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            if MouseMacroMap.shared.perform(button: button, flags: event.flags.rawValue, bundle: bundle) {
                consumedButtons.insert(button)
                if MouseMacroMap.trace { print("mouse-trace: macro performed button=\(button) flags=\(event.flags.rawValue)"); fflush(nil) }
                return nil
            }
            if MouseMacroMap.trace { print("mouse-trace: macro not matched button=\(button) flags=\(event.flags.rawValue) macros=\(MouseMacroMap.shared.macros.count)"); fflush(nil) }
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp {
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if consumedButtons.remove(button) != nil { return nil }
            return Unmanaged.passUnretained(event)
        }
        if type == .scrollWheel {
            let settings = SmoothScrollSettings.shared
            let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            if !settings.applies(to: bundle) { return Unmanaged.passUnretained(event) }
            /* Mos hold hotkeys: Command bypasses, Shift inverts smoothing, Option accelerates. */
            var effectiveEnabled = settings.enabled
            var boost = 1.0
            if settings.hotkeysEnabled {
                let flags = event.flags
                if flags.contains(.maskCommand) { return Unmanaged.passUnretained(event) }
                if flags.contains(.maskShift) {
                    effectiveEnabled = !settings.enabled
                    if !settings.enabled { invertGlide = true }
                }
                if flags.contains(.maskAlternate) { boost = max(1.0, settings.boostFactor) }
            }
            let precise = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            if precise && !settings.smoothTrackpad { return Unmanaged.passUnretained(event) }
            /* Pixels per notch: precise devices already report pixels; a wheel notch is about 10 lines. */
            var dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            var dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            if !precise {
                let lines = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
                let hlines = event.getDoubleValueField(.scrollWheelEventDeltaAxis2)
                let step = max(1.0, settings.minStep) * 10.0
                dy = lines * step
                dx = hlines * step
            }
            if dx == 0 && dy == 0 { return Unmanaged.passUnretained(event) }
            /* Outside smoothing, or an axis with smoothing off, let the original event through. */
            if !effectiveEnabled { return Unmanaged.passUnretained(event) }
            if (dy != 0 && !settings.smoothVertical) || (dx != 0 && !settings.smoothHorizontal) {
                return Unmanaged.passUnretained(event)
            }
            rawY += dy * boost
            rawX += dx * boost
            consumedScrollEvents += 1
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func tick() {
        let now = Date()
        let dt = max(1.0, min(100.0, now.timeIntervalSince(lastTick) * 1000.0))
        lastTick = now
        var cfg = SmoothScrollSettings.shared.config()
        /* Shift-invert must keep the Rust smoother enabled while its glide drains, even when the
         * global switch is off (config() would report enabled = 0). */
        if invertGlide { cfg.enabled = 1 }
        let outY = withUnsafePointer(to: cfg) { sc_scroll_step($0, rawY, 0, dt) }
        let outX = withUnsafePointer(to: cfg) { sc_scroll_step($0, rawX, 1, dt) }
        let hadRaw = rawY != 0 || rawX != 0
        rawY = 0
        rawX = 0
        if invertGlide && !hadRaw && outY == 0 && outX == 0 { invertGlide = false }
        /* CGEvent carries whole pixels. Keep the fraction between ticks so small steps add up instead of
         * being cut to zero (which made slow scrolling lose distance). */
        residualY += outY
        residualX += outX
        let emitY = residualY.rounded(.towardZero)
        let emitX = residualX.rounded(.towardZero)
        residualY -= emitY
        residualX -= emitX
        guard emitY != 0 || emitX != 0 else { return }
        guard let src = CGEventSource(stateID: .privateState) else { return }
        /* Post one event per moving axis so a diagonal scroll never loses its horizontal part. A zero
         * second axis made some apps treat the event as a horizontal swipe, so keep each event one-axis. */
        if emitY != 0 {
            if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1,
                                wheel1: Int32(emitY), wheel2: 0, wheel3: 0) {
                ev.setIntegerValueField(.eventSourceUserData, value: SmoothScrollEngine.magic)
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.post(tap: .cghidEventTap)
                emittedScrollEvents += 1
            }
        }
        if emitX != 0 {
            if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                                wheel1: 0, wheel2: Int32(emitX), wheel3: 0) {
                ev.setIntegerValueField(.eventSourceUserData, value: SmoothScrollEngine.magic)
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.post(tap: .cghidEventTap)
                emittedScrollEvents += 1
            }
        }
    }
}

private let scrollTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let engine = Unmanaged<SmoothScrollEngine>.fromOpaque(userInfo).takeUnretainedValue()
    return engine.handle(type: type, event: event) ?? Unmanaged.passUnretained(event)
}

// ---------------------------------------------------------------- input sources

struct InputSourceItem: Identifiable, Hashable {
    let id: String
    let name: String
}

final class InputSourceManager: ObservableObject {
    static let shared = InputSourceManager()

    @Published var sources: [InputSourceItem] = []
    @Published private(set) var currentID = ""
    @Published var defaultID: String { didSet { UserDefaults.standard.set(defaultID, forKey: "inputDefaultSource") } }
    @Published var useDefault: Bool { didSet { UserDefaults.standard.set(useDefault, forKey: "inputUseDefault") } }
    @Published var rules: [InputRule] { didSet { saveRules(); apply() } }

    private var observer: NSObjectProtocol?
    private var changeObserver: NSObjectProtocol?
    private var domainTimer: Timer?
    private var lastContextKey = ""
    private let contextQueue = DispatchQueue(label: "input.context", qos: .utility)
    /* TIS input-source state machine (main thread only). */
    private var selectGeneration = 0
    private var pendingSource: TISInputSource?

    private init() {
        let d = UserDefaults.standard
        defaultID = d.string(forKey: "inputDefaultSource") ?? ""
        useDefault = (d.object(forKey: "inputUseDefault") as? Bool) ?? false
        rules = Self.loadRules()
        refresh()
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.contextChanged(force: true) }
        changeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleSelectedInputSourcesChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in self?.refreshCurrent() }
        /* Browser tab changes do not trigger an app activation: poll the active domain while a browser is in
         * front so a domain rule follows the website (LinguaX behaviour). */
        let timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.contextChanged(force: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        domainTimer = timer
    }

    /// Re-evaluate the active app and (for browsers) the active website domain. The Accessibility
    /// query runs on contextQueue; the input switch is requested on the main thread and never blocks it
    /// (all TIS calls stay on the main thread).
    func contextChanged(force: Bool) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let bundle = app.bundleIdentifier ?? ""
        let pid = app.processIdentifier
        contextQueue.async { [weak self] in
            let domain = BrowserDomain.domain(pid: pid, bundle: bundle)
            DispatchQueue.main.async {
                guard let self else { return }
                let key = bundle + "|" + domain
                if !force && key == self.lastContextKey { return }
                self.lastContextKey = key
                self.applyContext(bundle: bundle, domain: domain)
            }
        }
    }

    private func applyContext(bundle: String, domain: String) {
        if let hit = match(bundle: bundle, domain: domain) {
            switchTo(hit)
            return
        }
        if useDefault, !defaultID.isEmpty { switchTo(defaultID) }
    }

    private func switchTo(_ id: String) {
        if currentSourceID() == id { publishCurrent(id); return }
        requestSelect(id)
    }

    func refresh() {
        var list: [InputSourceItem] = []
        if let raw = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] {
            for src in raw {
                let id = property(src, kTISPropertyInputSourceID)
                let name = property(src, kTISPropertyLocalizedName)
                guard !id.isEmpty else { continue }
                let category = property(src, kTISPropertyInputSourceCategory)
                guard category == (kTISCategoryKeyboardInputSource as String) else { continue }
                if !list.contains(where: { $0.id == id }) {
                    list.append(InputSourceItem(id: id, name: name.isEmpty ? id : name))
                }
            }
        }
        sources = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        refreshCurrent()
    }

    private func refreshCurrent() {
        let id = currentSourceID()
        if !id.isEmpty { currentID = id }
    }

    /// The id of the input source the system reports right now.
    func currentSourceID() -> String {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return property(src, kTISPropertyInputSourceID)
    }

    private func invalidateSelectedInputSourceState() {
        typealias InvalidateFn = @convention(c) () -> Void
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_InvalidateAllSelectedInputSourceState") {
            let fn = unsafeBitCast(sym, to: InvalidateFn.self)
            fn()
        }
    }

    private func property(_ src: TISInputSource, _ key: CFString!) -> String {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return "" }
        let value = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
        return value as String
    }

    private func publishCurrent(_ id: String) {
        if Thread.isMainThread {
            if currentID != id { currentID = id }
        } else {
            DispatchQueue.main.async { [weak self] in
                if self?.currentID != id { self?.currentID = id }
            }
        }
    }

    /// Every TIS call must run on the main thread. This helper finds the source object on main.
    private func findSource(_ id: String) -> TISInputSource? {
        if let raw = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] {
            if let hit = raw.first(where: { property($0, kTISPropertyInputSourceID) == id }) { return hit }
        }
        if let raw = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] {
            if let found = raw.first(where: { property($0, kTISPropertyInputSourceID) == id }) {
                TISEnableInputSource(found)
                return found
            }
        }
        return nil
    }

    /// Non-blocking input switch, safe to call from any thread. All TIS work and waits happen on the
    /// main thread without sleeping it: the focused-app request is checked on a short timer and the
    /// public TISSelectInputSource fallback is tried only if needed.
    func requestSelect(_ id: String) {
        guard !id.isEmpty else { return }
        if Thread.isMainThread {
            beginSelect(id)
        } else {
            DispatchQueue.main.async { [weak self] in self?.beginSelect(id) }
        }
    }

    private func beginSelect(_ id: String) {
        guard Thread.isMainThread else { requestSelect(id); return }
        selectGeneration &+= 1
        let gen = selectGeneration
        if currentSourceID() == id {
            pendingSource = nil
            publishCurrent(id)
            return
        }
        guard let src = findSource(id) else { pendingSource = nil; return }
        pendingSource = src
        TISEnableInputSource(src)
        invalidateSelectedInputSourceState()
        /* Route 1: ask the process that owns keyboard focus to select the source (the Input menu route). */
        _ = selectInFocusedApp(src)
        waitForSelection(id: id, generation: gen, focusTries: 0, fallbackTries: 0)
    }

    private func waitForSelection(id: String, generation: Int, focusTries: Int, fallbackTries: Int) {
        let delay: TimeInterval = focusTries < 4 ? 0.025 : 0.04
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.selectGeneration else { return }
            if self.currentSourceID() == id {
                self.pendingSource = nil
                self.publishCurrent(id)
                return
            }
            self.invalidateSelectedInputSourceState()
            if focusTries < 4 {
                self.waitForSelection(id: id, generation: generation, focusTries: focusTries + 1, fallbackTries: fallbackTries)
                return
            }
            if fallbackTries < 2, let src = self.pendingSource {
                /* Route 2: public TIS selection, retried once if the focus change is slow. */
                _ = TISSelectInputSource(src)
                self.waitForSelection(id: id, generation: generation, focusTries: focusTries, fallbackTries: fallbackTries + 1)
                return
            }
            self.pendingSource = nil
        }
    }

    /// Blocking switch for the command-line tests only. Runtime paths use requestSelect().
    /// Always runs on the main thread; a background caller is forwarded to the main thread safely.
    @discardableResult
    func select(_ id: String) -> OSStatus {
        guard !id.isEmpty else { return -1 }
        guard Thread.isMainThread else {
            requestSelect(id)
            return -1
        }
        selectGeneration &+= 1
        if currentSourceID() == id {
            pendingSource = nil
            publishCurrent(id)
            return noErr
        }
        guard let src = findSource(id) else { return -2 }
        pendingSource = src
        TISEnableInputSource(src)
        invalidateSelectedInputSourceState()
        _ = selectInFocusedApp(src)
        var now = currentSourceID()
        for _ in 0..<4 where now != id {
            usleep(25_000)
            invalidateSelectedInputSourceState()
            now = currentSourceID()
        }
        var attempts = 0
        while now != id && attempts < 2 {
            _ = TISSelectInputSource(src)
            invalidateSelectedInputSourceState()
            usleep(40_000)
            now = currentSourceID()
            attempts += 1
        }
        pendingSource = nil
        if now == id {
            publishCurrent(id)
            return noErr
        }
        return -1
    }

    func nextSourceID() -> String? {
        guard sources.count > 1 else { return nil }
        let current = currentSourceID()
        let index = sources.firstIndex { $0.id == current } ?? -1
        return sources[(index + 1) % sources.count].id
    }

    func apply() {
        contextChanged(force: true)
    }

    func match(bundle: String, domain: String) -> String? {
        let text = rulesText()
        guard let cText = text.cString(using: .utf8) else { return nil }
        let cBundle = bundle.cString(using: .utf8)
        let cDomain = domain.cString(using: .utf8)
        var out = [CChar](repeating: 0, count: 256)
        let hit = cText.withUnsafeBufferPointer { rulesPtr in
            cBundle!.withUnsafeBufferPointer { bPtr in
                cDomain!.withUnsafeBufferPointer { dPtr in
                    sc_input_rule_match(rulesPtr.baseAddress, bPtr.baseAddress, dPtr.baseAddress, &out, Int32(out.count))
                }
            }
        }
        guard hit == 1 else { return nil }
        return String(cString: out)
    }

    private func rulesText() -> String {
        rules.map { "\($0.bundle)|\($0.domain)|\($0.source)" }.joined(separator: "\n")
    }

    private static func loadRules() -> [InputRule] {
        guard let data = UserDefaults.standard.data(forKey: "inputRules"),
              let rules = try? JSONDecoder().decode([InputRule].self, from: data) else { return [] }
        return rules
    }

    private func saveRules() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: "inputRules")
        }
    }
}

struct InputRule: Codable, Identifiable, Hashable {
    var id = UUID()
    var bundle: String = ""
    var domain: String = ""
    var source: String
}

/// Reads the active page URL from a browser window with the Accessibility API (no Automation prompt).
/// Safari, Chrome, Edge, Brave, Opera, Vivaldi, Arc and similar browsers expose AXURL on the web area.
enum BrowserDomain {
    static let browserBundles: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser", "com.kagi.kagimacOS", "org.mozilla.firefox"
    ]

    static func domain(pid: pid_t, bundle: String) -> String {
        guard browserBundles.contains(bundle) else { return "" }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.24)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let root = value else { return "" }
        let element = unsafeBitCast(root, to: AXUIElement.self)
        if let url = findURL(element, depth: 0) { return host(url) }
        return ""
    }

    private static func findURL(_ element: AXUIElement, depth: Int) -> String? {
        if depth > 8 { return nil }
        for attribute in ["AXURL", "AXDocument"] {
            var urlValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &urlValue) == .success,
               let text = urlString(urlValue), text.hasPrefix("http") {
                return text
            }
        }
        var childrenValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
           let childrenValue {
            let array = unsafeBitCast(childrenValue, to: CFArray.self)
            let count = min(CFArrayGetCount(array), 12)
            for index in 0..<count {
                if let raw = CFArrayGetValueAtIndex(array, index) {
                    let child = unsafeBitCast(raw, to: AXUIElement.self)
                    if let hit = findURL(child, depth: depth + 1) { return hit }
                }
            }
        }
        return nil
    }

    private static func urlString(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let url = value as? URL { return url.absoluteString }
        if let text = value as? String { return text }
        return nil
    }

    static func host(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), let host = url.host {
            return host.lowercased().replacingOccurrences(of: "www.", with: "", options: .anchored)
        }
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        return text.lowercased().replacingOccurrences(of: "www.", with: "", options: .anchored)
    }
}

// ---------------------------------------------------------------- shortcut mapping

struct KeyMapping: Codable, Identifiable, Hashable {
    var id = UUID()
    var keyCode: Int
    var flags: UInt64
    var bundle: String = ""
    var domain: String = ""
    var action: String
}

final class ShortcutMap: ObservableObject {
    static let shared = ShortcutMap()

    @Published var maps: [KeyMapping] { didSet { save() } }
    /// The input tab sets this while it waits for a key press to record.
    @Published var recording = false

    private init() {
        maps = Self.load()
    }

    private static func load() -> [KeyMapping] {
        guard let data = UserDefaults.standard.data(forKey: "inputShortcuts"),
              let maps = try? JSONDecoder().decode([KeyMapping].self, from: data) else { return [] }
        return maps
    }

    private func save() {
        if let data = try? JSONEncoder().encode(maps) {
            UserDefaults.standard.set(data, forKey: "inputShortcuts")
        }
    }

    private func mapsText() -> String {
        maps.map { "\($0.keyCode)|\($0.flags)|\($0.bundle)|\($0.domain)|\($0.action)" }.joined(separator: "\n")
    }

    /// Returns true when a shortcut matched and ran.
    func perform(keyCode: Int, flags: UInt64, bundle: String) -> Bool {
        let allowed: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        let masked = flags & allowed.rawValue
        let text = mapsText()
        guard let cText = text.cString(using: .utf8) else { return false }
        let cBundle = bundle.cString(using: .utf8)
        let cDomain = "".cString(using: .utf8)
        var out = [CChar](repeating: 0, count: 256)
        let hit = cText.withUnsafeBufferPointer { rulesPtr in
            cBundle!.withUnsafeBufferPointer { bPtr in
                cDomain!.withUnsafeBufferPointer { dPtr in
                    sc_shortcut_match(rulesPtr.baseAddress, Int32(keyCode), masked, bPtr.baseAddress, dPtr.baseAddress,
                                      &out, Int32(out.count))
                }
            }
        }
        guard hit == 1 else { return false }
        let action = String(cString: out)
        /* Never block the event tap with an action (input switching waits on the system); run it next turn. */
        DispatchQueue.main.async { ActionRunner.run(action) }
        return true
    }
}

// ---------------------------------------------------------------- action library

/// Builds and runs the actions shared by keyboard shortcuts and mouse macros. Parameterised actions keep
/// their payload base64-encoded so a `|` in a URL, text or script cannot break the Rust map format.
enum ActionCodec {
    static func encode(_ tag: String, _ payload: String) -> String {
        tag + ":" + Data(payload.utf8).base64EncodedString()
    }
    static func decode(_ action: String, tag: String) -> String? {
        let prefix = tag + ":"
        guard action.hasPrefix(prefix) else { return nil }
        let b64 = String(action.dropFirst(prefix.count))
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// A pickable action in the UI: `type` is stored, `payload` is optional text from the user.
struct ActionChoice {
    let type: String
    let title: String
    let payloadLabel: String?
}

enum ActionCatalog {
    static func choices(sources: [InputSourceItem]) -> [ActionChoice] {
        var list: [ActionChoice] = [
            ActionChoice(type: "scroll.toggle", title: L("Toggle smooth scrolling", "開關平滑滾動", "Toggle smooth scrolling"), payloadLabel: nil),
            ActionChoice(type: "scroll.reverse.vertical", title: L("Toggle reverse vertical", "反轉垂直滾動", "Toggle reverse vertical"), payloadLabel: nil),
            ActionChoice(type: "scroll.reverse.horizontal", title: L("Toggle reverse horizontal", "反轉水平滾動", "Toggle reverse horizontal"), payloadLabel: nil),
            ActionChoice(type: "input.next", title: L("Next input source", "下一個輸入來源", "Next input source"), payloadLabel: nil),
        ]
        for src in sources {
            list.append(ActionChoice(type: "input.select:\(src.id)", title: L("Switch to: ", "切換到：", "Switch to: ") + src.name, payloadLabel: nil))
        }
        func add(_ type: String, _ title: String, _ payload: String? = nil) {
            list.append(ActionChoice(type: type, title: title, payloadLabel: payload))
        }
        add("scroll.smooth.vertical", "Scroll: Toggle vertical smoothing")
        add("scroll.smooth.horizontal", "Scroll: Toggle horizontal smoothing")
        add("scroll.trackpad", "Scroll: Toggle trackpad smoothing")
        add("scroll.hotkeys", "Scroll: Toggle hold hotkeys")
        add("scroll.allowlist", "Scroll: Toggle allowlist mode")
        add("scroll.reset", "Scroll: Reset tuning")

        add("open.app", "Open: App (bundle id)", "Bundle id, e.g. com.apple.Safari")
        add("open.url", "Open: URL", "https://…")
        add("open.path", "Open: File or folder path", "Path, e.g. ~/Downloads")
        add("paste", "Text: Paste preset text", "Text to paste")
        add("keys", "Keys: Send key combo (code|flags)", "0|1048576")
        add("script", "Automation: Run AppleScript", "tell application …")
        add("shell", "Automation: Run shell script", "/bin/zsh script")
        add("shortcut", "Automation: Run Apple Shortcut", "Shortcut name")

        add("media.playpause", "Media: Play / Pause")
        add("media.next", "Media: Next track")
        add("media.previous", "Media: Previous track")
        add("media.volumeup", "Media: Volume up")
        add("media.volumedown", "Media: Volume down")
        add("media.mute", "Media: Mute")
        add("media.forward", "Media: Fast forward")
        add("media.backward", "Media: Rewind")
        add("media.brightnessup", "Media: Brightness up")
        add("media.brightnessdown", "Media: Brightness down")

        add("app.next", "App: Switch to next app (⌘Tab)")
        add("app.previous", "App: Switch to previous app (⌘⇧Tab)")

        add("system.missioncontrol", "System: Mission Control")
        add("system.launchpad", "System: Launchpad")
        add("system.appexpose", "System: App Exposé")
        add("system.showdesktop", "System: Show Desktop")
        add("system.spaceleft", "System: Switch Space Left")
        add("system.spaceright", "System: Switch Space Right")
        add("system.spotlight", "System: Spotlight")
        add("system.darkmode", "System: Toggle Dark Mode")
        add("system.lockscreen", "System: Lock Screen")
        add("system.sleepdisplay", "System: Turn display off")
        add("system.sleep", "System: Sleep Mac")
        add("system.emptytrash", "System: Empty Trash")
        add("system.restartdock", "System: Restart Dock")
        add("system.copypath", "System: Copy Finder path")
        add("system.terminalhere", "System: Open Terminal here")

        add("finder.home", "Finder: Home folder")
        add("finder.downloads", "Finder: Downloads")
        add("finder.documents", "Finder: Documents")
        add("finder.desktop", "Finder: Desktop")
        add("finder.applications", "Finder: Applications")

        add("window.close", "Window: Close")
        add("window.minimize", "Window: Minimize")
        add("window.fullscreen", "Window: Toggle full screen")
        add("window.hide", "Window: Hide app")
        add("window.quit", "Window: Quit app")
        add("window.new", "Window: New window")
        add("window.newtab", "Window: New tab")
        add("window.cycle", "Window: Next window of app (⌘`)")
        add("window.cycleprevious", "Window: Previous window of app (⌘⇧`)")
        add("window.left", "Window: Left half")
        add("window.right", "Window: Right half")
        add("window.top", "Window: Top half")
        add("window.bottom", "Window: Bottom half")
        add("window.maximize", "Window: Maximize")
        add("window.center", "Window: Center")

        add("edit.copy", "Edit: Copy")
        add("edit.cut", "Edit: Cut")
        add("edit.paste", "Edit: Paste")
        add("edit.undo", "Edit: Undo")
        add("edit.redo", "Edit: Redo")
        add("edit.selectall", "Edit: Select All")
        add("edit.save", "Edit: Save")
        add("edit.find", "Edit: Find")
        add("edit.print", "Edit: Print")
        add("edit.delete", "Edit: Delete")
        add("edit.forwarddelete", "Edit: Forward Delete")
        add("edit.return", "Edit: Return")
        add("edit.escape", "Edit: Escape")
        add("edit.tab", "Edit: Tab")

        add("nav.back", "Navigation: Back")
        add("nav.forward", "Navigation: Forward")
        add("nav.reload", "Navigation: Reload")
        add("nav.hardreload", "Navigation: Hard reload")
        add("nav.nexttab", "Navigation: Next tab")
        add("nav.prevtab", "Navigation: Previous tab")

        add("system.screenshot", "Screenshot: Area to file")
        add("screenshot.area.clipboard", "Screenshot: Area to clipboard")
        add("screenshot.full", "Screenshot: Full screen to file")
        add("screenshot.full.clipboard", "Screenshot: Full screen to clipboard")
        add("screenshot.window", "Screenshot: Window to file")
        add("screenshot.window.clipboard", "Screenshot: Window to clipboard")

        add("dev.inspect", "Developer: Inspect Element")
        add("dev.devtools", "Developer: Developer console")

        return list
    }

    static func make(type: String, payload: String) -> String {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "open.app", "open.url", "open.path", "paste", "keys", "script", "shell", "shortcut":
            return ActionCodec.encode(type, trimmed)
        default:
            return type
        }
    }

    static func title(_ action: String, sources: [InputSourceItem]) -> String {
        if let choice = choices(sources: sources).first(where: { $0.type == action }) { return choice.title }
        if action.hasPrefix("input.select:") {
            let id = String(action.dropFirst("input.select:".count))
            let name = sources.first { $0.id == id }?.name ?? id
            return L("Switch to: ", "切換到：", "Switch to: ") + name
        }
        for tag in ["open.app", "open.url", "open.path", "paste", "keys", "script", "shell", "shortcut"] {
            if let payload = ActionCodec.decode(action, tag: tag) {
                let short = payload.count > 24 ? String(payload.prefix(24)) + "…" : payload
                return tag + ": " + short
            }
        }
        return action
    }
}

enum ActionRunner {
    static func run(_ action: String) {
        let scroll = SmoothScrollSettings.shared
        let input = InputSourceManager.shared
        if action == "scroll.toggle" { scroll.enabled.toggle(); return }
        if action == "scroll.reverse.vertical" { scroll.reverseVertical.toggle(); return }
        if action == "scroll.reverse.horizontal" { scroll.reverseHorizontal.toggle(); return }
        if action == "scroll.smooth.vertical" { scroll.smoothVertical.toggle(); return }
        if action == "scroll.smooth.horizontal" { scroll.smoothHorizontal.toggle(); return }
        if action == "scroll.trackpad" { scroll.smoothTrackpad.toggle(); return }
        if action == "scroll.hotkeys" { scroll.hotkeysEnabled.toggle(); return }
        if action == "scroll.allowlist" { scroll.allowlistMode.toggle(); return }
        if action == "scroll.reset" { scroll.reset(); return }
        if action == "input.next" {
            if let next = input.nextSourceID() { switchInput(next) }
            return
        }
        if action.hasPrefix("input.select:") {
            switchInput(String(action.dropFirst("input.select:".count)))
            return
        }
        if let payload = ActionCodec.decode(action, tag: "open.app") {
            openApp(bundle: payload)
            return
        }
        if let payload = ActionCodec.decode(action, tag: "open.url") {
            if let url = URL(string: payload) { NSWorkspace.shared.open(url) }
            return
        }
        if let payload = ActionCodec.decode(action, tag: "open.path") {
            let path = (payload as NSString).expandingTildeInPath
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return
        }
        if let payload = ActionCodec.decode(action, tag: "paste") {
            paste(payload)
            return
        }
        if let payload = ActionCodec.decode(action, tag: "keys") {
            sendKeys(spec: payload)
            return
        }
        if let payload = ActionCodec.decode(action, tag: "script") {
            runScript(payload)
            return
        }
        if let payload = ActionCodec.decode(action, tag: "shell") {
            runProcess("/bin/zsh", ["-lc", payload])
            return
        }
        if let payload = ActionCodec.decode(action, tag: "shortcut") {
            runProcess("/usr/bin/shortcuts", ["run", payload])
            return
        }
        if action == "app.next" { cycleApplication(forward: true); return }
        if action == "app.previous" { cycleApplication(forward: false); return }
        if action == "system.missioncontrol" { sendKeys(keyCode: 126, flags: CGEventFlags.maskControl.rawValue); return }
        if action == "system.launchpad" { openApp(path: "/System/Applications/Launchpad.app"); return }
        if action == "system.appexpose" { sendKeys(keyCode: 125, flags: CGEventFlags.maskControl.rawValue); return }
        if action == "system.showdesktop" { sendKeys(keyCode: 103, flags: 0); return }
        if action == "system.spaceleft" { sendKeys(keyCode: 123, flags: CGEventFlags.maskControl.rawValue); return }
        if action == "system.spaceright" { sendKeys(keyCode: 124, flags: CGEventFlags.maskControl.rawValue); return }
        if action == "system.spotlight" { sendKeys(keyCode: 49, flags: CGEventFlags.maskCommand.rawValue); return }
        if action == "system.darkmode" {
            runAppleScript("tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
            return
        }
        if action == "system.lockscreen" {
            sendKeys(keyCode: 12, flags: CGEventFlags.maskControl.rawValue | CGEventFlags.maskCommand.rawValue)
            return
        }
        if action == "system.sleepdisplay" { runProcess("/usr/bin/pmset", ["displaysleepnow"]); return }
        if action == "system.sleep" { runProcess("/usr/bin/pmset", ["sleepnow"]); return }
        if action == "system.emptytrash" { runAppleScript("tell application \"Finder\" to empty trash"); return }
        if action == "system.restartdock" { runProcess("/usr/bin/killall", ["Dock"]); return }
        if action == "system.copypath" {
            runAppleScript("tell application \"Finder\" to set the clipboard to POSIX path of (target of front window as alias)")
            return
        }
        if action == "system.terminalhere" {
            runAppleScript("tell application \"Finder\" to set p to POSIX path of (target of front window as alias)\ndo shell script \"open -a Terminal \" & quoted form of p")
            return
        }
        if action == "finder.home" { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory())); return }
        if action == "finder.downloads" { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")); return }
        if action == "finder.documents" { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Documents")); return }
        if action == "finder.desktop" { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Desktop")); return }
        if action == "finder.applications" { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications")); return }

        let mediaKeys: [String: Int32] = [
            "media.playpause": 16, "media.next": 17, "media.previous": 18,
            "media.forward": 19, "media.backward": 20,
            "media.volumeup": 0, "media.volumedown": 1, "media.mute": 7,
            "media.brightnessup": 2, "media.brightnessdown": 3,
        ]
        if let key = mediaKeys[action] { sendMediaKey(key); return }

        let cmd = CGEventFlags.maskCommand.rawValue
        let shift = CGEventFlags.maskShift.rawValue
        let ctrl = CGEventFlags.maskControl.rawValue
        let opt = CGEventFlags.maskAlternate.rawValue
        let keyActions: [String: (CGKeyCode, UInt64)] = [
            "window.close": (13, cmd), "window.minimize": (46, cmd),
            "window.fullscreen": (3, ctrl | cmd), "window.hide": (4, cmd),
            "window.quit": (12, cmd), "window.new": (45, cmd),
            "window.newtab": (17, cmd), "window.cycle": (50, cmd), "window.cycleprevious": (50, cmd | shift),
            "edit.copy": (8, cmd), "edit.cut": (7, cmd), "edit.paste": (9, cmd),
            "edit.undo": (6, cmd), "edit.redo": (6, cmd | shift),
            "edit.selectall": (0, cmd), "edit.save": (1, cmd), "edit.find": (3, cmd),
            "edit.print": (35, cmd), "edit.delete": (51, 0), "edit.forwarddelete": (117, 0),
            "edit.return": (36, 0), "edit.escape": (53, 0), "edit.tab": (48, 0),
            "nav.back": (33, cmd), "nav.forward": (30, cmd),
            "nav.reload": (15, cmd), "nav.hardreload": (15, cmd | shift),
            "nav.nexttab": (48, ctrl), "nav.prevtab": (48, ctrl | shift),
            "dev.inspect": (34, opt | cmd), "dev.devtools": (38, opt | cmd),
        ]
        if let key = keyActions[action] { sendKeys(keyCode: Int(key.0), flags: key.1); return }
        if ["window.left", "window.right", "window.top", "window.bottom", "window.maximize", "window.center"].contains(action) {
            layoutWindow(action)
            return
        }
        if action == "system.screenshot" { runProcess("/usr/sbin/screencapture", ["-i"]); return }
        if action == "screenshot.area.clipboard" { runProcess("/usr/sbin/screencapture", ["-i", "-c"]); return }
        if action == "screenshot.full" { runProcess("/usr/sbin/screencapture", ["-x"]); return }
        if action == "screenshot.full.clipboard" { runProcess("/usr/sbin/screencapture", ["-x", "-c"]); return }
        if action == "screenshot.window" { runProcess("/usr/sbin/screencapture", ["-i", "-w"]); return }
        if action == "screenshot.window.clipboard" { runProcess("/usr/sbin/screencapture", ["-i", "-w", "-c"]); return }
    }

    private static func sendMediaKey(_ key: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((key << 16) | ((down ? 0xA : 0xB) << 8))
            if let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                              context: nil, subtype: 8, data1: data1, data2: -1),
               let cg = event.cgEvent {
                cg.setIntegerValueField(.eventSourceUserData, value: SmoothScrollEngine.magic)
                cg.post(tap: .cghidEventTap)
            }
            usleep(20_000)
        }
    }

    private static func cycleApplication(forward: Bool) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        let cmd = CGEventFlags.maskCommand
        let shift = CGEventFlags.maskShift
        func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SmoothScrollEngine.magic)
            event.post(tap: .cghidEventTap)
        }
        if !forward {
            post(56, down: true, flags: shift)     // Shift
            usleep(20_000)
        }
        let flags: CGEventFlags = forward ? cmd : [cmd, shift]
        post(55, down: true, flags: flags)         // Command
        usleep(30_000)
        post(48, down: true, flags: flags)         // Tab
        usleep(30_000)
        post(48, down: false, flags: flags)
        usleep(30_000)
        if !forward { post(56, down: false, flags: []) }
        post(55, down: false, flags: [])
    }

    private static func frontWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef else { return nil }
        return unsafeBitCast(windowRef, to: AXUIElement.self)
    }

    private static func windowFrame(_ window: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(unsafeBitCast(positionRef, to: AXValue.self), .cgPoint, &position)
        AXValueGetValue(unsafeBitCast(sizeRef, to: AXValue.self), .cgSize, &size)
        guard size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func axRect(from cocoa: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: cocoa.origin.x, y: primaryHeight - cocoa.maxY, width: cocoa.width, height: cocoa.height)
    }

    /// The screen that contains the window, not blindly the first screen. AX coordinates use a top-left
    /// origin on the primary display, while NSScreen uses a bottom-left origin.
    private static func screen(for window: AXUIElement) -> NSScreen? {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first else { return nil }
        let height = primary.frame.height
        guard let frame = windowFrame(window) else { return NSScreen.main ?? primary }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let hit = NSScreen.screens.first(where: { axRect(from: $0.frame, primaryHeight: height).contains(center) }) {
            return hit
        }
        return NSScreen.screens.min { a, b in
            let ra = axRect(from: a.frame, primaryHeight: height)
            let rb = axRect(from: b.frame, primaryHeight: height)
            return abs(ra.midX - center.x) + abs(ra.midY - center.y) < abs(rb.midX - center.x) + abs(rb.midY - center.y)
        } ?? primary
    }

    private static func setWindowFrame(_ window: AXUIElement, _ frame: CGRect) {
        var point = frame.origin
        var size = frame.size
        if let value = AXValueCreate(.cgPoint, &point) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    private static func layoutWindow(_ action: String) {
        guard let window = frontWindow(), let screen = screen(for: window) else { return }
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        let height = primary?.frame.height ?? screen.frame.height
        let full = axRect(from: screen.visibleFrame, primaryHeight: height)
        switch action {
        case "window.left":
            setWindowFrame(window, CGRect(x: full.minX, y: full.minY, width: full.width / 2, height: full.height))
        case "window.right":
            setWindowFrame(window, CGRect(x: full.midX, y: full.minY, width: full.width / 2, height: full.height))
        case "window.top":
            setWindowFrame(window, CGRect(x: full.minX, y: full.minY, width: full.width, height: full.height / 2))
        case "window.bottom":
            setWindowFrame(window, CGRect(x: full.minX, y: full.midY, width: full.width, height: full.height / 2))
        case "window.maximize":
            setWindowFrame(window, full)
        case "window.center":
            let size = windowFrame(window)?.size ?? CGSize(width: full.width * 0.6, height: full.height * 0.6)
            setWindowFrame(window, CGRect(x: full.midX - size.width / 2, y: full.midY - size.height / 2,
                                          width: size.width, height: size.height))
        default:
            break
        }
    }

    private static func switchInput(_ id: String) {
        /* TIS runs on the main thread; requestSelect never blocks it. */
        InputSourceManager.shared.requestSelect(id)
    }

    private static func openApp(bundle: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        openApp(path: url.path)
    }

    private static func openApp(path: String) {
        let url = URL(fileURLWithPath: path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }

    private static func paste(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        sendKeys(keyCode: 9, flags: CGEventFlags.maskCommand.rawValue)   // ⌘V
    }

    static func sendKeys(spec: String) {
        let parts = spec.split(separator: "|").map(String.init)
        guard let first = parts.first, let code = Int(first) else { return }
        let flags = parts.count > 1 ? (UInt64(parts[1]) ?? 0) : 0
        sendKeys(keyCode: code, flags: flags)
    }

    static func sendKeys(keyCode: Int, flags: UInt64) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else { continue }
            ev.flags = CGEventFlags(rawValue: flags)
            /* Mark our own synthetic keys so the event tap passes them straight through and never loops. */
            ev.setIntegerValueField(.eventSourceUserData, value: SmoothScrollEngine.magic)
            ev.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }

    private static func runAppleScript(_ source: String) {
        /* osascript in its own process: NSAppleScript is not safe to use off the main thread. */
        runProcess("/usr/bin/osascript", ["-e", source])
    }

    private static func runScript(_ source: String) { runAppleScript(source) }

    private static func runProcess(_ path: String, _ args: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: path)
            task.arguments = args
            try? task.run()
        }
    }
}

// ---------------------------------------------------------------- mouse macros

/// Small diagnostic log for macro recording/execution (Application Support/SMCNvidiaGPUStatus/mouse.log).
enum MouseLog {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static var path: String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = dir.appendingPathComponent("SMCNvidiaGPUStatus", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("mouse.log").path
    }
    static func write(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: path)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

struct MouseMacro: Codable, Identifiable, Hashable {
    var id = UUID()
    /// 0 = left, 1 = right, 2 = middle, 3+ = extra buttons; -1 when the trigger is a key (extra mouse buttons
    /// that send keyboard keys, e.g. Control+I / Control+B).
    var button: Int
    var flags: UInt64
    var bundle: String = ""
    var action: String
    /// Keyboard key code for triggers that come from extra mouse buttons mapped to keys.
    var keyCode: Int? = nil
}

final class MouseMacroMap: ObservableObject {
    static let shared = MouseMacroMap()
    static var trace = false
    @Published var macros: [MouseMacro] { didSet { save() } }
    /// CLI tests turn this off so their temporary macros never overwrite the user's saved macros.
    private var persistsMacros = true
    @Published var recording = false
    @Published var recordingAction = "scroll.toggle"
    @Published var recordingBundle = ""
    @Published var inputMonitoringGranted = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
    private var recordingTap: CFMachPort?
    private var recordingSource: CFRunLoopSource?
    private var localEventMonitor: Any?
    private var globalEventMonitor: Any?
    private var permissionTimer: Timer?

    private init() {
        macros = Self.load()
        /* Permission is granted in System Settings while the app runs; poll so the button unlocks at once. */
        let timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.refreshPermission()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private static func load() -> [MouseMacro] {
        guard let data = UserDefaults.standard.data(forKey: "mouseMacros"),
              let m = try? JSONDecoder().decode([MouseMacro].self, from: data) else { return [] }
        return m
    }

    func setPersistence(_ enabled: Bool) { persistsMacros = enabled }

    private func save() {
        guard persistsMacros else { return }
        if let data = try? JSONEncoder().encode(macros) {
            UserDefaults.standard.set(data, forKey: "mouseMacros")
        }
    }

    func refreshPermission() {
        let granted = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
        if granted != inputMonitoringGranted { inputMonitoringGranted = granted }
    }

    func buttonName(_ button: Int) -> String {
        switch button { case 0: return "Left"; case 1: return "Right"; case 2: return "Middle"; default: return "Button \(button + 1)" }
    }

    func triggerName(_ macro: MouseMacro) -> String {
        if let keyCode = macro.keyCode {
            return KeyName.text(keyCode: keyCode, flags: macro.flags)
        }
        return buttonName(macro.button) + (macro.flags == 0 ? "" : " + " + KeyName.modifiers(macro.flags))
    }

    /// Returns true when a mouse macro matched and ran.
    func perform(button: Int, flags: UInt64, bundle: String) -> Bool {
        let allowed: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        let masked = flags & allowed.rawValue
        for macro in macros where macro.keyCode == nil && macro.button == button && macro.flags == masked
                               && (macro.bundle.isEmpty || macro.bundle == bundle) {
            let action = macro.action
            MouseLog.write("perform button=\(button) flags=\(flags) bundle=\(bundle) action=\(action)")
            DispatchQueue.main.async { ActionRunner.run(action) }
            return true
        }
        return false
    }

    /// Returns true when a macro triggered by a keyboard key (from an extra mouse button) matched and ran.
    func performKey(keyCode: Int, flags: UInt64, bundle: String) -> Bool {
        let allowed: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        let masked = flags & allowed.rawValue
        for macro in macros where macro.keyCode == keyCode && macro.flags == masked
                               && (macro.bundle.isEmpty || macro.bundle == bundle) {
            let action = macro.action
            MouseLog.write("performKey keyCode=\(keyCode) flags=\(flags) masked=\(masked) bundle=\(bundle) action=\(action)")
            DispatchQueue.main.async { ActionRunner.run(action) }
            return true
        }
        return false
    }

    private static let allowedFlags: UInt64 = CGEventFlags([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]).rawValue

    func startRecording(action: String = "scroll.toggle", bundle: String = "") {
        recordingAction = action
        recordingBundle = bundle
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        refreshPermission()
        guard inputMonitoringGranted else {
            MouseLog.write("startRecording refused: input monitoring not granted")
            if MouseMacroMap.trace { print("mouse-trace: input monitoring not granted"); fflush(nil) }
            recording = false
            stopRecordingTap()
            stopEventMonitors()
            return
        }
        guard AXIsProcessTrusted() else {
            MouseLog.write("startRecording refused: accessibility not trusted")
            recording = false
            return
        }
        /* The main tap (Accessibility) catches the click even when the listen-only tap misses it. */
        SmoothScrollEngine.shared.ensureTap()
        recording = true
        startRecordingTap()
        startEventMonitors()
        MouseLog.write("startRecording action=\(recordingAction) bundle=\(recordingBundle) tapActive=\(SmoothScrollEngine.shared.tapActive) recordingTap=\(recordingTap != nil) localMonitor=\(localEventMonitor != nil) globalMonitor=\(globalEventMonitor != nil)")
        if MouseMacroMap.trace { print("mouse-trace: recordingTap=\(recordingTap != nil)"); fflush(nil) }
    }

    func capture(button: Int, flags: UInt64) {
        guard recording else { return }
        let macro = MouseMacro(button: button, flags: flags & Self.allowedFlags, bundle: recordingBundle, action: recordingAction)
        MouseLog.write("capture button=\(button) flags=\(flags) -> stored button=\(macro.button) maskedFlags=\(macro.flags) action=\(macro.action)")
        recording = false
        macros.append(macro)
        stopRecording()
    }

    func captureKey(keyCode: Int, flags: UInt64) {
        guard recording else { return }
        let macro = MouseMacro(button: -1, flags: flags & Self.allowedFlags, bundle: recordingBundle, action: recordingAction, keyCode: keyCode)
        MouseLog.write("captureKey keyCode=\(keyCode) flags=\(flags) -> stored keyCode=\(macro.keyCode ?? -1) maskedFlags=\(macro.flags) action=\(macro.action)")
        recording = false
        macros.append(macro)
        stopRecording()
    }

    func stopRecording() {
        MouseLog.write("stopRecording")
        recording = false
        stopRecordingTap()
        stopEventMonitors()
    }

    /// Local + global NSEvent monitors as a second capture path while recording: the CGEvent taps can
    /// miss events (session tap, disabled tap), but NSEvent sees the button in our own window and in other apps.
    private func startEventMonitors() {
        stopEventMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMonitorEvent(event, source: "local")
            return event
        }
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMonitorEvent(event, source: "global")
        }
    }

    private func stopEventMonitors() {
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        if let globalEventMonitor { NSEvent.removeMonitor(globalEventMonitor) }
        localEventMonitor = nil
        globalEventMonitor = nil
    }

    private func handleMonitorEvent(_ event: NSEvent, source: String) {
        guard recording else { return }
        let button: Int
        switch event.type {
        case .leftMouseDown: button = 0
        case .rightMouseDown: button = 1
        case .otherMouseDown: button = Int(event.buttonNumber)
        default: return
        }
        MouseLog.write("\(source) monitor mouseDown button=\(button) buttonNumber=\(event.buttonNumber) type=\(event.type.rawValue)")
        let flags = event.cgEvent?.flags.rawValue ?? 0
        capture(button: button, flags: flags)
    }

    private func startRecordingTap() {
        stopRecordingTap()
        var mask: CGEventMask = 0
        mask |= (1 << CGEventType.leftMouseDown.rawValue)
        mask |= (1 << CGEventType.rightMouseDown.rawValue)
        mask |= (1 << CGEventType.otherMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                          options: .listenOnly, eventsOfInterest: CGEventMask(mask),
                                          callback: recordingTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            MouseLog.write("recording tap creation failed")
            if MouseMacroMap.trace { print("mouse-trace: recording tap creation failed"); fflush(nil) }
            return
        }
        recordingTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        recordingSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        if MouseMacroMap.trace { print("mouse-trace: recording tap enabled"); fflush(nil) }
    }

    private func stopRecordingTap() {
        if let tap = recordingTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = recordingSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let tap = recordingTap { CFMachPortInvalidate(tap) }
        recordingTap = nil
        recordingSource = nil
    }

    func captureFromTap(button: Int, flags: UInt64) {
        guard recording else { return }
        if MouseMacroMap.trace { print("mouse-trace: recording tap captured button=\(button)"); fflush(nil) }
        capture(button: button, flags: flags)
    }
}

/// A readable key name such as "⌘⇧S", used in the shortcut list.
enum KeyName {
    static func modifiers(_ flags: UInt64) -> String {
        var out = ""
        let f = CGEventFlags(rawValue: flags)
        if f.contains(.maskControl) { out += "⌃" }
        if f.contains(.maskAlternate) { out += "⌥" }
        if f.contains(.maskShift) { out += "⇧" }
        if f.contains(.maskCommand) { out += "⌘" }
        return out
    }

    static func text(keyCode: Int, flags: UInt64) -> String {
        var out = modifiers(flags)
        let names: [Int: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q",
            13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
            24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I",
            35: "P", 36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N",
            46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫", 53: "⎋", 96: "F5", 97: "F6", 98: "F7",
            99: "F3", 100: "F8", 101: "F9", 103: "F11", 105: "F13", 107: "F14", 109: "F10", 111: "F12",
            118: "F4", 120: "F2", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        out += names[keyCode] ?? "Key \(keyCode)"
        return out
    }
}

/// Callback for the listen-only recording tap.
private func recordingTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                 refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if MouseMacroMap.trace { print("mouse-trace: recording tap disabled by system"); fflush(nil) }
        return Unmanaged.passUnretained(event)
    }
    if let refcon {
        let obj = Unmanaged<MouseMacroMap>.fromOpaque(refcon).takeUnretainedValue()
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if MouseMacroMap.trace { print("mouse-trace: recording tap saw button=\(button)"); fflush(nil) }
            obj.captureFromTap(button: button, flags: event.flags.rawValue)
        }
    }
    return Unmanaged.passUnretained(event)
}

// ---------------------------------------------------------------- mouse battery

struct MouseBatteryInfo: Identifiable {
    let id: String
    let name: String
    let percent: Int
    let charging: Bool
}

enum MouseBattery {
    /// Reads the battery of connected Bluetooth mice and trackpads from the IORegistry. Empty when there is
    /// no battery device connected.
    static func read() -> [MouseBatteryInfo] {
        var found: [MouseBatteryInfo] = []
        var iterator: io_iterator_t = 0
        let match = IOServiceMatching("AppleDeviceManagementHIDEventService")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any] else { continue }
            guard let percent = (dict["BatteryPercent"] as? NSNumber)?.intValue, percent > 0 else { continue }
            let product = (dict["Product"] as? String) ?? (dict["USB Product Name"] as? String) ?? "Mouse"
            let lower = product.lowercased()
            guard lower.contains("mouse") || lower.contains("trackpad") else { continue }
            let id = (dict["ProductID"] as? NSNumber)?.stringValue ?? product
            found.append(MouseBatteryInfo(id: id, name: product, percent: min(100, percent),
                                          charging: (dict["IsCharging"] as? Bool) ?? false))
        }
        return found
    }
}

// MARK: - focused-app input source selection (private HIToolbox path)
// Uses the same route the Input menu uses: ask the process that owns keyboard focus to select the source.
// Resolved at runtime so the app still builds if the private symbols are unavailable.

private typealias KeyFocusFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
private typealias PSNToPIDFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus
private typealias RemotePortFn = @convention(c) (CFAllocator?, CFString, pid_t) -> Unmanaged<CFMessagePort>?
private typealias FlattenFn = @convention(c) (TISInputSource, UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> UInt8

private func sym<T>(_ name: String, _: T.Type) -> T? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
}

private func keyFocusPID() -> pid_t? {
    guard let keyFocus = sym("CPSGetKeyFocusProcess", KeyFocusFn.self),
          let psnToPID = sym("GetProcessPID", PSNToPIDFn.self) else { return nil }
    /* No NSApplication.shared here: this function can run on the input context queue, and app
     * singletons must stay on the main thread. */
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
    var ignored: UInt8 = 0
    var pid: pid_t = 0
    guard keyFocus(&psn, &ignored) == 0,
          psnToPID(&psn, &pid) == noErr,
          pid > 0 else { return nil }
    return pid
}

func selectInFocusedApp(_ source: TISInputSource) -> Bool {
    guard let remotePort = sym("CFMessagePortCreatePerProcessRemote", RemotePortFn.self),
          let flatten = sym("_CreateFlattenedInputSource", FlattenFn.self) else { return false }
    let pid = keyFocusPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
    guard let pid, pid > 0, pid != getpid() else { return false }
    var flatRef: Unmanaged<CFDictionary>?
    guard flatten(source, &flatRef) != 0,
          let flat = flatRef?.takeRetainedValue() else { return false }
    let request = ["tsmInputSourceSelectedInpSrcKey": flat] as CFDictionary
    guard let data = CFPropertyListCreateData(nil, request, .binaryFormat_v1_0, 0, nil)?.takeRetainedValue(),
          let port = remotePort(nil, "com.apple.tsm.portname" as CFString, pid)?.takeRetainedValue() else { return false }
    var reply: Unmanaged<CFData>?
    let status = CFMessagePortSendRequest(port, 7, data, 0.05, 0.05,
                                         CFRunLoopMode.defaultMode.rawValue, &reply)
    CFMessagePortInvalidate(port)
    guard status == kCFMessagePortSuccess else { return false }
    if let replyData = reply?.takeRetainedValue(),
       let dict = CFPropertyListCreateWithData(nil, replyData, 0, nil, nil)?.takeRetainedValue() as? [String: Any] {
        if let number = dict["tsmInputModeReplyToServerErrorKey"] as? NSNumber, number.int32Value != noErr {
            return false
        }
        if let error = dict["tsmMessageResultErrorKey"] as? Int, error != 0 {
            return false
        }
    }
    return true
}
