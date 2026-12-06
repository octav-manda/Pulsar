import AVFoundation
import os
import PulseCore
import QuartzCore
import UIKit

/// Front camera (face) and, in finger mode, the back main camera with the torch on (fingertip),
/// both at 30 fps in one AVCaptureMultiCamSession. Every frame is reduced to mean RGB values;
/// nothing is stored or sent.
///
/// Threading:
/// - `sessionQueue`: configuration, torch, exposure, watchdog timer, notification observers.
/// - `frontQueue` / `backQueue`: sample buffer delegates (face / finger processing state).
/// - `shared` (unfair lock): the little state that crosses queues (torch intent, blink window,
///   exposure lock, frame counters).
/// - Public methods may be called from any thread (AppModel calls them on the main actor).
final class CaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum SetupError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// How well the fingertip covers the back lens.
    enum FingerCover: Sendable, Equatable { case none, partial, full }

    let store: SampleStore
    let frontOnly: Bool
    let session: AVCaptureSession
    let frontPreview: AVCaptureVideoPreviewLayer
    let backPreview: AVCaptureVideoPreviewLayer?

    /// Called on the main queue. Messages are short, plain English for the user; the technical
    /// reason goes to `Log`.
    var onError: ((String) -> Void)?
    var onReady: (() -> Void)?

    /// Technical description of the back camera, for logs only.
    var backInfo: String { shared.withLock { $0.backInfo } }
    var torchWorks: Bool { shared.withLock { $0.torchWorks } }
    /// Latest fingertip cover state (finger mode).
    var fingerCover: FingerCover { shared.withLock { $0.fingerCover } }
    /// True while the red channel of the fingertip image is clipping (too bright to see a pulse).
    var fingerClipping: Bool { shared.withLock { $0.fingerClipping } }

    // Devices: written once in configure() on sessionQueue before the session starts; read
    // elsewhere only after that (or on sessionQueue).
    private var front: AVCaptureDevice?
    private var back: AVCaptureDevice?
    private let frontOut = AVCaptureVideoDataOutput()
    private let backOut = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "pulsar.session")
    private let frontQueue = DispatchQueue(label: "pulsar.front", qos: .userInitiated)
    private let backQueue = DispatchQueue(label: "pulsar.back", qos: .userInitiated)
    /// Front TrueDepth depth maps (face relief), when the phone has one and it fits the session.
    private let depthOut = AVCaptureDepthDataOutput()
    private let depthQueue = DispatchQueue(label: "pulsar.depth", qos: .utility)
    private var useDepth = false // set in configure() before the session starts

    // sessionQueue only.
    private var observers: [NSObjectProtocol] = []
    private var kvo: [NSKeyValueObservation] = []
    private var watchdog: DispatchSourceTimer?
    private var torchLevel: Float = 1.0
    private var customExposure = false
    private var torchUnavailableSince: Double?
    private var torchErrorSent = false
    private var lastStatsLog = 0.0
    private var limitLogged = false

    // frontQueue only.
    private let faceExtractor = FaceRegionsExtractor()
    private var faceTracked = false
    private var frontFrameNo = 0
    private var lastSkinInfo = ""

    // depthQueue only.
    private var depthFrameNo = 0
    private var depthInfoLogged = false
    private var lastReliefLog = 0.0

    // backQueue only.
    private var lastCover = FingerCover.none
    private var lastCoverLog = -Double.infinity
    private var clipWhileLockedLogged = false

    private struct Shared {
        var stopped = false
        var errorSent = false
        var backInfo = "-"
        var torchWorks = false
        var torchWanted = false
        /// The finger signal is disturbed until this host time (torch blink + settling).
        var blinkUntil = 0.0
        var exposureLocked = false
        var exposureLockRequested: Bool?
        var adjusting = false
        var nextAdjustAt = 0.0
        var fingerCover = FingerCover.none
        var fingerClipping = false
        var frontFrames = 0, backFrames = 0, frontDrops = 0, backDrops = 0
        var dropReasons: [String: Int] = [:]
        /// Latest face box in front-video pixels (top-left origin), for the depth thread.
        var faceBox: CGRect?
        var faceBoxT = 0.0
        var videoW = 0.0, videoH = 0.0
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    init(store: SampleStore, frontOnly: Bool) {
        self.store = store
        self.frontOnly = frontOnly
        if frontOnly {
            let s = AVCaptureSession()
            session = s
            frontPreview = AVCaptureVideoPreviewLayer(session: s)
            backPreview = nil
        } else {
            let s = AVCaptureMultiCamSession()
            session = s
            frontPreview = AVCaptureVideoPreviewLayer(sessionWithNoConnection: s)
            backPreview = AVCaptureVideoPreviewLayer(sessionWithNoConnection: s)
        }
        frontPreview.videoGravity = .resizeAspectFill
        backPreview?.videoGravity = .resizeAspectFill
        super.init()
    }

    static var multiCamSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    // MARK: - Lifecycle

    func start() {
        sessionQueue.async { [self] in
            do {
                try configure()
                observe()
                session.startRunning()
                guard session.isRunning else {
                    throw SetupError.message("Couldn't start the cameras. Please try again.")
                        .logged("session did not start running")
                }
                // Frame duration must be set after the session has settled on the formats.
                for d in [front, back].compactMap({ $0 }) {
                    do { try lockFrameRate(d) } catch { Log.error("camera: frame rate lock failed for \(d.localizedName): \(error)") }
                }
                if !frontOnly {
                    shared.withLock { $0.torchWanted = true }
                    let ok = applyTorch(true)
                    shared.withLock { $0.torchWorks = ok }
                    guard ok else {
                        throw SetupError.message("The flashlight won't turn on while both cameras are in use on this iPhone. Try Chest or Wearable mode.")
                            .logged("torch failed to start in multi-cam session")
                    }
                }
                startWatchdog()
                let fd = front.map { CMVideoFormatDescriptionGetDimensions($0.activeFormat.formatDescription) }
                Log.info("camera: started (\(frontOnly ? "front only" : "front + back")) · front \(fd.map { "\($0.width)×\($0.height)" } ?? "-") · back: \(backInfo)")
                if !shared.withLock({ $0.stopped }) { DispatchQueue.main.async { self.onReady?() } }
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? "Couldn't start the cameras."
                if !(error is SetupError) { Log.error("camera: setup failed: \(error)") }
                sendError(msg)
            }
        }
    }

    func stop() {
        shared.withLock { $0.stopped = true; $0.torchWanted = false }
        let s = session
        sessionQueue.async { [self] in
            watchdog?.cancel()
            watchdog = nil
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            kvo.forEach { $0.invalidate() }
            kvo.removeAll()
            if let b = back, b.hasTorch, (try? b.lockForConfiguration()) != nil {
                if b.torchMode != .off { b.torchMode = .off }
                b.unlockForConfiguration()
            }
            if s.isRunning { s.stopRunning() }
            logStats(final: true)
        }
    }

    /// Torch on/off for the blink challenge (finger mode). The torch comes back at the level the
    /// exposure controller chose.
    func setTorch(_ on: Bool) {
        let now = CACurrentMediaTime()
        let stopped = shared.withLock { s -> Bool in
            guard !s.stopped else { return true } // a late "on" must not relight a stopped camera
            s.torchWanted = on
            // Off: the finger signal is disturbed until the torch is back on and settled.
            s.blinkUntil = on ? now + 0.8 : .infinity
            return false
        }
        guard !stopped, !frontOnly else { return }
        sessionQueue.async { [self] in
            guard !shared.withLock({ $0.stopped }) else { return }
            if !applyTorch(on) { Log.error("torch: blink \(on ? "on" : "off") failed") }
        }
    }

    /// Locks exposure, white balance and focus once the user is in position, so the camera's
    /// automatic corrections cannot swallow the < 1 % pulse changes. On the back camera a custom
    /// exposure chosen by the finger controller already acts as a lock and is kept either way.
    func lockExposure(_ lock: Bool) {
        let changed = shared.withLock { s -> Bool in
            s.exposureLocked = lock // stops the finger controller immediately
            guard s.exposureLockRequested != lock else { return false }
            s.exposureLockRequested = lock
            return true
        }
        guard changed else { return }
        sessionQueue.async { [self] in
            for d in [front, back].compactMap({ $0 }) {
                do { try d.lockForConfiguration() } catch { Log.error("camera: lock config failed: \(error)"); continue }
                let keepCustom = d === back && customExposure
                if lock {
                    if !keepCustom, d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                    if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
                    if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                } else {
                    if !keepCustom, d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                    if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                }
                d.unlockForConfiguration()
            }
            if lock, let b = back {
                Log.info(String(format: "camera: locked · back ISO %.0f, %@, torch %.2f%@", b.iso, durText(b.exposureDuration.seconds),
                                torchLevel, customExposure ? " (custom exposure)" : ""))
            } else {
                Log.info("camera: exposure \(lock ? "locked" : "unlocked")")
            }
        }
    }

    // MARK: - Configuration

    /// Probe only (logs): can the front TrueDepth camera (colour + depth) run together with the back
    /// camera on this phone, and which depth formats does it offer? Decides whether a face-relief
    /// liveness check is possible without giving up the finger camera.
    private func logDepthSupport() {
        let disc = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera],
                                                    mediaType: .video, position: .unspecified)
        guard let td = disc.devices.first(where: { $0.deviceType == .builtInTrueDepthCamera }) else {
            Log.info("depth probe: no TrueDepth camera"); return
        }
        let sets = disc.supportedMultiCamDeviceSets
        let withBack = sets.contains { set in set.contains(td) && set.contains { $0.position == .back && $0.deviceType == .builtInWideAngleCamera } }
        let mcFormats = td.formats.filter { $0.isMultiCamSupported && !$0.supportedDepthDataFormats.isEmpty }
        let desc = mcFormats.prefix(4).map { f -> String in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let dd = f.supportedDepthDataFormats.map { CMVideoFormatDescriptionGetDimensions($0.formatDescription) }
                .map { "\($0.width)×\($0.height)" }.joined(separator: "/")
            return "\(d.width)×\(d.height)→depth \(dd)"
        }.joined(separator: ", ")
        Log.info("depth probe: TrueDepth + back camera together: \(withBack ? "YES" : "NO") · multi-cam formats with depth: \(mcFormats.count) [\(desc)] · sets \(sets.count)")
    }

    private func configure() throws {
        logDepthSupport()
        // Front camera: the TrueDepth module when it can run with the back camera (same selfie
        // sensor for colour, plus a depth map for the face-relief check); else the plain front camera.
        let td = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        var tdOK = td != nil
        if !frontOnly, let td, let b0 = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            tdOK = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera], mediaType: .video,
                                                    position: .unspecified).supportedMultiCamDeviceSets
                .contains { $0.contains(td) && $0.contains(b0) }
        }
        guard let f = (tdOK ? td : nil) ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw SetupError.message("Couldn't find the front camera.").logged("no front camera")
        }
        front = f
        useDepth = f.deviceType == .builtInTrueDepthCamera
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if frontOnly {
            session.sessionPreset = .inputPriority
            let fIn = try AVCaptureDeviceInput(device: f)
            guard session.canAddInput(fIn) else {
                throw SetupError.message("Couldn't start the front camera.").logged("canAddInput(front) == false")
            }
            session.addInput(fIn)
            if (try? pickFormat(f, multiCam: false, minWidth: 1280, minHeight: 720, needDepth: useDepth)) == nil {
                useDepth = false
                if (try? pickFormat(f, multiCam: false, minWidth: 1280, minHeight: 720)) == nil { try pickFormat(f, multiCam: false) }
            }
            try addOutput(frontOut, queue: frontQueue)
            if let c = frontOut.connection(with: .video) { orient(c) }
            if useDepth {
                if session.canAddOutput(depthOut) {
                    session.addOutput(depthOut)
                    setUpDepthOutput(depthOut.connection(with: .depthData), like: frontOut.connection(with: .video))
                } else { useDepth = false; Log.error("depth: canAddOutput refused, continuing without") }
            }
            if let c = frontPreview.connection { orient(c) }
            shared.withLock { $0.backInfo = "unused" }
            return
        }

        let camsBusy = "Couldn't start the cameras. Please try again."
        guard let ms = session as? AVCaptureMultiCamSession, AVCaptureMultiCamSession.isMultiCamSupported else {
            throw SetupError.message("This iPhone can't use the front and back cameras at the same time. Try Chest or Wearable mode.")
                .logged("multi-cam not supported")
        }
        guard let b = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw SetupError.message("Couldn't find the main back camera.").logged("no back wide-angle camera")
        }
        back = b
        let pairOK = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera], mediaType: .video,
                                                      position: .unspecified).supportedMultiCamDeviceSets
            .contains { $0.contains(f) && $0.contains(b) }
        guard pairOK else {
            throw SetupError.message("This iPhone can't use the front and back cameras at the same time. Try Chest or Wearable mode.")
                .logged("front + back wide not in supportedMultiCamDeviceSets")
        }

        let fIn = try AVCaptureDeviceInput(device: f)
        let bIn = try AVCaptureDeviceInput(device: b)
        guard ms.canAddInput(fIn), ms.canAddInput(bIn) else {
            throw SetupError.message(camsBusy).logged("canAddInput failed (front/back)")
        }
        ms.addInputWithNoConnections(fIn)
        ms.addInputWithNoConnections(bIn)
        // Tell the multi-cam budget we only need 30 fps, so hardwareCost is computed for that.
        fIn.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30)
        bIn.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30)
        // Front camera at 720p when the multi-cam budget allows: 4× more skin pixels per face region
        // (less sensor noise) and steadier landmarks. Falls back to 640×480.
        try pickFormat(b, multiCam: true)
        if (try? pickFormat(f, multiCam: true, minWidth: 1280, minHeight: 720, needDepth: useDepth)) == nil || ms.hardwareCost > 0.9 {
            Log.info(String(format: "camera: front 720p%@ not affordable (hwCost %.2f), using 640×480", useDepth ? " + depth" : "", ms.hardwareCost))
            if (try? pickFormat(f, multiCam: true, needDepth: useDepth)) == nil { useDepth = false; try pickFormat(f, multiCam: true) }
        }

        for (out, q) in [(frontOut, frontQueue), (backOut, backQueue)] {
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: q)
            guard ms.canAddOutput(out) else { throw SetupError.message(camsBusy).logged("canAddOutput failed") }
            ms.addOutputWithNoConnections(out)
        }
        guard let fPort = fIn.ports(for: .video, sourceDeviceType: f.deviceType, sourceDevicePosition: .front).first,
              let bPort = bIn.ports(for: .video, sourceDeviceType: b.deviceType, sourceDevicePosition: .back).first else {
            throw SetupError.message(camsBusy).logged("no video ports on camera inputs")
        }
        let conns = [AVCaptureConnection(inputPorts: [fPort], output: frontOut),
                     AVCaptureConnection(inputPorts: [bPort], output: backOut)]
        for c in conns {
            guard ms.canAddConnection(c) else { throw SetupError.message(camsBusy).logged("canAddConnection(data output) failed") }
            ms.addConnection(c)
            orient(c)
        }
        if useDepth {
            // Depth is optional: any refusal just turns the relief check off for this session.
            if ms.canAddOutput(depthOut) {
                ms.addOutputWithNoConnections(depthOut)
                if let dPort = fIn.ports(for: .depthData, sourceDeviceType: f.deviceType, sourceDevicePosition: .front).first {
                    let dc = AVCaptureConnection(inputPorts: [dPort], output: depthOut)
                    if ms.canAddConnection(dc) { ms.addConnection(dc); setUpDepthOutput(dc, like: conns[0]) }
                    else { useDepth = false; Log.error("depth: connection refused, continuing without") }
                } else { useDepth = false; Log.error("depth: no depth port, continuing without") }
            } else { useDepth = false; Log.error("depth: canAddOutput refused, continuing without") }
        }
        if let bp = backPreview {
            let fpc = AVCaptureConnection(inputPort: fPort, videoPreviewLayer: frontPreview)
            let bpc = AVCaptureConnection(inputPort: bPort, videoPreviewLayer: bp)
            for c in [fpc, bpc] {
                if ms.canAddConnection(c) { ms.addConnection(c); orient(c) } else { Log.error("camera: preview connection refused") }
            }
        }
        if ms.hardwareCost > 1.0 || ms.systemPressureCost > 1.0 {
            throw SetupError.message(camsBusy)
                .logged(String(format: "multi-cam too expensive: hardwareCost %.2f systemPressureCost %.2f", ms.hardwareCost, ms.systemPressureCost))
        }
        let dims = CMVideoFormatDescriptionGetDimensions(b.activeFormat.formatDescription)
        let info = String(format: "%@ · %d×%d · torch %@ · custom exposure %@ · ISO %.0f–%.0f · hwCost %.2f · depth %@",
                          b.localizedName, dims.width, dims.height, b.hasTorch ? "yes" : "no",
                          b.isExposureModeSupported(.custom) ? "yes" : "no", b.activeFormat.minISO, b.activeFormat.maxISO, ms.hardwareCost,
                          useDepth ? "on" : "off")
        shared.withLock { $0.backInfo = info }
    }

    private func addOutput(_ out: AVCaptureVideoDataOutput, queue: DispatchQueue) throws {
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(out) else {
            throw SetupError.message("Couldn't start the front camera.").logged("canAddOutput(front) == false")
        }
        session.addOutput(out)
    }

    /// Smallest format of at least 640×480 that does 30 fps (and multi-cam when needed). Also turns
    /// off processing that changes brightness frame to frame (video HDR, low-light boost).
    private func pickFormat(_ d: AVCaptureDevice, multiCam: Bool, minWidth: Int32 = 640, minHeight: Int32 = 480, needDepth: Bool = false) throws {
        let ok = d.formats.filter { fmt in
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            return (!multiCam || fmt.isMultiCamSupported)
                && (!needDepth || !fmt.supportedDepthDataFormats.isEmpty)
                && dims.width >= minWidth && dims.height >= minHeight
                && fmt.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        guard let best = ok.min(by: {
            let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
            return Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height)
        }) else {
            throw SetupError.message("Couldn't start the cameras.").logged("no 30 fps ≥640×480 format for \(d.localizedName) (multiCam \(multiCam))")
        }
        try d.lockForConfiguration()
        d.activeFormat = best
        if best.isVideoHDRSupported {
            d.automaticallyAdjustsVideoHDREnabled = false
            d.isVideoHDREnabled = false
        }
        if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = false }
        if needDepth {
            // Depth in metres, about 320 px wide: plenty for the face shape, cheap to process.
            let isDepth: (AVCaptureDevice.Format) -> Bool = {
                let t = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return t == kCVPixelFormatType_DepthFloat32 || t == kCVPixelFormatType_DepthFloat16
            }
            let width: (AVCaptureDevice.Format) -> Int32 = { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width }
            let cands = best.supportedDepthDataFormats
            let pool = cands.contains(where: isDepth) ? cands.filter(isDepth) : cands
            if let df = pool.min(by: { abs(width($0) - 320) < abs(width($1) - 320) }) {
                d.activeDepthDataFormat = df
                // 15 depth frames/s is enough for shape and halves the depth work.
                if df.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 15 && $0.maxFrameRate >= 15 }) {
                    d.activeDepthDataMinFrameDuration = CMTime(value: 1, timescale: 15)
                }
            }
        }
        d.unlockForConfiguration()
    }

    private func lockFrameRate(_ d: AVCaptureDevice) throws {
        try d.lockForConfiguration()
        let fps = CMTime(value: 1, timescale: 30)
        d.activeVideoMinFrameDuration = fps
        d.activeVideoMaxFrameDuration = fps
        d.unlockForConfiguration()
    }

    /// Depth maps rotated and mirrored like the colour frames, so a face box maps across by scaling.
    private func setUpDepthOutput(_ c: AVCaptureConnection?, like video: AVCaptureConnection?) {
        depthOut.isFilteringEnabled = true // fills holes and smooths temporally
        depthOut.alwaysDiscardsLateDepthData = true
        depthOut.setDelegate(self, callbackQueue: depthQueue)
        guard let c else { return }
        if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        if c.isVideoMirroringSupported, let v = video {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = v.isVideoMirrored
        }
    }

    private func orient(_ c: AVCaptureConnection) {
        if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
    }

    /// sessionQueue only.
    @discardableResult
    private func applyTorch(_ on: Bool) -> Bool {
        guard let b = back, b.hasTorch else { return false }
        do {
            try b.lockForConfiguration()
            defer { b.unlockForConfiguration() }
            if on {
                guard b.isTorchAvailable else {
                    Log.error("torch: unavailable (thermal state \(thermalName(ProcessInfo.processInfo.thermalState)))")
                    return false
                }
                do {
                    try b.setTorchModeOn(level: max(0.05, min(1, torchLevel)))
                } catch {
                    // The allowed maximum drops when the phone is warm: take whatever is allowed.
                    Log.error("torch: level \(torchLevel) refused (\(error)); using max available")
                    try b.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                    torchLevel = max(0.05, min(1, b.torchLevel))
                }
            } else if b.torchMode != .off {
                b.torchMode = .off
            }
            return true
        } catch {
            Log.error("torch: \(on ? "on" : "off") failed: \(error)")
            return false
        }
    }

    // MARK: - Finger exposure controller (sessionQueue)

    /// Scales the back camera's light by `factor` (linear sensor units).
    /// Darkening: ISO first (less gain costs no photons), then torch down to 0.5 (less heat), then
    /// exposure time, then torch down to 0.3. Brightening: exposure time, torch, then ISO.
    private func adjustFingerExposure(factor: Double, r: Double, clip: Double) {
        defer { shared.withLock { $0.adjusting = false } }
        // Re-check at execution time: lockExposure(true), a blink or stop() may have been queued
        // between the frame's decision and now.
        let allowed = shared.withLock { s in
            !s.stopped && !s.exposureLocked && s.torchWanted && CACurrentMediaTime() >= s.blinkUntil
        }
        guard allowed, let b = back else { return }
        let fmt = b.activeFormat
        let customOK = b.isExposureModeSupported(.custom)
        let minISO = Double(fmt.minISO), maxISO = min(Double(fmt.maxISO), 800)
        let minDur = max(fmt.minExposureDuration.seconds, 1.0 / 4000)
        let maxDur = min(fmt.maxExposureDuration.seconds, 1.0 / 30)
        let iso0 = Double(b.iso), dur0 = b.exposureDuration.seconds, torch0 = Double(torchLevel)
        var iso = iso0, dur = dur0, torch = torch0
        var rest = factor

        func scale(_ v: inout Double, lo: Double, hi: Double) {
            guard v > 0 else { return }
            let nv = min(hi, max(lo, v * rest))
            rest /= nv / v
            v = nv
        }
        if factor < 1 {
            if customOK { scale(&iso, lo: minISO, hi: maxISO) }
            let torchFloor = min(torch, 0.5)
            scale(&torch, lo: torchFloor, hi: 1)
            if customOK { scale(&dur, lo: minDur, hi: maxDur) }
            scale(&torch, lo: 0.3, hi: 1)
        } else {
            if customOK { scale(&dur, lo: minDur, hi: maxDur) }
            scale(&torch, lo: 0.3, hi: 1)
            if customOK { scale(&iso, lo: minISO, hi: maxISO) }
        }
        let expChanged = customOK && (abs(iso - iso0) / iso0 > 0.02 || abs(dur - dur0) / dur0 > 0.02 || !customExposure)
        let torchChanged = abs(torch - torch0) > 0.01
        guard expChanged || torchChanged else {
            if !limitLogged {
                limitLogged = true
                Log.info(String(format: "finger exposure: at limit (R %.0f, clip %.0f%%, ISO %.0f, %@, torch %.2f)",
                                r, clip * 100, iso0, durText(dur0), torch0))
            }
            return
        }
        limitLogged = false
        do {
            try b.lockForConfiguration()
            defer { b.unlockForConfiguration() }
            if expChanged {
                b.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: Float(iso), completionHandler: nil)
                customExposure = true
            }
            if torchChanged {
                if b.isTorchAvailable {
                    do {
                        try b.setTorchModeOn(level: Float(torch))
                        torchLevel = Float(torch) // only remember levels that were applied
                    } catch {
                        Log.error("torch: level change to \(torch) failed: \(error)")
                    }
                } else {
                    Log.error("torch: level change skipped, torch unavailable")
                }
            }
        } catch {
            Log.error("finger exposure: lockForConfiguration failed: \(error)")
            return
        }
        Log.info(String(format: "finger exposure: R %.0f clip %.0f%% → ×%.2f · ISO %.0f→%.0f · %@→%@ · torch %.2f→%.2f",
                        r, clip * 100, factor, iso0, iso, durText(dur0), durText(dur), torch0, torch))
    }

    private func durText(_ s: Double) -> String { s > 0 ? String(format: "1/%.0f s", 1 / s) : "?" }

    // MARK: - Watchdogs and notifications (sessionQueue)

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.watchdogTick() }
        t.resume()
        watchdog = t
        lastStatsLog = CACurrentMediaTime()
    }

    private func watchdogTick() {
        let now = CACurrentMediaTime()
        if now - lastStatsLog >= 5 { logStats(final: false) }
        guard !frontOnly, let b = back, b.hasTorch else { return }
        let (wanted, stopped) = shared.withLock { ($0.torchWanted && now >= $0.blinkUntil, $0.stopped) }
        guard wanted, !stopped, !b.isTorchActive else { torchUnavailableSince = nil; return }
        if b.isTorchAvailable {
            let ok = applyTorch(true)
            Log.error("torch watchdog: torch was off outside a blink (thermal \(thermalName(ProcessInfo.processInfo.thermalState))); turned it back on: \(ok ? "ok" : "failed")")
        }
        let since = torchUnavailableSince ?? now
        torchUnavailableSince = since
        if now - since >= 4, !torchErrorSent {
            torchErrorSent = true
            Log.error("torch watchdog: torch unavailable for \(Int(now - since)) s (available \(b.isTorchAvailable))")
            sendError("The flashlight turned off, probably because the phone got too warm. Let it cool down and try again.")
        }
    }

    private func logStats(final: Bool) {
        let now = CACurrentMediaTime()
        let dt = max(0.001, now - lastStatsLog)
        lastStatsLog = now
        let s = shared.withLock { s -> Shared in
            let copy = s
            s.frontFrames = 0; s.backFrames = 0; s.frontDrops = 0; s.backDrops = 0; s.dropReasons = [:]
            return copy
        }
        guard s.frontFrames + s.backFrames + s.frontDrops + s.backDrops > 0 else { return }
        var line = String(format: "camera fps: front %.1f", Double(s.frontFrames) / dt)
        if !frontOnly { line += String(format: " · back %.1f", Double(s.backFrames) / dt) }
        line += " · dropped front \(s.frontDrops)" + (frontOnly ? "" : " back \(s.backDrops)")
        if !s.dropReasons.isEmpty { line += " (" + s.dropReasons.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")" }
        if final { line += " [final]" }
        let slow = Double(s.frontFrames) / dt < 25 || (!frontOnly && Double(s.backFrames) / dt < 25)
        if slow && !final { Log.error(line) } else { Log.info(line) }
    }

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            let err = n.userInfo?[AVCaptureSessionErrorKey] as? AVError
            Log.error("camera runtime error: \(err.map { "\($0.code.rawValue) \($0.localizedDescription)" } ?? "unknown")")
            self?.sendError("The camera stopped unexpectedly. Please try again.")
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] n in
            let raw = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            let reason = raw.flatMap { AVCaptureSession.InterruptionReason(rawValue: $0) }
            Log.error("camera interrupted: reason \(raw.map(String.init) ?? "nil") \(reason.map { "\($0)" } ?? "")")
            let msg: String
            switch reason {
            case .videoDeviceInUseByAnotherClient, .audioDeviceInUseByAnotherClient:
                msg = "Another app is using the camera. Close it and try again."
            case .videoDeviceNotAvailableWithMultipleForegroundApps:
                msg = "The camera can't be used in Split View or Slide Over."
            case .videoDeviceNotAvailableDueToSystemPressure:
                msg = "The camera stopped because the phone is too warm. Let it cool down and try again."
            case .videoDeviceNotAvailableInBackground:
                msg = "The camera stopped because the app left the screen."
            default:
                msg = "The camera was interrupted. Please try again."
            }
            self?.sendError(msg)
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
            Log.info("camera interruption ended")
        })
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            let st = ProcessInfo.processInfo.thermalState
            let torch = self?.back.map { String(format: " · torch active %@, max level ok %@", $0.isTorchActive ? "yes" : "no",
                                                $0.isTorchAvailable ? "yes" : "no") } ?? ""
            Log.info("thermal state: \(thermalName(st))\(torch)")
        })
        for d in [front, back].compactMap({ $0 }) {
            let name = d.position == .front ? "front" : "back"
            kvo.append(d.observe(\.systemPressureState, options: [.new]) { dev, _ in
                let p = dev.systemPressureState
                Log.info("camera \(name) system pressure: \(p.level.rawValue) factors \(p.factors.rawValue)")
            })
        }
    }

    /// Sends one user-facing error (the first one wins) unless the engine was stopped.
    private func sendError(_ msg: String) {
        let send = shared.withLock { s -> Bool in
            guard !s.stopped, !s.errorSent else { return false }
            s.errorSent = true
            return true
        }
        guard send else { return }
        DispatchQueue.main.async { self.onError?(msg) }
    }

    // MARK: - Frames

    private func hostTime(_ sb: CMSampleBuffer) -> Double {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        return CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()).seconds
    }

    private func hostTime(_ pts: CMTime) -> Double {
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        return CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()).seconds
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let isBack = output === backOut
        let stopped = shared.withLock { s -> Bool in
            if isBack { s.backFrames += 1 } else { s.frontFrames += 1 }
            return s.stopped
        }
        guard !stopped, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = hostTime(sb)
        if isBack { processFinger(pb, t: t) } else { processFace(pb, t: t) }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = (CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String) ?? "unknown"
        let isBack = output === backOut
        shared.withLock { s in
            if isBack { s.backDrops += 1 } else { s.frontDrops += 1 }
            s.dropReasons[(isBack ? "back " : "front ") + reason, default: 0] += 1
        }
    }

    /// backQueue only.
    private func processFinger(_ pb: CVPixelBuffer, t: Double) {
        guard let st = FrameMath.fingerStats(pb) else { return }
        let cover: FingerCover
        // Full: (almost) every grid cell shows light through skin. The torch sits beside the lens,
        // so a brightness gradient across the finger is normal; only a large spread means a gap.
        if st.redCells >= st.cells - 2 && st.cellCV < 0.5 { cover = .full }
        else if st.redCells >= st.cells / 3 || st.isRed { cover = .partial }
        else { cover = .none }
        let clipping = st.clipFraction > 0.05 || st.r > 240
        store.addFinger(RGBSample(t: t, r: st.r, g: st.g, b: st.b), covered: cover == .full)

        if cover != lastCover && t - lastCoverLog >= 1 {
            lastCoverLog = t
            Log.info(String(format: "finger: %@ (R %.0f G %.0f B %.0f · red cells %d/%d · cell CV %.2f · clip %.0f%%)",
                            "\(cover)", st.r, st.g, st.b, st.redCells, st.cells, st.cellCV, st.clipFraction * 100))
            lastCover = cover
        }

        // Exposure control: keep R roughly 150–220 with at most ~12 % clipped pixels, so the pulse has
        // headroom. Every change is a step in the signal that disturbs the live pulse reading, so the
        // band is wide, steps are small and changes are spaced out (tested on an iPhone 14 Plus: a
        // narrow band with a 2 % clip limit kept hunting, because pixels next to the torch always clip a
        // little). Only while the finger is on the lens, not while locked, not during a blink.
        let inBand = st.r >= 150 && st.r <= 220 && st.clipFraction <= 0.12
        let reddish = cover != .none || (st.clipFraction > 0.3 && st.r > 1.15 * st.g)
        let now = CACurrentMediaTime()
        let decision = shared.withLock { s -> (go: Bool, locked: Bool) in
            s.fingerCover = cover
            s.fingerClipping = clipping
            guard reddish, !inBand, !s.stopped, s.torchWanted, now >= s.blinkUntil + 0.3 else { return (false, s.exposureLocked) }
            guard !s.exposureLocked else { return (false, true) }
            guard !s.adjusting, now >= s.nextAdjustAt else { return (false, false) }
            s.adjusting = true
            s.nextAdjustAt = now + 1.0 // let the new exposure settle and the pulse show before judging again
            return (true, false)
        }
        if decision.locked {
            if clipping && cover != .none && !clipWhileLockedLogged {
                clipWhileLockedLogged = true
                Log.error(String(format: "finger: red channel clipping while exposure is locked (R %.0f, clip %.0f%%)", st.r, st.clipFraction * 100))
            }
        } else {
            clipWhileLockedLogged = false
        }
        guard decision.go else { return }
        // Aim low: finger pressure often changes after the lock and pushes red up (14 Plus: 185→240).
        let target = 182.0
        let byMean = min(1.3, max(0.6, pow(target / max(st.r, 1), 1.6)))
        // Clipped pixels hide how bright the image really is: real clipping must darken.
        let factor = st.clipFraction > 0.4 ? 0.5 : (st.clipFraction > 0.12 ? min(0.8, byMean) : byMean)
        let r = st.r, clip = st.clipFraction
        sessionQueue.async { [self] in adjustFingerExposure(factor: factor, r: r, clip: clip) }
    }

    /// frontQueue only.
    private func processFace(_ pb: CVPixelBuffer, t: Double) {
        store.noteFrontFrame(t)
        frontFrameNo += 1
        let out = faceExtractor.process(pb, t: t)
        if useDepth {
            let w = Double(CVPixelBufferGetWidth(pb)), h = Double(CVPixelBufferGetHeight(pb))
            shared.withLock { s in s.faceBox = out?.faceBox; s.faceBoxT = t; s.videoW = w; s.videoH = h }
        }
        if (out != nil) != faceTracked {
            faceTracked = out != nil
            Log.info(faceTracked ? "face: tracking (box \(out.map { "\(Int($0.faceBox.width))×\(Int($0.faceBox.height))" } ?? "-"))" : "face: lost")
        }
        if frontFrameNo % 90 == 0 {
            let info = faceExtractor.skinModelInfo
            if info != lastSkinInfo {
                lastSkinInfo = info
                Log.info("face skin model: \(info)")
            }
        }
        guard let out, let c = out.combined else { return }
        store.addFace(c, regions: out.regions)
    }
}

extension CaptureEngine: AVCaptureDepthDataOutputDelegate {
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime,
                         connection: AVCaptureConnection) {
        processDepth(depthData, t: hostTime(timestamp), mirrored: connection.isVideoMirrored)
    }

    /// depthQueue only. Every 3rd depth frame (~5/s): depth over the inner face box → FaceRelief.
    fileprivate func processDepth(_ data: AVDepthData, t: Double, mirrored: Bool) {
        depthFrameNo += 1
        guard depthFrameNo % 3 == 0 else { return }
        let (box, bt, vw, vh, stopped) = shared.withLock { ($0.faceBox, $0.faceBoxT, $0.videoW, $0.videoH, $0.stopped) }
        guard !stopped, let box, abs(t - bt) < 0.3, vw > 0, vh > 0 else { return }
        let d = data.depthDataType == kCVPixelFormatType_DepthFloat32 ? data : data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = d.depthDataMap
        guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), rb = CVPixelBufferGetBytesPerRow(map)
        let frontMirrored = frontOut.connections.first?.isVideoMirrored ?? false
        if !depthInfoLogged {
            depthInfoLogged = true
            Log.info("depth: map \(w)×\(h) · video \(Int(vw))×\(Int(vh)) · mirrored depth \(mirrored) video \(frontMirrored)")
        }
        // Same orientation is required for the box to map by scaling (both are rotated to portrait).
        guard (w > h) == (vw > vh) else { return }
        let sx = Double(w) / vw, sy = Double(h) / vh
        // Inner face: central 60 % of the width, 15–85 % of the height (no hair, ears or background).
        let x0 = max(0, Int((box.minX + 0.2 * box.width) * sx)), x1 = min(w - 1, Int((box.maxX - 0.2 * box.width) * sx))
        let y0 = max(0, Int((box.minY + 0.15 * box.height) * sy)), y1 = min(h - 1, Int((box.maxY - 0.15 * box.height) * sy))
        guard x1 - x0 >= 8, y1 - y0 >= 8 else { return }
        let step = max(1, (x1 - x0) / 40)
        var xs: [Double] = [], ys: [Double] = [], zs: [Double] = []
        var total = 0
        for y in stride(from: y0, through: y1, by: step) {
            let row = base.advanced(by: y * rb).assumingMemoryBound(to: Float32.self)
            for x in stride(from: x0, through: x1, by: step) {
                total += 1
                let z = Double(row[x])
                if z.isFinite && z > 0.1 && z < 2 { xs.append(Double(x)); ys.append(Double(y)); zs.append(z) }
            }
        }
        guard total > 0 else { return }
        let valid = Double(zs.count) / Double(total)
        guard let r = FaceRelief.measure(x: xs, y: ys, z: zs) else { return }
        store.addRelief(ReliefSample(t: t, relief: r, valid: valid))
        if t - lastReliefLog >= 3 {
            lastReliefLog = t
            Log.info(String(format: "depth: face relief %.1f mm · valid %.0f%% · distance %.0f cm", r * 1000, valid * 100, DSP.median(zs) * 100))
        }
    }
}

private func thermalName(_ s: ProcessInfo.ThermalState) -> String {
    switch s {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

private extension CaptureEngine.SetupError {
    /// Logs the technical reason next to the friendly message.
    func logged(_ technical: String) -> Self {
        Log.error("camera setup: \(technical)")
        return self
    }
}

enum FrameMath {
    struct FingerStats {
        var r: Double, g: Double, b: Double
        /// Fraction of sampled pixels with R ≥ 250.
        var clipFraction: Double
        /// Coefficient of variation of the cell mean R over the grid (spatial uniformity).
        var cellCV: Double
        /// Cells whose colour is clearly "light through a fingertip" (red-dominant, not dark).
        var redCells: Int
        var cells: Int
        /// The whole-area mean passes the classic covered test.
        var isRed: Bool
    }

    /// Fingertip statistics over the central 80 % of a BGRA frame, on a 4×4 grid, sampling every
    /// 4th pixel. No allocations.
    static func fingerStats(_ pb: CVPixelBuffer, grid: Int = 4, step: Int = 4) -> FingerStats? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let x0 = w / 10, x1 = w - w / 10, y0 = h / 10, y1 = h - h / 10
        let cw = (x1 - x0) / grid, ch = (y1 - y0) / grid
        guard cw >= step, ch >= step else { return nil }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var tr = 0, tg = 0, tb = 0, tn = 0, clip = 0
        var redCells = 0
        var sumCell = 0.0, sumCell2 = 0.0
        for gy in 0..<grid {
            for gx in 0..<grid {
                var sr = 0, sg = 0, sb = 0, n = 0
                var y = y0 + gy * ch
                let ye = y + ch, xs = x0 + gx * cw, xe = xs + cw
                while y < ye {
                    let row = p + y * stride
                    var x = xs
                    while x < xe {
                        let px = row + x * 4 // B G R A
                        let r = Int(px[2])
                        sb += Int(px[0]); sg += Int(px[1]); sr += r
                        if r >= 250 { clip += 1 }
                        n += 1
                        x += step
                    }
                    y += step
                }
                guard n > 0 else { continue }
                let mr = Double(sr) / Double(n), mg = Double(sg) / Double(n), mb = Double(sb) / Double(n)
                if mr > 45 && mr > 1.4 * mg && mr > 1.4 * mb { redCells += 1 }
                sumCell += mr; sumCell2 += mr * mr
                tr += sr; tg += sg; tb += sb; tn += n
            }
        }
        guard tn > 0 else { return nil }
        let cells = grid * grid
        let d = Double(tn)
        let r = Double(tr) / d, g = Double(tg) / d, b = Double(tb) / d
        let mean = sumCell / Double(cells)
        let varc = max(0, sumCell2 / Double(cells) - mean * mean)
        let cv = mean > 1 ? varc.squareRoot() / mean : 1
        return FingerStats(r: r, g: g, b: b, clipFraction: Double(clip) / d, cellCV: cv, redCells: redCells, cells: cells,
                           isRed: r > 60 && r > 1.6 * g && r > 1.6 * b)
    }

    /// Mean R, G, B over a rectangle of a BGRA buffer, sampling every `step` pixels.
    static func meanRGB(_ pb: CVPixelBuffer, _ rect: CGRect, step: Int) -> (r: Double, g: Double, b: Double, n: Double)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let x0 = max(0, Int(rect.minX)), x1 = min(w, Int(rect.maxX))
        let y0 = max(0, Int(rect.minY)), y1 = min(h, Int(rect.maxY))
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var sr = 0, sg = 0, sb = 0, n = 0
        var y = y0
        while y < y1 {
            let row = p + y * stride
            var x = x0
            while x < x1 {
                let px = row + x * 4 // B G R A
                sb += Int(px[0]); sg += Int(px[1]); sr += Int(px[2])
                n += 1
                x += step
            }
            y += step
        }
        guard n > 0 else { return nil }
        let d = Double(n)
        return (Double(sr) / d, Double(sg) / d, Double(sb) / d, d)
    }
}
