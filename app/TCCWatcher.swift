// TCC permission prompt for this Hackintosh.
//
// With amfi=0x80 + amfi_get_out_of_my_way=0x1 the kernel marks every non-Apple binary as a
// platform binary, so tccd refuses to show its own camera/microphone dialog. It still logs the
// denied request with the app's bundle id and path. This file watches that log, shows a dialog in
// the style of the system permission prompt, and writes the grant through the bundled helper
// (TCCAccessSetForBundle, the same route 1401 uses) when the user clicks Allow.
//
// The helper carries the com.apple.private.tcc.manager entitlement (same as the 1401 helper), so it
// records the grant as the logged-in user without a password prompt. The target app must be quit
// and reopened after a grant, because it already received the denied answer.

import AppKit
import Foundation

struct TCCRequest {
    enum Service: String {
        case camera = "kTCCServiceCamera"
        case microphone = "kTCCServiceMicrophone"

        var helperName: String { self == .camera ? "camera" : "microphone" }
        var mediaName: String { self == .camera ? "camera" : "microphone" }
        var nativeName: String { self == .camera ? "Camera" : "Microphone" }
    }

    let service: Service
    let bundleID: String
    let binaryPath: String
    let appPath: String
    let appName: String
    let usageDescription: String?
    var key: String { "\(service.rawValue)|\(bundleID)" }
}

final class TCCPermissionWatcher {
    static let shared = TCCPermissionWatcher()

    /// If set, called on the main queue instead of showing the built-in prompt (used by the CLI check).
    var onRequest: ((TCCRequest) -> Void)?
    var printOnly = false

    private var process: Process?
    private var stopped = true
    private var restartWork: DispatchWorkItem?
    private let readQueue = DispatchQueue(label: "tcc.log.watcher")

    func start() {
        if !stopped { return }
        stopped = false
        launch()
    }

    func stop() {
        stopped = true
        restartWork?.cancel()
        restartWork = nil
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
    }

    private func launch() {
        guard !stopped else { return }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        task.arguments = [
            "stream", "--style", "compact", "--predicate",
            #"process == "tccd" AND (eventMessage CONTAINS "kTCCServiceCamera" OR eventMessage CONTAINS "kTCCServiceMicrophone")"#,
        ]
        task.standardOutput = pipe
        task.standardError = pipe
        task.terminationHandler = { [weak self] task in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.process = nil
                let work = DispatchWorkItem { [weak self] in self?.launch() }
                self.restartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            }
        }
        do {
            try task.run()
        } catch {
            let work = DispatchWorkItem { [weak self] in self?.launch() }
            restartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            return
        }
        process = task
        let handle = pipe.fileHandleForReading
        readQueue.async { [weak self] in
            var buffer = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<newline)
                    buffer.removeSubrange(0...newline)
                    if let line = String(data: lineData, encoding: .utf8) {
                        self?.consume(line: line)
                    }
                }
            }
        }
    }

    private func consume(line: String) {
        guard let request = Self.parseDenied(line: line) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.printOnly {
                print("tcc-watch: \(request.service.rawValue) \(request.bundleID) \(request.appPath)")
                return
            }
            if let onRequest = self.onRequest {
                onRequest(request)
            } else {
                TCCPromptController.shared.enqueue(request)
            }
        }
    }

    /// Pulls the requesting app and service out of one tccd deny line, for example:
    /// Policy disallows prompt for Sub:{com.foo}Resp:{TCCDProcess: identifier=com.foo, ..., binary_path=/Applications/Foo.app/Contents/MacOS/Foo}; access to kTCCServiceCamera denied
    static func parseDenied(line: String) -> TCCRequest? {
        // Only requests that the system could not prompt for. A stored deny decision also logs
        // "denied", but must not open the prompt again.
        guard line.contains("Policy disallows prompt"), line.contains("denied") else { return nil }
        let service: TCCRequest.Service
        if line.contains("access to kTCCServiceCamera denied") {
            service = .camera
        } else if line.contains("access to kTCCServiceMicrophone denied") {
            service = .microphone
        } else {
            return nil
        }

        let bundle = capture(#"Sub:\{([^}]+)\}"#, in: line)
            ?? capture(#"identifier=([^,}]+)"#, in: line)
        guard let bundle = bundle?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty else { return nil }
        guard let binary = capture(#"binary_path=(.+?)\}"#, in: line)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !binary.isEmpty else { return nil }

        // Only user apps. System daemons are denied by Apple's own policy and cannot be granted here.
        if bundle.hasPrefix("com.apple.") { return nil }
        if bundle == Bundle.main.bundleIdentifier { return nil }
        guard let appPath = appBundlePath(forBinary: binary) else { return nil }
        guard FileManager.default.fileExists(atPath: appPath) else { return nil }

        let usageKey = service == .camera ? "NSCameraUsageDescription" : "NSMicrophoneUsageDescription"
        return TCCRequest(service: service, bundleID: bundle, binaryPath: binary, appPath: appPath,
                          appName: displayName(ofApp: appPath),
                          usageDescription: usageDescription(ofApp: appPath, key: usageKey))
    }

    private static func usageDescription(ofApp path: String, key: String) -> String? {
        guard let bundle = Bundle(path: path) else { return nil }
        let localized = bundle.localizedInfoDictionary?[key] as? String
        let raw = bundle.object(forInfoDictionaryKey: key) as? String
        let value = (localized ?? raw)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private static func appBundlePath(forBinary binary: String) -> String? {
        var path = "/"
        for component in (binary as NSString).pathComponents.dropFirst() {
            path = path == "/" ? "/\(component)" : "\(path)/\(component)"
            if component.hasSuffix(".app"), FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func displayName(ofApp path: String) -> String {
        if let bundle = Bundle(path: path) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = bundle.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
            }
        }
        return (path as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
    }
}

final class TCCPromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@available(macOS 26.0, *)
final class TCCPassthroughGlassView: NSGlassEffectView {
    /// The glass is only decoration; the enclosing NSButton must receive the click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A soft tint inside a glass button, so the capsule reads clearly over the glass sheet.
final class TCCGlassPillView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (dark ? NSColor(calibratedWhite: 1, alpha: 0.12)
                                      : NSColor(calibratedWhite: 0, alpha: 0.07)).cgColor
    }
}

final class TCCCapsuleButton: NSButton {
    private var glassView: NSView?
    private var glassLabel: NSTextField?

    convenience init(title: String, frame: NSRect) {
        self.init(frame: frame)
        self.title = title
        installGlassIfNeeded()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        setButtonType(.momentaryChange)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        needsDisplay = true
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        needsDisplay = true
        return ok
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        glassView?.alphaValue = flag ? 0.82 : 1.0
        needsDisplay = true
    }

    private func installGlassIfNeeded() {
        guard #available(macOS 26.0, *) else { return }
        if let glassLabel {
            glassLabel.stringValue = title
            return
        }
        let glass = TCCPassthroughGlassView(frame: bounds)
        glass.autoresizingMask = [.width, .height]
        glass.style = .regular
        glass.cornerRadius = bounds.height / 2
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        let pill = TCCGlassPillView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(pill)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: bounds.width),
            content.heightAnchor.constraint(equalToConstant: bounds.height),
            pill.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            pill.topAnchor.constraint(equalTo: content.topAnchor),
            pill.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        glass.contentView = content
        addSubview(glass)
        glassView = glass
        glassLabel = label
    }

    override func draw(_ dirtyRect: NSRect) {
        if glassView != nil { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if window?.firstResponder === self && NSApp.isFullKeyboardAccessEnabled {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: -2, dy: -2),
                                    xRadius: bounds.height / 2 + 2, yRadius: bounds.height / 2 + 2)
            NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
            ring.lineWidth = 2.5
            ring.stroke()
        }
        let capsule = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2,
                                   yRadius: bounds.height / 2)
        let base: CGFloat = dark ? 0.14 : 0.075
        let alpha = isHighlighted ? base + (dark ? 0.08 : 0.05) : base
        let fill = dark ? NSColor(calibratedWhite: 1, alpha: alpha) : NSColor(calibratedWhite: 0, alpha: alpha)
        fill.setFill()
        capsule.fill()

        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let string = NSAttributedString(string: title, attributes: attributes)
        let size = string.size()
        string.draw(in: NSRect(x: 0, y: (bounds.height - size.height) / 2,
                               width: bounds.width, height: size.height))
    }
}

final class TCCHelpButton: NSButton {
    private var glassView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        focusRingType = .none
        setButtonType(.momentaryChange)
        toolTip = "Open Privacy & Security settings"
        setAccessibilityLabel("Help")
        installGlassIfNeeded()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        glassView?.alphaValue = flag ? 0.8 : 1.0
        needsDisplay = true
    }

    private func installGlassIfNeeded() {
        guard #available(macOS 26.0, *) else { return }
        let glass = TCCPassthroughGlassView(frame: bounds)
        glass.autoresizingMask = [.width, .height]
        glass.style = .regular
        glass.cornerRadius = bounds.height / 2
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        let circle = TCCGlassPillView()
        circle.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(circle)
        let label = NSTextField(labelWithString: "?")
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = NSColor.labelColor.withAlphaComponent(0.85)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: bounds.width),
            content.heightAnchor.constraint(equalToConstant: bounds.height),
            circle.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            circle.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            circle.topAnchor.constraint(equalTo: content.topAnchor),
            circle.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        glass.contentView = content
        addSubview(glass)
        glassView = glass
    }

    override func draw(_ dirtyRect: NSRect) {
        if glassView != nil { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        let base: CGFloat = dark ? 0.16 : 0.085
        let alpha = isHighlighted ? base + 0.06 : base
        let fill = dark ? NSColor(calibratedWhite: 1, alpha: alpha) : NSColor(calibratedWhite: 0, alpha: alpha)
        fill.setFill()
        circle.fill()

        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.78),
            .paragraphStyle: style,
        ]
        let string = NSAttributedString(string: "?", attributes: attributes)
        let size = string.size()
        string.draw(in: NSRect(x: 0, y: (bounds.height - size.height) / 2 - 0.5,
                               width: bounds.width, height: size.height))
    }
}

final class TCCPromptController {
    static let shared = TCCPromptController()

    private var queue: [TCCRequest] = []
    private var active: TCCRequest?
    private var panel: TCCPromptPanel?
    private var allowing = false
    private var suppressed: Set<String> = []
    private static let deniedDefaultsKey = "TCCDeniedRequests"

    init() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.deniedDefaultsKey) {
            suppressed = Set(saved)
        }
    }

    private func rememberDenied(_ key: String) {
        suppressed.insert(key)
        UserDefaults.standard.set(Array(suppressed).sorted(), forKey: Self.deniedDefaultsKey)
    }

    func enqueue(_ request: TCCRequest) {
        let key = request.key
        if suppressed.contains(key) || active?.key == key || queue.contains(where: { $0.key == key }) { return }
        if active == nil {
            present(request)
        } else {
            queue.append(request)
        }
    }

    func closeAll() {
        allowing = false
        queue.removeAll()
        active = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func present(_ request: TCCRequest) {
        active = request
        allowing = false
        let panel = makePanel(for: request)
        self.panel = panel
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            let size = panel.frame.size
            // Like the system TCC alert, sit in the upper-middle of the screen.
            let top = frame.maxY - frame.height * 0.13
            let origin = NSPoint(x: frame.midX - size.width / 2, y: top - size.height)
            panel.setFrameOrigin(origin)
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private static func makeServiceIcon(for service: TCCRequest.Service) -> NSImage {
        let side: CGFloat = 56
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            // Gray rounded square, like the system Privacy & Security service icon.
            let base = NSBezierPath(roundedRect: rect, xRadius: 13, yRadius: 13)
            NSGraphicsContext.saveGraphicsState()
            base.addClip()
            if let gradient = NSGradient(colors: [NSColor(calibratedWhite: 0.80, alpha: 1),
                                                 NSColor(calibratedWhite: 0.56, alpha: 1)]) {
                gradient.draw(from: NSPoint(x: rect.midX, y: rect.maxY),
                              to: NSPoint(x: rect.midX, y: rect.minY), options: [])
            }
            NSGraphicsContext.restoreGraphicsState()

            let symbolName = service == .camera ? "video.fill" : "mic.fill"
            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
                var config = NSImage.SymbolConfiguration(pointSize: service == .camera ? 25 : 28,
                                                         weight: .medium)
                config = config.applying(.init(paletteColors: [NSColor.white]))
                if let glyph = symbol.withSymbolConfiguration(config) {
                    let size = glyph.size
                    glyph.draw(in: NSRect(x: (side - size.width) / 2, y: (side - size.height) / 2,
                                          width: size.width, height: size.height))
                }
            }

            // Blue Privacy & Security badge tucked into the icon's lower-right corner.
            let badgeSide: CGFloat = 23
            let badgeRect = NSRect(x: side - badgeSide - 1, y: 1, width: badgeSide, height: badgeSide)
            let badge = NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6)
            NSGraphicsContext.saveGraphicsState()
            badge.addClip()
            if let blue = NSGradient(colors: [NSColor(calibratedRed: 0.31, green: 0.66, blue: 1.0, alpha: 1),
                                             NSColor(calibratedRed: 0.0, green: 0.52, blue: 1.0, alpha: 1)]) {
                blue.draw(from: NSPoint(x: badgeRect.midX, y: badgeRect.maxY),
                          to: NSPoint(x: badgeRect.midX, y: badgeRect.minY), options: [])
            }
            NSGraphicsContext.restoreGraphicsState()
            if let hand = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil) {
                var config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                config = config.applying(.init(paletteColors: [NSColor.white]))
                if let glyph = hand.withSymbolConfiguration(config) {
                    let size = glyph.size
                    glyph.draw(in: NSRect(x: badgeRect.midX - size.width / 2,
                                          y: badgeRect.midY - size.height / 2,
                                          width: size.width, height: size.height))
                }
            }
            return true
        }
    }

    private func makePanel(for request: TCCRequest) -> TCCPromptPanel {
        // Matches the macOS TCC notification alert: 260 pt wide, left aligned text,
        // service icon top-left, help button top-right, two capsule buttons at the bottom.
        let width: CGFloat = 260
        let textInset: CGFloat = 22
        let textWidth = width - textInset * 2
        let titleFont = NSFont.systemFont(ofSize: 13, weight: .bold)
        let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left

        let titleText = "“\(request.appName)” would like to access the \(request.service.nativeName)."
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]
        let title = NSAttributedString(string: titleText, attributes: titleAttributes)
        let titleHeight = ceil(title.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 1

        var body: NSAttributedString?
        var bodyHeight: CGFloat = 0
        if let usage = request.usageDescription, !usage.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: bodyFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
            ]
            let text = NSAttributedString(string: usage, attributes: attributes)
            body = text
            bodyHeight = ceil(text.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 1
        }

        let iconTop: CGFloat = 26, iconSide: CGFloat = 56
        let titleTop = iconTop + iconSide + 16
        let bodyTop = titleTop + titleHeight + 9
        let contentBottom = body != nil ? bodyTop + bodyHeight : titleTop + titleHeight
        let buttonTop = contentBottom + 18
        let buttonHeight: CGFloat = 28
        let height = buttonTop + buttonHeight + 16

        let panel = TCCPromptPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                   styleMask: [.borderless],
                                   backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        /* Same sheet as the main panel and widget: the glass itself draws the edge, no window shadow. */
        panel.hasShadow = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .modalPanel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false

        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let container: NSView
        let content = NSView(frame: frame)
        content.appearance = NSAppearance(named: .darkAqua)
        content.translatesAutoresizingMaskIntoConstraints = false
        if let glass = LiquidGlassHost.wrap(content, size: frame.size,
                                            radius: CGFloat(GlassTuning.shared.radius),
                                            surface: .panel) {
            /* Same TunableGlassView as the dashboard panel: clear glass, dark appearance, no tint. */
            panel.contentView = glass
            container = content
        } else {
            let effect = NSVisualEffectView(frame: frame)
            effect.autoresizingMask = [.width, .height]
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.appearance = NSAppearance(named: .darkAqua)
            effect.layer?.cornerRadius = CGFloat(GlassTuning.shared.radius)
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            panel.contentView = effect
            container = effect
        }

        func fromTop(_ top: CGFloat, _ h: CGFloat, x: CGFloat, w: CGFloat) -> NSRect {
            NSRect(x: x, y: height - top - h, width: w, height: h)
        }

        let iconView = NSImageView(frame: fromTop(iconTop, iconSide, x: 26, w: iconSide))
        iconView.image = Self.makeServiceIcon(for: request.service)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageFrameStyle = .none

        let titleLabel = NSTextField(labelWithAttributedString: title)
        titleLabel.frame = fromTop(titleTop, titleHeight, x: textInset, w: textWidth)
        titleLabel.maximumNumberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        container.addSubview(iconView)
        container.addSubview(titleLabel)
        if let body {
            let bodyLabel = NSTextField(labelWithAttributedString: body)
            bodyLabel.frame = fromTop(bodyTop, bodyHeight, x: textInset, w: textWidth)
            bodyLabel.maximumNumberOfLines = 0
            bodyLabel.lineBreakMode = .byWordWrapping
            bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            container.addSubview(bodyLabel)
        }

        let help = TCCHelpButton(frame: fromTop(12, 28, x: width - 12 - 28, w: 28))
        help.target = self
        help.action = #selector(helpTapped)
        container.addSubview(help)

        let buttonWidth: CGFloat = 110
        let deny = TCCCapsuleButton(title: "Don’t Allow", frame: fromTop(buttonTop, buttonHeight, x: 16, w: buttonWidth))
        deny.target = self
        deny.action = #selector(denyTapped)
        deny.keyEquivalent = "\u{1b}"
        let allow = TCCCapsuleButton(title: "Allow", frame: fromTop(buttonTop, buttonHeight,
                                                                     x: width - 16 - buttonWidth, w: buttonWidth))
        allow.target = self
        allow.action = #selector(allowTapped)
        allow.keyEquivalent = "\r"
        container.addSubview(deny)
        container.addSubview(allow)
        panel.initialFirstResponder = deny
        return panel
    }

    @objc private func helpTapped() {
        let pane = active?.service == .camera ? "Privacy_Camera" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func denyTapped() {
        guard !allowing, let request = active else { return }
        allowing = true
        rememberDenied(request.key)
        panel?.orderOut(nil)
        panel = nil
        // Write a real deny row too, like the system prompt does. The saved key above keeps the
        // prompt from coming back even if tccd logs the request again.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = TCCGranter.set(service: request.service, appPath: request.appPath, allow: false)
            DispatchQueue.main.async {
                guard let self else { return }
                self.allowing = false
                self.finish(withoutClosingPanel: true)
            }
        }
    }

    @objc private func allowTapped() {
        guard !allowing, let request = active else { return }
        allowing = true
        panel?.orderOut(nil)
        panel = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = TCCGranter.set(service: request.service, appPath: request.appPath, allow: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.allowing = false
                if result.ok {
                    self.finish(withoutClosingPanel: true)
                    self.relaunch(request)
                } else {
                    self.finish(withoutClosingPanel: true)
                    self.showFailure(request, detail: result.message)
                }
            }
        }
    }

    /// Closes the target app and opens it again, so the denied request is made anew with the
    /// permission now recorded. Without this, the running app keeps its old denied answer.
    private func relaunch(_ request: TCCRequest) {
        let appURL = URL(fileURLWithPath: request.appPath)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: request.bundleID)
        guard !running.isEmpty else {
            NSWorkspace.shared.open(appURL)
            return
        }
        for app in running { _ = app.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let stillRunning = NSRunningApplication.runningApplications(withBundleIdentifier: request.bundleID)
            for app in stillRunning { _ = app.forceTerminate() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSWorkspace.shared.open(appURL)
            }
        }
    }

    private func finish(withoutClosingPanel: Bool = false) {
        if !withoutClosingPanel {
            panel?.orderOut(nil)
        }
        panel = nil
        active = nil
        allowing = false
        if !queue.isEmpty {
            let next = queue.removeFirst()
            present(next)
        }
    }

    private func showFailure(_ request: TCCRequest, detail: String) {
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not allow “\(request.appName)” to use the \(request.service.mediaName)"
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

enum TCCGranter {
    struct Result {
        let ok: Bool
        let message: String
    }

    static func set(service: TCCRequest.Service, appPath: String, allow: Bool) -> Result {
        guard let helper = Bundle.main.resourceURL?.appendingPathComponent("tcc-grant-helper").path,
              FileManager.default.isExecutableFile(atPath: helper) else {
            return Result(ok: false, message: "The permission helper is missing from the app bundle.")
        }
        let task = Process()
        let outPipe = Pipe(), errPipe = Pipe()
        task.executableURL = URL(fileURLWithPath: helper)
        task.arguments = [service.helperName, appPath, allow ? "allow" : "deny"]
        task.standardOutput = outPipe
        task.standardError = errPipe
        do {
            try task.run()
        } catch {
            return Result(ok: false, message: "Could not start the permission helper: \(error.localizedDescription)")
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        if task.terminationStatus == 0 && out.contains("\"ok\":true") {
            return Result(ok: true, message: "")
        }
        var detail = err.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty, let data = out.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let why = object["why"] as? String {
            detail = why
        }
        return Result(ok: false, message: detail.isEmpty ? "macOS refused the change." : detail)
    }
}
