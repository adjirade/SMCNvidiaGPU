// FaceUnlock.swift — face recognition foundation for the app.
//
// The heavy work lives in the Rust library (FaceUnlock -> facecore): detection, alignment and ArcFace
// embedding run on the CPU through ONNX Runtime. This file holds the Swift side: the camera feed, the
// encrypted embedding store in the Keychain, and the enrollment window.

import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreGraphics
import CryptoKit
import Foundation
import Security
import SwiftUI
import UserNotifications

// ---------------------------------------------------------------- log

/// Small diagnostic log in Application Support: what the camera and the lock watcher did, and when.
enum FaceLog {
    static let url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SMCNvidiaGPUStatus", isDirectory: true)
        .appendingPathComponent("face-unlock.log")

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let attrs = try? manager.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size > 200_000 {
            try? manager.removeItem(at: url)
        }
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// Local notifications for permission and setup problems (posted once per change).
enum FaceNotify {
    static func post(title: String, body: String, id: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            center.add(request, withCompletionHandler: nil)
        }
    }
}

/// Full diagnostics text (CPU, system, GPU, log tail), built by syscore.
enum FaceDiagnostics {
    static func text() -> String {
        let needed = Int(sc_diagnostics(nil, 0))
        guard needed > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: needed)
        _ = sc_diagnostics(&buffer, Int32(needed))
        return String(cString: buffer)
    }
}

// ---------------------------------------------------------------- engine

/// The Rust engine, loaded from the models and the ONNX Runtime dylib inside the app bundle.
final class FaceEngineBox {
    static let shared = FaceEngineBox()

    private var handle: OpaquePointer?
    private(set) var loadError: String?
    /// True once `shared` was created (the models were asked for), so quit can tell whether ORT is loaded.
    private(set) static var hasLoaded = false

    private init() {
        FaceEngineBox.hasLoaded = true
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("facecore") else {
            loadError = "facecore folder missing from the app bundle"
            return
        }
        let dylib = dir.appendingPathComponent("libonnxruntime.1.22.0.dylib").path
        let det = dir.appendingPathComponent("det_500m.onnx").path
        let rec = dir.appendingPathComponent("w600k_mbf.onnx").path
        guard FileManager.default.fileExists(atPath: det) else {
            loadError = "model files missing"
            return
        }
        _ = fc_init(dylib)
        let threads = UInt32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        handle = fc_engine_new(det, rec, threads)
        if handle == nil { loadError = "cannot load face models" }
    }

    var isReady: Bool { handle != nil }

    /// The Rust engine is a single mutable handle; never let two camera feeds (enroll, lock screen,
    /// sudo) call it at the same time.
    private let lock = NSLock()

    /// Detect the largest face in one BGRA frame and return its 512-number embedding, box and the five
    /// landmarks (left eye, right eye, nose, left mouth, right mouth).
    /// The pointer is only read during the call, so the caller keeps the pixel buffer locked.
    /// `nil` when no face is found (or the engine is not ready).
    func embed(base: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int)
        -> (vector: [Float], score: Float, box: [Float], landmarks: [Float])? {
        guard let handle else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var vector = [Float](repeating: 0, count: 512)
        var score: Float = 0
        var box = [Float](repeating: 0, count: 4)
        var landmarks = [Float](repeating: 0, count: 10)
        let result = vector.withUnsafeMutableBufferPointer { out in
            fc_embed_largest(handle, base, UInt32(width), UInt32(height), UInt32(stride),
                             out.baseAddress, 512, &score, &box, &landmarks)
        }
        guard result == 1 else { return nil }
        return (vector, score, box, landmarks)
    }

    func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var a = a, b = b
        return a.withUnsafeMutableBufferPointer { pa in
            b.withUnsafeMutableBufferPointer { pb in
                fc_cosine(pa.baseAddress, pb.baseAddress, 512)
            }
        }
    }
}

// ---------------------------------------------------------------- store

struct FaceIdentity: Codable {
    var name: String
    var embeddings: [[Float]]
}

/// Enrollments on disk: AES-GCM sealed, the key lives in the login Keychain.
final class FaceStore: ObservableObject {
    static let shared = FaceStore()

    @Published private(set) var identities: [FaceIdentity] = []
    @Published private(set) var error: String?

    private let service = "com.nullmoth.SMCNvidiaGPUStatus.face"
    private let account = "faces"

    private var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SMCNvidiaGPUStatus", isDirectory: true)
    }
    private var fileURL: URL { directory.appendingPathComponent("faces.dat") }
    private var keyURL: URL { directory.appendingPathComponent("faces.key") }

    private init() { load() }

    var enrolledCount: Int { identities.reduce(0) { $0 + $1.embeddings.count } }

    private func load() {
        /* The encryption key sits in the login Keychain (generic password for this app). */
        guard let key = loadKey(), let sealed = try? Data(contentsOf: fileURL) else {
            identities = []
            return
        }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let opened = try? AES.GCM.open(box, using: key),
              let decoded = try? JSONDecoder().decode([FaceIdentity].self, from: opened) else {
            identities = []
            error = "Stored face data could not be read; enroll again."
            FaceLog.write("face store: cannot decrypt faces.dat")
            return
        }
        identities = decoded
    }

    private func loadKey() -> SymmetricKey? {
        FaceKeychain.key(account: account, label: "SMCNvidiaGPUStatus face unlock")
    }

    private func save() {
        guard let key = loadKey() else { error = "Could not create the storage key"; return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoded = try JSONEncoder().encode(identities)
            let sealed = try AES.GCM.seal(encoded, using: key)
            guard let combined = sealed.combined else { error = "cannot seal face data"; return }
            /* Plain atomic write: the lock screen scan must be able to read it after a reboot. */
            try combined.write(to: fileURL, options: [.atomic])
            error = nil
        } catch {
            self.error = "cannot save face data: \(error.localizedDescription)"
        }
    }

    /// Add one embedding under a name. Creates the identity when it is new.
    func add(_ vector: [Float], name: String = "Me") {
        addMany([vector], name: name)
    }

    /// Add a batch of embeddings and save once.
    func addMany(_ vectors: [[Float]], name: String = "Me") {
        guard !vectors.isEmpty else { return }
        if let index = identities.firstIndex(where: { $0.name == name }) {
            identities[index].embeddings.append(contentsOf: vectors)
        } else {
            identities.append(FaceIdentity(name: name, embeddings: vectors))
        }
        save()
    }

    func removeAll() {
        identities = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Best match above `threshold`: name and cosine score, or nil.
    func bestMatch(_ vector: [Float], threshold: Float) -> (name: String, score: Float)? {
        var best: (String, Float)?
        for identity in identities {
            for stored in identity.embeddings {
                let score = FaceEngineBox.shared.cosine(vector, stored)
                if score >= (best?.1 ?? -1) { best = (identity.name, score) }
            }
        }
        guard let best, best.1 >= threshold else { return nil }
        return best
    }

    /// Threshold suggested by the pairwise similarity of the enrolled samples (computed in syscore).
    var suggestedThreshold: Float? {
        let vectors = identities.flatMap { $0.embeddings }
        guard vectors.count >= 2 else { return nil }
        let flat = vectors.flatMap { $0 }
        let value = flat.withUnsafeBufferPointer { buffer in
            sc_suggest_threshold(buffer.baseAddress, Int32(vectors.count))
        }
        return value > 0 ? value : nil
    }
}

// ---------------------------------------------------------------- keychain keys

/// 256-bit keys for the sealed files, kept in the login Keychain as generic passwords of this app.
enum FaceKeychain {
    /// Keys are stored as files (not in the Keychain) so macOS never prompts for a password
    /// when the app reads or writes them. Each key is 32 bytes with file mode 0600.
    static let directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SMCNvidiaGPUStatus", isDirectory: true)
        .appendingPathComponent("keys", isDirectory: true)

    /// Read a key; create and store a fresh one on first use. nil only on a disk error.
    static func key(account: String, label: String) -> SymmetricKey? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(account).key")
        if let data = try? Data(contentsOf: file), data.count == 32 {
            return SymmetricKey(data: data)
        }
        let fresh = SymmetricKey(size: .bits256)
        let data = fresh.withUnsafeBytes { Data($0) }
        guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return fresh
    }
}

// ---------------------------------------------------------------- password

/// The login password, AES-GCM sealed on this Mac. Used only to type it on the lock
/// screen after the face matches: macOS has no API to approve a login.
final class PasswordStore {
    static let shared = PasswordStore()
    private let account = "password-key"
    private let label = "SMCNvidiaGPUStatus unlock password"

    private var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SMCNvidiaGPUStatus", isDirectory: true)
            .appendingPathComponent("password.dat")
    }

    var hasPassword: Bool { password() != nil }

    func password() -> String? {
        guard let key = FaceKeychain.key(account: account, label: label),
              let sealed = try? Data(contentsOf: fileURL),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let opened = try? AES.GCM.open(box, using: key) else { return nil }
        return String(data: opened, encoding: .utf8)
    }

    @discardableResult
    func setPassword(_ text: String) -> Bool {
        guard !text.isEmpty, let key = FaceKeychain.key(account: account, label: label) else { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let sealed = try AES.GCM.seal(Data(text.utf8), using: key)
            guard let combined = sealed.combined else { return false }
            try combined.write(to: fileURL, options: [.atomic])
            return true
        } catch { return false }
    }

    func clear() { try? FileManager.default.removeItem(at: fileURL) }
}

// ---------------------------------------------------------------- camera

/// The camera feed. Preview draws straight from this layer; the newest frame is kept as BGRA bytes for
/// the engine.
final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, ObservableObject {
    let previewLayer = AVCaptureVideoPreviewLayer()
    private var session = AVCaptureSession()
    private var output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "face.camera.frames")
    private let processQueue = DispatchQueue(label: "face.camera.process", qos: .userInitiated)
    private let frameLock = NSLock()
    private let stateLock = NSLock()
    private var configured = false
    /// True between start() and stop(); a late permission callback or queued start must respect it.
    private var wanted = false
    /* Keep the newest pixel buffer instead of copying 3.6 MB of pixels on every camera frame. */
    private var lastPixel: CVPixelBuffer?
    /* Uptime of the newest frame; zero means no fresh frame since the last start/restart. */
    private var lastFrameUptime: TimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var lastRebuildUptime: TimeInterval = 0

    @Published private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)

    override init() {
        super.init()
        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.session = session
        prepare(output)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: nil, queue: nil) { [weak self] note in
            self?.sessionWasInterrupted(note)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: nil, queue: nil) { [weak self] note in
            self?.sessionInterruptionEnded(note)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: nil, queue: nil) { [weak self] note in
            self?.sessionRuntimeError(note)
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func prepare(_ videoOutput: AVCaptureVideoDataOutput) {
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
    }

    private func setWanted(_ value: Bool) {
        stateLock.lock()
        wanted = value
        stateLock.unlock()
    }

    private var isWanted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return wanted
    }

    private func clearFrames() {
        frameLock.lock()
        lastPixel = nil
        lastFrameUptime = 0
        frameLock.unlock()
    }

    /// Age of the newest accepted frame, or nil when no frame arrived since start/restart.
    func frameAge() -> TimeInterval? {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard lastFrameUptime > 0 else { return nil }
        return max(0, ProcessInfo.processInfo.systemUptime - lastFrameUptime)
    }

    /// Ask for permission (first time) and start the session off the main thread.
    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        FaceLog.write("camera: start requested, authorization \(status.rawValue)")
        switch status {
        case .authorized:
            setWanted(true)
            queue.async { [weak self] in self?.configureAndRun() }
        case .notDetermined:
            setWanted(true)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                FaceLog.write("camera: access granted=\(granted)")
                DispatchQueue.main.async {
                    self?.authorization = AVCaptureDevice.authorizationStatus(for: .video)
                    if granted {
                        /* Only start if start() was not cancelled while the prompt was open. */
                        if self?.isWanted == true { self?.queue.async { self?.configureAndRun() } }
                    } else {
                        self?.setWanted(false)
                    }
                }
            }
        default:
            setWanted(false)
            authorization = status
            FaceLog.write("camera: no permission (status \(status.rawValue))")
        }
    }

    /// Tear down the old capture session and build a fresh one. Used after wake, camera errors and
    /// watchdogs so a session that is "running" but no longer delivers frames cannot block a scan.
    func restart(reason: String) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            FaceLog.write("camera: restart skipped, authorization \(status.rawValue)")
            start()
            return
        }
        setWanted(true)
        clearFrames()
        FaceLog.write("camera: restart requested (\(reason))")
        queue.async { [weak self] in
            guard let self, self.isWanted else { return }
            self.rebuildAndRun(reason: reason)
        }
    }

    private func configureAndRun() {
        guard isWanted else { return }
        if !configured {
            session.beginConfiguration()
            /* 640x480 is plenty for face detection and much faster on the CPU than 720p. */
            session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .high
            /* The real camera first; OBS virtual camera and iPhone Continuity are not a face. */
            let devices = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .externalUnknown],
                mediaType: .video, position: .unspecified).devices
            let virtualNames = ["obs", "virtual", "continuity", "iphone"]
            let real = devices.filter { device in
                !virtualNames.contains { device.localizedName.lowercased().contains($0) }
            }
            let ordered = real.filter { $0.deviceType == .builtInWideAngleCamera } + real.filter { $0.deviceType != .builtInWideAngleCamera }
            let device = ordered.first ?? AVCaptureDevice.default(for: .video)
            guard let device, let input = try? AVCaptureDeviceInput(device: device) else {
                session.commitConfiguration()
                FaceLog.write("camera: no usable device")
                return
            }
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                FaceLog.write("camera: cannot add input")
                return
            }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                FaceLog.write("camera: cannot add output")
                return
            }
            session.addOutput(output)
            session.commitConfiguration()
            configured = true
            FaceLog.write("camera: configured \(device.localizedName)")
        }
        guard isWanted else { return }
        if !session.isRunning {
            session.startRunning()
            FaceLog.write("camera: session running=\(session.isRunning)")
        }
        /* stop() may have been called while startRunning() was blocking; turn it off again. */
        if !isWanted && session.isRunning {
            session.stopRunning()
            FaceLog.write("camera: session stopped after cancelled start")
        }
    }

    /// Runs on `queue`. The old session is stopped and detached before the new one is configured.
    private func rebuildAndRun(reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        lastRebuildUptime = now
        FaceLog.write("camera: rebuilding session (\(reason))")
        let oldSession = session
        let oldOutput = output
        oldOutput.setSampleBufferDelegate(nil, queue: nil)
        if oldSession.isRunning { oldSession.stopRunning() }
        oldSession.beginConfiguration()
        for input in oldSession.inputs { oldSession.removeInput(input) }
        for removed in oldSession.outputs { oldSession.removeOutput(removed) }
        oldSession.commitConfiguration()
        configured = false

        let freshSession = AVCaptureSession()
        let freshOutput = AVCaptureVideoDataOutput()
        prepare(freshOutput)
        session = freshSession
        output = freshOutput
        clearFrames()
        DispatchQueue.main.async { [weak self] in
            self?.previewLayer.session = freshSession
        }
        guard isWanted else { return }
        configureAndRun()
        FaceLog.write("camera: rebuilt running=\(session.isRunning)")
    }

    private func requestRebuild(reason: String) {
        /* Called on `queue`; debounce bursts of system notifications. */
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRebuildUptime >= 1.0 else { return }
        guard isWanted else { return }
        rebuildAndRun(reason: reason)
    }

    private func sessionWasInterrupted(_ note: Notification) {
        queue.async { [weak self] in
            guard let self, let session = note.object as? AVCaptureSession, session === self.session else { return }
            FaceLog.write("camera: session interrupted")
        }
    }

    private func sessionInterruptionEnded(_ note: Notification) {
        queue.async { [weak self] in
            guard let self, let session = note.object as? AVCaptureSession, session === self.session else { return }
            FaceLog.write("camera: interruption ended")
            self.requestRebuild(reason: "interruption ended")
        }
    }

    private func sessionRuntimeError(_ note: Notification) {
        queue.async { [weak self] in
            guard let self, let session = note.object as? AVCaptureSession, session === self.session else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            FaceLog.write("camera: runtime error \(error?.localizedDescription ?? "unknown")")
            self.requestRebuild(reason: "runtime error")
        }
    }

    func stop() {
        /* Drop desired + retained frame at once so no multi-megabyte buffer stays alive while idle. */
        setWanted(false)
        clearFrames()
        queue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
                FaceLog.write("camera: session stopped running=\(self.session.isRunning)")
            }
        }
    }

    /// Refresh the published permission state (called periodically by the unlock watcher).
    func refreshAuthorization() {
        let current = AVCaptureDevice.authorizationStatus(for: .video)
        if current != authorization { authorization = current }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === self.output, isWanted, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameLock.lock()
        lastPixel = pixel
        lastFrameUptime = ProcessInfo.processInfo.systemUptime
        frameLock.unlock()
    }

    /// Embed the newest frame on a background queue; completion comes back on the main queue.
    /// Requests run one at a time, and each one reads the newest frame available when it starts.
    func embedLatest(completion: @escaping ((vector: [Float], score: Float, box: [Float], landmarks: [Float])?) -> Void) {
        processQueue.async { [weak self] in
            guard let self else { return }
            guard self.isWanted else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.frameLock.lock()
            let pixel = self.lastPixel
            self.frameLock.unlock()
            guard let pixel else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            CVPixelBufferLockBaseAddress(pixel, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let width = CVPixelBufferGetWidth(pixel)
            let height = CVPixelBufferGetHeight(pixel)
            let stride = CVPixelBufferGetBytesPerRow(pixel)
            guard let base = CVPixelBufferGetBaseAddress(pixel) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let result = FaceEngineBox.shared.embed(base: base.assumingMemoryBound(to: UInt8.self),
                                                    width: width, height: height, stride: stride)
            DispatchQueue.main.async { completion(result) }
        }
    }
}

// ---------------------------------------------------------------- enrollment

/// Guided enrollment: nine poses, like Glance, captured automatically when the pose is held.
struct EnrollPose {
    let id: String
    let title: String
    let yaw: Int      // -1 left, 0 centre, +1 right
    let pitch: Int    // -1 up, 0 level, +1 down
    let symbol: String
}

private let enrollPoses: [EnrollPose] = [
    EnrollPose(id: "front", title: "Look straight at the camera", yaw: 0, pitch: 0, symbol: "face.smiling"),
    EnrollPose(id: "left", title: "Turn your head slightly left", yaw: -1, pitch: 0, symbol: "arrow.left"),
    EnrollPose(id: "right", title: "Turn your head slightly right", yaw: 1, pitch: 0, symbol: "arrow.right"),
    EnrollPose(id: "up", title: "Lift your chin slightly", yaw: 0, pitch: -1, symbol: "arrow.up"),
    EnrollPose(id: "down", title: "Lower your chin slightly", yaw: 0, pitch: 1, symbol: "arrow.down"),
    EnrollPose(id: "upLeft", title: "Turn your head to the top left", yaw: -1, pitch: -1, symbol: "arrow.up.left"),
    EnrollPose(id: "upRight", title: "Turn your head to the top right", yaw: 1, pitch: -1, symbol: "arrow.up.right"),
    EnrollPose(id: "downLeft", title: "Turn your head to the bottom left", yaw: -1, pitch: 1, symbol: "arrow.down.left"),
    EnrollPose(id: "downRight", title: "Turn your head to the bottom right", yaw: 1, pitch: 1, symbol: "arrow.down.right"),
]

/// Rough head yaw and pitch from the five landmarks (gaze into the camera).
func headPose(_ landmarks: [Float]) -> (yaw: Float, pitch: Float)? {
    var yaw: Float = 0
    var pitch: Float = 0
    let ok = landmarks.withUnsafeBufferPointer { buffer in
        sc_head_pose(buffer.baseAddress, Int32(buffer.count), &yaw, &pitch)
    }
    return ok != 0 ? (yaw, pitch) : nil
}

/// Whether a live pose matches the target pose (logic in syscore).
private func poseMatches(yaw: Float, pitch: Float, pose: EnrollPose) -> Bool {
    sc_pose_matches(yaw, pitch, Int32(pose.yaw), Int32(pose.pitch)) != 0
}

final class EnrollModel: ObservableObject {
    let camera = CameraFeed()
    @Published var step = 0
    @Published var captured = 0
    @Published var status = "Starting the camera…"
    @Published var busy = false
    @Published var finished = false
    @Published var engineReady = FaceEngineBox.shared.isReady
    @Published var cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    /// 0...1 progress of holding the current pose, for the ring around the preview.
    @Published var holdProgress: Double = 0
    /// Increments on every captured sample, so the view can flash the ring.
    @Published var flash = 0
    @Published var statusIsWarning = false

    private var vectors: [[Float]] = []
    private var timer: Timer?
    private var holdCount = 0
    private var refreshCount = 0
    private var authSink: AnyCancellable?
    /// True only while the enrollment window is open; stale camera callbacks after Cancel are ignored.
    private var active = false

    var currentPose: EnrollPose {
        enrollPoses[min(step, enrollPoses.count - 1)]
    }
    var currentTitle: String { step < enrollPoses.count ? enrollPoses[step].title : "Done" }
    var progress: Double { Double(captured) / Double(enrollPoses.count) }

    init() {
        authSink = camera.$authorization.receive(on: RunLoop.main).sink { [weak self] status in
            self?.cameraAuthorized = (status == .authorized)
            if status == .authorized && self?.active == true && self?.timer == nil { self?.startLoop() }
        }
    }

    func begin() {
        if !engineReady {
            status = FaceEngineBox.shared.loadError ?? "face engine not ready"
            statusIsWarning = true
            return
        }
        active = true
        camera.start()
        if cameraAuthorized { startLoop() }
        status = "Fit your face in the circle. Samples are captured automatically."
    }

    private func startLoop() {
        guard timer == nil, !finished, engineReady else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        active = false
        timer?.invalidate()
        timer = nil
        busy = false
        holdCount = 0
        camera.stop()
    }

    /// Clear the previous session before the enrollment window opens again.
    func reset() {
        stop()
        vectors = []
        step = 0
        captured = 0
        finished = false
        holdProgress = 0
        refreshCount = 0
        flash = 0
        status = "Starting the camera…"
        statusIsWarning = false
        camera.refreshAuthorization()
        cameraAuthorized = camera.authorization == .authorized
    }

    /// Re-check the camera permission (after the user comes back from System Settings).
    func retryCamera() {
        camera.start()
        camera.refreshAuthorization()
        cameraAuthorized = camera.authorization == .authorized
        if cameraAuthorized { startLoop() }
    }

    private func tick() {
        refreshCount += 1
        if refreshCount % 6 == 0 { camera.refreshAuthorization() }
        guard active, !busy, !finished, step < enrollPoses.count else { return }
        busy = true
        camera.embedLatest { [weak self] result in
            guard let self else { return }
            self.busy = false
            guard self.active, !self.finished, self.step < enrollPoses.count else { return }
            self.handle(result)
        }
    }

    private func handle(_ result: (vector: [Float], score: Float, box: [Float], landmarks: [Float])?) {
        let pose = currentPose
        guard let result else {
            holdCount = 0
            holdProgress = 0
            status = "No face detected — look at the camera."
            statusIsWarning = false
            return
        }
        let width = result.box[2] - result.box[0]
        let height = result.box[3] - result.box[1]
        guard width > 70, height > 90 else {
            holdCount = 0
            holdProgress = 0
            status = "Too far away — come closer to the camera."
            statusIsWarning = false
            return
        }
        guard let yawPitch = headPose(result.landmarks), poseMatches(yaw: yawPitch.yaw, pitch: yawPitch.pitch, pose: pose) else {
            holdCount = 0
            holdProgress = 0
            status = pose.title + "."
            statusIsWarning = false
            return
        }
        holdCount += 1
        holdProgress = min(1.0, Double(holdCount) / 2.0)
        if holdCount >= 2 {
            capture(result)
        } else {
            status = "Hold still…"
            statusIsWarning = false
        }
    }

    /// Manual capture for the current pose (fallback when pose detection is too strict).
    func captureManual() {
        guard active, !busy, !finished, step < enrollPoses.count, cameraAuthorized else { return }
        busy = true
        status = "Reading your face…"
        camera.embedLatest { [weak self] result in
            guard let self else { return }
            self.busy = false
            guard self.active else { return }
            guard let result else {
                self.status = "No face found. Move a little closer and try again."
                self.statusIsWarning = true
                return
            }
            let width = result.box[2] - result.box[0]
            let height = result.box[3] - result.box[1]
            guard width > 70, height > 90 else {
                self.status = "Too far away. Come closer to the camera."
                self.statusIsWarning = true
                return
            }
            self.capture(result)
        }
    }

    private func capture(_ result: (vector: [Float], score: Float, box: [Float], landmarks: [Float])) {
        vectors.append(result.vector)
        captured = vectors.count
        print("enroll: captured pose \(currentPose.id) (\(captured)/\(enrollPoses.count))")
        holdCount = 0
        holdProgress = 0
        flash += 1
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        step += 1
        if step >= enrollPoses.count {
            FaceStore.shared.addMany(vectors)
            finished = true
            status = "Saved \(vectors.count) face samples."
            statusIsWarning = false
            timer?.invalidate()
            timer = nil
            camera.stop()
        } else {
            status = "Captured. Next: \(enrollPoses[step].title.lowercased())."
            statusIsWarning = false
        }
    }
}

/// The camera preview layer as a SwiftUI view.
private struct CameraPreview: NSViewRepresentable {
    let feed: CameraFeed

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        feed.previewLayer.frame = view.bounds
        feed.previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        feed.previewLayer.videoGravity = .resizeAspectFill
        view.layer?.addSublayer(feed.previewLayer)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        feed.previewLayer.frame = view.bounds
    }
}

struct EnrollView: View {
    @ObservedObject var model: EnrollModel
    var onClose: () -> Void = {}

    private let ink = Color.white
    private let green = Color(red: 0.24, green: 0.88, blue: 0.47)

    var body: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 14)
            if model.finished {
                doneView
            } else if !model.engineReady {
                engineMissingView
            } else if !model.cameraAuthorized {
                permissionView
            } else {
                captureView
            }
            Spacer(minLength: 14)
            footer
        }
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .frame(width: 460, height: 620)
        .panelGlass()
        .environment(\.colorScheme, .dark)
        .onAppear { model.begin() }
        /* Stopping is done by the window controller on close; onDisappear also fires when the Liquid glass
         * switch rebuilds the hosting view while the window is still open. */
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text(model.finished ? "Face saved" : "Set up Face Unlock")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(ink)
            Text("Nine quick poses. Hold each one for a moment and it is captured automatically. The image is never stored — only 512 numbers per sample, encrypted on this Mac.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 380)
        }
    }

    private var captureView: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.6))
                    .frame(width: 252, height: 252)
                CameraPreview(feed: model.camera)
                    .frame(width: 240, height: 240)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.12), lineWidth: 1))
                /* Base ring. */
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 5)
                    .frame(width: 240, height: 240)
                /* Completed-pose progress. */
                Circle()
                    .trim(from: 0, to: model.progress)
                    .stroke(green, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .frame(width: 240, height: 240)
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.25), value: model.progress)
                /* Hold ring for the current pose. */
                if model.holdProgress > 0 {
                    Circle()
                        .trim(from: 0, to: model.holdProgress)
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .frame(width: 228, height: 228)
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.2), value: model.holdProgress)
                }
                /* Direction chevron over the preview. */
                Image(systemName: model.currentPose.symbol)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.15), lineWidth: 1))
                    .offset(y: 92)
                    .opacity(model.currentPose.id == "front" ? 0 : 1)
                /* Capture flash. */
                Circle()
                    .stroke(green, lineWidth: 4)
                    .frame(width: 240, height: 240)
                    .scaleEffect(1.06)
                    .opacity(model.flash > 0 ? 0.9 : 0)
                    .animation(.easeOut(duration: 0.45), value: model.flash)
            }
            .frame(height: 266)

            VStack(spacing: 6) {
                Text(model.currentTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(model.status)
                    .font(.system(size: 11))
                    .foregroundStyle(model.statusIsWarning ? .orange : .white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(minHeight: 30, alignment: .top)
            }

            /* Step dots. */
            HStack(spacing: 7) {
                ForEach(0..<enrollPoses.count, id: \.self) { index in
                    Circle()
                        .fill(index < model.captured ? green : (index == model.step ? Color.white.opacity(0.95) : Color.white.opacity(0.22)))
                        .frame(width: index == model.step ? 8 : 6, height: index == model.step ? 8 : 6)
                        .animation(.easeInOut(duration: 0.2), value: model.captured)
                }
            }
            Text("\(model.captured) of \(enrollPoses.count) samples")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .monospacedDigit()
        }
    }

    private var doneView: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(green.opacity(0.16))
                    .frame(width: 120, height: 120)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 62, weight: .semibold))
                    .foregroundStyle(green)
            }
            Text("\(model.captured) samples enrolled")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ink)
            Text("Face unlock is ready. Save your login password in Settings so the lock screen can be unlocked after a match.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
        }
        .frame(maxHeight: .infinity)
    }

    private var permissionView: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill")
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.8))
            Text("Camera access is needed")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ink)
            Text("Allow this app under Privacy & Security → Camera, then come back and try again.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300)
            HStack(spacing: 8) {
                Button("Open Camera Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .glassButton(prominent: true)
                Button("Try again") { model.retryCamera() }
                    .glassButton()
            }
            .controlSize(.regular)
            .font(.system(size: 11))
        }
        .frame(maxHeight: .infinity)
    }

    private var engineMissingView: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(FaceEngineBox.shared.loadError ?? "Face engine not ready")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack {
            if !model.finished && model.cameraAuthorized && model.engineReady {
                Button("Capture now") { model.captureManual() }
                    .disabled(model.busy)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
            }
            Spacer()
            if model.finished {
                Button("Done") { onClose() }
                    .keyboardShortcut(.defaultAction)
                    .glassButton(prominent: true)
                    .font(.system(size: 11))
            } else {
                Button("Cancel") { onClose() }
                    .keyboardShortcut(.cancelAction)
                    .glassButton()
                    .font(.system(size: 11))
            }
        }
        .controlSize(.regular)
        .frame(height: 28)
    }
}

// ---------------------------------------------------------------- PAM (sudo)

/// Unix socket that answers the PAM module for sudo: /tmp/smcnvidia-faceauth-<uid>.sock, mode 0600.
/// A client must belong to the same user, ask with "AUTH <uid>", and gets OK or NO after the scan.
final class FaceAuthServer: ObservableObject {
    static let shared = FaceAuthServer()
    @Published private(set) var listening = false

    private let defaults = UserDefaults.standard

    private static let callback: @convention(c) (Int32, UnsafeMutableRawPointer?) -> Int32 = { uid, ctx in
        guard let ctx = ctx else { return 0 }
        let server = Unmanaged<FaceAuthServer>.fromOpaque(ctx).takeUnretainedValue()
        return server.approve(uid: uid)
    }

    var enabled: Bool {
        get { defaults.bool(forKey: "pamFaceEnabled") }
        set {
            defaults.set(newValue, forKey: "pamFaceEnabled")
            if newValue { open() } else { stop() }
        }
    }

    var socketPath: String { "/tmp/smcnvidia-faceauth-\(getuid()).sock" }

    func start() { if enabled { open() } }

    private func open() {
        guard !listening else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let ok = socketPath.withCString { path in
            sc_pam_server_start(path, Self.callback, context)
        }
        if ok != 0 {
            listening = true
            FaceLog.write("pam server: listening on \(socketPath)")
        } else {
            FaceLog.write("pam server: failed to start")
        }
    }

    private func stop() {
        guard listening || sc_pam_server_listening() != 0 else { return }
        sc_pam_server_stop()
        listening = false
        unlink(socketPath)
        FaceLog.write("pam server: stopped")
    }

    /// Called from the Rust server thread: ask the UI on the main thread and wait for the scan result.
    fileprivate func approve(uid: Int32) -> Int32 {
        let semaphore = DispatchSemaphore(value: 0)
        var approved = false
        DispatchQueue.main.async {
            FaceUnlockController.shared.verifyForPAM { ok in
                approved = ok
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + 7.0)
        FaceLog.write("pam server: answered \(approved ? "OK" : "NO")")
        return approved ? 1 : 0
    }
}

/// Borderless panel that can become key and closes on Escape, like the dashboard panel.
final class EnrollGlassWindow: NSWindow {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

final class EnrollWindowController {
    static let shared = EnrollWindowController()
    static let contentSize = NSSize(width: 460, height: 620)
    private let model = EnrollModel()
    private var window: EnrollGlassWindow?
    private var hosting: NSHostingView<EnrollView>?

    func open() {
        model.reset()
        if window == nil {
            let panel = EnrollGlassWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.center()
            panel.onEscape = { [weak self] in self?.close() }
            let hosting = NSHostingView(rootView: EnrollView(model: model) { [weak self] in self?.close() })
            hosting.frame = NSRect(origin: .zero, size: Self.contentSize)
            self.hosting = hosting
            panel.contentView = LiquidGlassHost.wrap(hosting, size: Self.contentSize,
                                                    radius: CGFloat(GlassTuning.shared.radius),
                                                    surface: .panel) ?? hosting
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Called when the Liquid glass switch flips while the enrollment window is open.
    func reinstallSheet() {
        guard let window, window.isVisible, let hosting else { return }
        hosting.removeConstraints(hosting.constraints)
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.frame = NSRect(origin: .zero, size: Self.contentSize)
        window.contentView = LiquidGlassHost.wrap(hosting, size: Self.contentSize,
                                                  radius: CGFloat(GlassTuning.shared.radius),
                                                  surface: .panel) ?? hosting
        window.makeKey()
    }

    func close() {
        /* Closing the window must stop the camera at once: onDisappear does not fire for an ordered-out
         * hosting view, which kept the camera running after Cancel. */
        model.stop()
        window?.orderOut(nil)
    }
}

// ---------------------------------------------------------------- lock screen unlock

/// Watches for the lock screen, scans the camera with the face engine, and types the stored password
/// when the face matches two frames in a row. Needs Accessibility to post the key events.
final class FaceUnlockController: ObservableObject {
    static let shared = FaceUnlockController()

    enum State: Equatable { case idle, scanning, unlocked, timedOut }

    @Published private(set) var state: State = .idle
    @Published private(set) var accessibilityTrusted = AXIsProcessTrusted()
    @Published private(set) var screenLocked = false
    @Published private(set) var lastScore: Float = 0
    @Published private(set) var cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized

    /// Liveness: the head must move a little during the scan (a still photo cannot). Decided in syscore.
    var livenessEnabled: Bool {
        get { defaults.object(forKey: "faceLivenessEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "faceLivenessEnabled"); objectWillChange.send() }
    }
    private var livenessOK = false
    private var livenessWaitLogged = false

    private let camera = CameraFeed()
    private let defaults = UserDefaults.standard
    private var scanTimer: Timer?
    private var hits = 0
    private var polls = 0
    private var started = false
    private var pamCompletion: ((Bool) -> Void)?
    private var pollLimit = FaceUnlockController.maxPolls
    private var polling = false
    private var generation = 0
    private var lastScanEnd = Date.distantPast
    private var scanDeadline = Date.distantFuture
    private var typedAttempts = 0
    private var pollStartedAt: Date?
    private var scanActivity: NSObjectProtocol?
    private var scanStartedAt = Date.distantPast
    private var lastCameraRestart = Date.distantPast
    private var cameraRestarts = 0
    private var sleeping = false
    private var displayAsleep = false
    private var wakeReadyAt = Date.distantPast
    private var forceCameraRebuild = false

    private static let pollInterval = 0.2
    static let maxPolls = 100            // 100 × 0.2 s = 20 s, then the camera goes off and retries later
    private static let pamMaxPolls = 25  // 25 × 0.2 s = 5 s; must stay below the PAM module's socket timeout
    private static let livenessFallbackPolls = 8
    private static let frameTimeout: TimeInterval = 1.5
    private static let cameraStartGrace: TimeInterval = 2.5
    private static let cameraRestartGap: TimeInterval = 2.0
    private static let wakeDelay: TimeInterval = 1.5
    private static let maxTypeAttempts = 3

    var enabled: Bool {
        get { defaults.bool(forKey: "faceUnlockEnabled") }
        set {
            defaults.set(newValue, forKey: "faceUnlockEnabled")
            objectWillChange.send()
            if newValue && !AXIsProcessTrusted() { requestAccessibility() }
            if newValue && !PasswordStore.shared.hasPassword {
                FaceNotify.post(title: "Save your login password",
                                body: "Face unlock needs the login password stored to sign you in after a match.",
                                id: "face.password")
            }
            if newValue { requestCameraIfNeeded() }
            if !newValue {
                finishPAM(false)
                stopScan()
                if state != .idle { state = .idle }
                NotchHUDController.shared.hideImmediately()
            }
        }
    }

    /// Ask for Camera once while the user is unlocked (never first on the lock screen).
    private func requestCameraIfNeeded() {
        guard enabled else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            DispatchQueue.main.async {
                self?.cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            }
        }
    }

    /// Cosine threshold; 0.42 fits w600k_mbf (same person ≈ 0.5–0.8, other person ≈ 0.0–0.3).
    var threshold: Double {
        get { defaults.object(forKey: "faceUnlockThreshold") as? Double ?? 0.42 }
        set { defaults.set(min(0.75, max(0.25, newValue)), forKey: "faceUnlockThreshold"); objectWillChange.send() }
    }

    /// Everything needed to unlock is in place.
    var canUnlock: Bool {
        enabled && FaceEngineBox.shared.isReady && FaceStore.shared.enrolledCount > 0 && PasswordStore.shared.hasPassword
    }

    /// Call once at launch. Safe to call again.
    func start() {
        guard !started else { return }
        started = true
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(didLock), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        center.addObserver(self, selector: #selector(didUnlock), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        FaceAuthServer.shared.start()
        FaceLog.write("controller start: enabled=\(enabled) engine=\(FaceEngineBox.shared.isReady) enrolled=\(FaceStore.shared.enrolledCount) password=\(PasswordStore.shared.hasPassword) trusted=\(AXIsProcessTrusted()) locked=\(isScreenLocked())")
        requestCameraIfNeeded()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        tick()
        if isScreenLocked() { didLock(Notification(name: Notification.Name("com.apple.screenIsLocked"))) }
    }

    /// Called when the app quits: stop the camera and the scan timer at once.
    func shutdown() {
        stopScan()
        NotchHUDController.shared.hideImmediately()
    }

    /// Open System Settings → Privacy & Security → Camera.
    func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Check that the camera is allowed; ask once when the choice was never made.
    private func cameraIsReady() -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraAuthorized = (status == .authorized)
        if status == .authorized { return true }
        if status == .notDetermined { camera.start() }
        FaceLog.write("scan skipped: camera authorization \(status.rawValue)")
        return false
    }

    private func tick() {
        let trusted = AXIsProcessTrusted()
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
            FaceLog.write("accessibility trusted=\(trusted)")
            if !trusted {
                FaceNotify.post(title: "Face unlock needs Accessibility",
                                body: "Allow Accessibility so the app can type your password on the lock screen.",
                                id: "face.accessibility")
            }
        }
        let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        if cameraStatus != cameraAuthorized {
            cameraAuthorized = cameraStatus
            if !cameraStatus {
                FaceNotify.post(title: "Face unlock needs Camera",
                                body: "Allow Camera for SMCNvidiaGPUStatus so face unlock can scan.",
                                id: "face.camera")
            }
        }
        if scanTimer != nil { camera.refreshAuthorization() }
        let locked = isScreenLocked()
        if locked != screenLocked {
            screenLocked = locked
            FaceLog.write("tick: screenLocked=\(locked) state=\(state)")
        }
        /* The lock/unlock notifications can be missed or can race the session state: the tick is the
         * safety net in both directions. It also stops the camera whenever the screen is not locked. */
        if !locked {
            /* Only a lock-screen scan is stopped here. A sudo (PAM) scan runs while the screen is unlocked
             * and must not be cancelled by this tick. */
            if pamCompletion == nil && (state != .idle || scanTimer != nil) {
                FaceLog.write("tick: screen unlocked, stopping state=\(state)")
                handleUnlocked()
            }
            return
        }
        if locked && state == .idle && canUnlock && trusted && scanTimer == nil && !sleeping && !displayAsleep
            && Date() >= wakeReadyAt
            && Date().timeIntervalSince(lastScanEnd) >= 2.0 {
            beginScan()
        }
    }

    private func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    @objc private func didLock(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.didLock(note) }; return }
        screenLocked = true
        let trusted = AXIsProcessTrusted()
        FaceLog.write("lock event: enabled=\(enabled) engine=\(FaceEngineBox.shared.isReady) enrolled=\(FaceStore.shared.enrolledCount) password=\(PasswordStore.shared.hasPassword) trusted=\(trusted) camera=\(cameraAuthorized)")
        guard canUnlock, trusted, !sleeping, !displayAsleep, Date() >= wakeReadyAt else { return }
        if scanTimer == nil { beginScan() }
    }

    @objc private func didUnlock(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.didUnlock(note) }; return }
        /* The unlock note can arrive while the lock transition is still running; trust the session
         * state, not the notification alone, or a fresh scan is killed right after it starts. */
        if isScreenLocked() {
            FaceLog.write("unlock event ignored: screen is still locked")
            return
        }
        FaceLog.write("unlock event: state=\(state)")
        if pamCompletion != nil { return }
        handleUnlocked()
    }

    private func handleUnlocked() {
        guard pamCompletion == nil else { return }
        let wasBusy = state != .idle || scanTimer != nil
        screenLocked = false
        if state != .idle { state = .idle }
        stopScan()
        if wasBusy { NotchHUDController.shared.hideImmediately() }
    }

    @objc private func willSleep(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.willSleep(note) }; return }
        FaceLog.write("sleep event: state=\(state) locked=\(isScreenLocked())")
        sleeping = true
        displayAsleep = true
        finishPAM(false)
        if state != .idle || scanTimer != nil { stopScan() }
        state = .idle
        lastScanEnd = .distantPast
        NotchHUDController.shared.hideImmediately()
        forceCameraRebuild = true
    }

    @objc private func didWake(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.didWake(note) }; return }
        sleeping = false
        displayAsleep = false
        forceCameraRebuild = true
        wakeReadyAt = Date().addingTimeInterval(Self.wakeDelay)
        lastScanEnd = .distantPast
        finishPAM(false)
        if state != .idle || scanTimer != nil { stopScan() }
        state = .idle
        NotchHUDController.shared.hideImmediately()
        FaceLog.write("wake event: locked=\(isScreenLocked())")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeDelay) { [weak self] in
            guard let self, !self.sleeping else { return }
            self.wakeReadyAt = .distantPast
            if self.isScreenLocked() { self.didLock(note) } else { self.didUnlock(note) }
        }
    }

    @objc private func screensDidSleep(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.screensDidSleep(note) }; return }
        FaceLog.write("display sleep event: state=\(state) locked=\(isScreenLocked())")
        displayAsleep = true
        if state != .idle || scanTimer != nil {
            finishPAM(false)
            stopScan()
            state = .idle
            lastScanEnd = .distantPast
            NotchHUDController.shared.hideImmediately()
        }
        forceCameraRebuild = true
    }

    @objc private func screensDidWake(_ note: Notification) {
        if !Thread.isMainThread { DispatchQueue.main.async { [weak self] in self?.screensDidWake(note) }; return }
        FaceLog.write("display wake event: locked=\(isScreenLocked()) state=\(state)")
        displayAsleep = false
        forceCameraRebuild = true
        lastScanEnd = .distantPast
        guard isScreenLocked(), canUnlock, AXIsProcessTrusted(), !sleeping, Date() >= wakeReadyAt else { return }
        if scanTimer == nil { didLock(note) }
    }

    /// Ask macOS for Accessibility (System Settings → Privacy & Security → Accessibility).
    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        accessibilityTrusted = AXIsProcessTrusted()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func beginScan() {
        guard scanTimer == nil, !sleeping, !displayAsleep, Date() >= wakeReadyAt else { return }
        guard canUnlock, AXIsProcessTrusted() else { return }
        guard cameraIsReady() else { return }
        generation &+= 1
        polling = false
        pollStartedAt = nil
        hits = 0
        polls = 0
        typedAttempts = 0
        cameraRestarts = 0
        lastCameraRestart = .distantPast
        pollLimit = Self.maxPolls
        scanDeadline = Date().addingTimeInterval(20.0)
        scanStartedAt = Date()
        lastScore = 0
        sc_liveness_reset()
        livenessOK = false
        livenessWaitLogged = false
        state = .scanning
        beginScanActivity()
        FaceLog.write("scan start: threshold \(String(format: "%.2f", threshold)) rebuild=\(forceCameraRebuild)")
        NotchHUDController.shared.scanning(title: "Unlocking…", detail: "Look at the camera", locked: true)
        if forceCameraRebuild {
            forceCameraRebuild = false
            lastCameraRestart = Date()
            camera.restart(reason: "scan start after wake/display")
        } else {
            camera.start()
        }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
    }

    private func beginScanActivity() {
        guard scanActivity == nil else { return }
        scanActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                             reason: "Face unlock scan")
    }

    private func endScanActivity() {
        guard let activity = scanActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        scanActivity = nil
    }

    private func stopScan() {
        if scanTimer != nil { FaceLog.write("scan stop") }
        generation &+= 1
        polling = false
        pollStartedAt = nil
        scanTimer?.invalidate()
        scanTimer = nil
        endScanActivity()
        camera.stop()
    }

    /// Answer a sudo (PAM) request: scan for a few seconds and report whether the face matched.
    /// Does not type anything; the PAM module only needs a yes or no.
    func verifyForPAM(completion: @escaping (Bool) -> Void) {
        guard FaceEngineBox.shared.isReady, FaceStore.shared.enrolledCount > 0 else {
            FaceLog.write("pam: refused (engine or enrollment missing)")
            completion(false)
            return
        }
        guard scanTimer == nil, !isScreenLocked() else {
            FaceLog.write("pam: refused (scan busy or screen locked)")
            completion(false)
            return
        }
        screenLocked = false
        guard cameraIsReady() else {
            FaceLog.write("pam: refused (camera not authorized)")
            completion(false)
            return
        }
        FaceLog.write("pam: scan start")
        generation &+= 1
        polling = false
        pollStartedAt = nil
        pamCompletion = completion
        hits = 0
        polls = 0
        cameraRestarts = 0
        lastCameraRestart = .distantPast
        pollLimit = Self.pamMaxPolls
        scanDeadline = Date().addingTimeInterval(5.0)
        scanStartedAt = Date()
        lastScore = 0
        sc_liveness_reset()
        livenessOK = false
        livenessWaitLogged = false
        state = .scanning
        beginScanActivity()
        NotchHUDController.shared.scanning(title: "Approving sudo", detail: "Look at the camera", locked: false)
        if forceCameraRebuild {
            forceCameraRebuild = false
            lastCameraRestart = Date()
            camera.restart(reason: "pam scan after wake/display")
        } else {
            camera.start()
        }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
    }

    private func finishPAM(_ ok: Bool) {
        guard let completion = pamCompletion else { return }
        pamCompletion = nil
        completion(ok)
    }

    private func scanTimedOut() {
        let wasPAM = pamCompletion != nil
        state = .timedOut
        NotchHUDController.shared.finish(success: false)
        finishPAM(false)
        stopScan()
        lastScanEnd = Date()
        guard !wasPAM else { return }
        /* Still locked and nobody opened the Mac yet: try again after a short pause. */
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, !self.sleeping, Date() >= self.wakeReadyAt,
                  self.screenLocked, self.state == .timedOut, self.canUnlock,
                  AXIsProcessTrusted() else { return }
            self.state = .idle
            self.tick()
        }
    }

    /// Restart the camera when it stops producing fresh frames during a scan.
    private func checkCameraHealth() {
        let now = Date()
        let age = camera.frameAge()
        let stale: Bool
        if let age {
            stale = age > Self.frameTimeout
        } else {
            stale = now.timeIntervalSince(scanStartedAt) > Self.cameraStartGrace
        }
        guard stale, now.timeIntervalSince(lastCameraRestart) >= Self.cameraRestartGap else { return }
        lastCameraRestart = now
        cameraRestarts += 1
        let detail = age.map { String(format: "frame age %.1fs", $0) } ?? "no frame"
        FaceLog.write("camera watchdog: \(detail), restart #\(cameraRestarts)")
        camera.restart(reason: "watchdog (\(detail))")
    }

    private func poll() {
        guard state == .scanning, scanTimer != nil else { return }
        if polling {
            if let started = pollStartedAt, Date().timeIntervalSince(started) > 3.0 {
                FaceLog.write("poll watchdog: poll stuck for 3s, resetting")
                polling = false
                pollStartedAt = nil
            } else {
                return
            }
        }
        polls += 1
        if polls > pollLimit || Date() >= scanDeadline {
            FaceLog.write("scan deadline reached (\(polls - 1) polls)")
            scanTimedOut()
            return
        }
        checkCameraHealth()
        polling = true
        pollStartedAt = Date()
        let gen = generation
        camera.embedLatest { [weak self] result in
            guard let self else { return }
            self.polling = false
            self.pollStartedAt = nil
            guard gen == self.generation, self.state == .scanning else { return }
            guard let result else {
                self.hits = 0
                self.lastScore = 0
                FaceLog.write("poll \(self.polls): no face")
                return
            }
            if self.livenessEnabled {
                let moved = result.landmarks.withUnsafeBufferPointer { buffer in
                    sc_liveness_update(buffer.baseAddress, Int32(buffer.count))
                }
                if moved != 0 { self.livenessOK = true }
            }
            let nearest = FaceStore.shared.bestMatch(result.vector, threshold: 0)
            let score = nearest?.score ?? -1
            self.lastScore = score
            FaceLog.write("poll \(self.polls): face, score \(String(format: "%.3f", score))\(self.livenessEnabled ? (self.livenessOK ? " liveness ok" : " liveness waiting") : "")")
            if nearest != nil && score >= Float(self.threshold) {
                self.hits += 1
                if self.hits >= 2 && self.livenessEnabled && !self.livenessOK {
                    if self.polls >= Self.livenessFallbackPolls {
                        self.livenessOK = true
                        FaceLog.write("liveness: timed out, accepting the matched face")
                    } else {
                        if !self.livenessWaitLogged {
                            self.livenessWaitLogged = true
                            FaceLog.write("liveness: matched face, waiting for a slight head movement")
                        }
                        return
                    }
                }
                if self.hits >= 2 && self.pamCompletion != nil {
                    FaceLog.write("pam: matched, score \(String(format: "%.3f", score))")
                    self.state = .idle
                    NotchHUDController.shared.finish(success: true)
                    self.stopScan()
                    self.finishPAM(true)
                    return
                }
                if self.hits >= 2 {
                    self.state = .unlocked
                    NotchHUDController.shared.finish(success: true)
                    self.stopScan()
                    self.typePassword()
                }
            } else {
                self.hits = 0
            }
        }
    }

    /// Type the stored login password and Return. Retries once if the screen is still locked after a
    /// moment (the lock screen can drop events right after it wakes).
    private func typePassword() {
        guard let password = PasswordStore.shared.password() else {
            FaceLog.write("matched: but no stored password")
            return
        }
        typedAttempts += 1
        let attempt = typedAttempts
        let typed = type(password)
        FaceLog.write("matched: password typed=\(typed), length \(password.count), attempt \(attempt)/\(Self.maxTypeAttempts)")
        guard attempt < Self.maxTypeAttempts else { return }
        let delay: TimeInterval = attempt == 1 ? 1.4 : 2.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.state == .unlocked, self.isScreenLocked(), self.typedAttempts == attempt else { return }
            FaceLog.write("still locked after attempt \(attempt); retrying")
            self.typePassword()
        }
    }

    /// Type text on the lock screen as key events, then Return. Needs Accessibility; refuses otherwise.
    @discardableResult
    func type(_ text: String) -> Bool {
        guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        for character in text {
            let units = Array(String(character).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.post(tap: .cghidEventTap)
            }
            usleep(12_000)
        }
        usleep(30_000)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: down)?.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Headless scan check (`--face-scan-test`): scan for `seconds`, write one score line per poll to `path`.
    /// Never types anything; exits the app when done.
    func runScanTest(seconds: TimeInterval, path: String) {
        let camera = CameraFeed()
        let engineReady = FaceEngineBox.shared.isReady
        write(path, "scan test: \(Int(seconds)) s, enabled \(enabled), enrolled \(FaceStore.shared.enrolledCount), engine \(engineReady), accessibility \(AXIsProcessTrusted()), threshold \(String(format: "%.2f", threshold))\n", replace: true)
        if !engineReady {
            write(path, "engine not ready: \(FaceEngineBox.shared.loadError ?? "unknown")\n", replace: false)
            _exit(1)
        }
        camera.start()
        let deadline = Date().addingTimeInterval(seconds)
        var polls = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard Date() < deadline else {
                timer.invalidate()
                camera.stop()
                self?.write(path, "done, \(polls) polls\n", replace: false)
                fflush(nil)
                _exit(0)
            }
            polls += 1
            let index = polls
            camera.embedLatest { result in
                guard let self else { return }
                if let result {
                    let match = FaceStore.shared.bestMatch(result.vector, threshold: 0)
                    let score = match?.score ?? -1
                    self.write(path, "poll \(index): face, nearest \(String(format: "%.3f", score))\n", replace: false)
                } else {
                    self.write(path, "poll \(index): no face\n", replace: false)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func write(_ path: String, _ line: String, replace: Bool) {
        if replace { try? line.write(toFile: path, atomically: true, encoding: .utf8); return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
