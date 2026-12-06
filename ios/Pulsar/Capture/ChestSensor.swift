import AVFoundation
import CoreMotion
import PulseCore
import QuartzCore

/// Chest mode: the phone's bottom edge pressed on the chest. The bottom microphone hears the heart
/// sounds, the accelerometer feels the chest wall move (seismocardiography), and the bottom speaker
/// plays a random 8-tone code that must show up in the recording at the right time.
final class ChestSensor: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let motion = CMMotionManager()
    private let motionQueue = OperationQueue()
    private let lock = NSLock()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?

    private var audio: [Float] = []
    private var framesTotal = 0          // frames ever received
    private var framesDropped = 0        // frames trimmed from the front of `audio`
    private var t0 = Double.nan          // host time of frame 0
    private var accel: [ChestDSP.Accel] = []
    private var running = false
    private static let maxFrames = 48_000 * 40

    /// Which microphone is used, for logs only.
    private(set) var sourceName = "-"

    private var lastAudioArrival = 0.0
    private var observers: [NSObjectProtocol] = []

    /// Running and audio arrived within the last second (an interruption or route change stops
    /// the engine without telling anyone otherwise).
    var isRunning: Bool {
        let now = CACurrentMediaTime()
        return lock.withLock { running && t0.isFinite && now - lastAudioArrival < 1.0 }
    }

    /// Returns an error message, or nil when started.
    func start() -> String? {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            do { try s.setPreferredSampleRate(48_000) } catch { Log.error("chest: preferred sample rate refused: \(error)") }
            try s.setActive(true)
            // Input selection only sticks once the session is active (Apple QA1799).
            if let mic = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                do { try s.setPreferredInput(mic) } catch { Log.error("chest: setPreferredInput failed: \(error)") }
                if let bottom = mic.dataSources?.first(where: { $0.orientation == .bottom }) {
                    do { try mic.setPreferredDataSource(bottom) } catch { Log.error("chest: bottom mic data source failed: \(error)") }
                }
            }
            let input = s.currentRoute.inputs.first
            let source = input?.selectedDataSource ?? input?.preferredDataSource
            sourceName = "\(input?.portName ?? "no input") / \(source?.dataSourceName ?? "default") (orientation \(source?.orientation?.rawValue ?? "-"))"
            if input?.portType != .builtInMic || source?.orientation != .bottom {
                Log.error("chest: not on the bottom built-in mic: \(sourceName)")
            }
        } catch {
            Log.error("chest: audio session setup failed: \(error)")
            return "Couldn't start the microphone. Please try again."
        }

        let input = engine.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 0 else {
            Log.error("chest: input format has sample rate 0 (\(inFmt))")
            return "Couldn't start the microphone. Please try again."
        }
        if inFmt.sampleRate != format.sampleRate || inFmt.channelCount != 1 {
            converter = AVAudioConverter(from: inFmt, to: format)
        }
        lock.withLock {
            audio.removeAll(keepingCapacity: true)
            accel.removeAll()
            framesTotal = 0; framesDropped = 0; t0 = .nan
            running = true
        }
        input.installTap(onBus: 0, bufferSize: 2400, format: inFmt) { [weak self] buf, when in
            self?.onAudio(buf, when)
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            Log.error("chest: audio engine start failed: \(error)")
            stop()
            return "Couldn't start recording. Please try again."
        }
        player.play()
        observe()
        Log.info(String(format: "chest: output volume %.0f%%%@", s.outputVolume * 100, s.outputVolume < 0.6 ? " (low: the sound codes may not be heard)" : ""))
        Log.info(String(format: "chest: mic %@ · input %.0f Hz %d ch · latency in %.0f ms out %.0f ms · accelerometer %@",
                        sourceName, inFmt.sampleRate, Int(inFmt.channelCount), s.inputLatency * 1000, s.outputLatency * 1000,
                        motion.isAccelerometerAvailable ? "yes" : "no"))

        if motion.isAccelerometerAvailable {
            motion.accelerometerUpdateInterval = 0.01
            motion.startAccelerometerUpdates(to: motionQueue) { [weak self] d, _ in
                guard let self, let d else { return }
                // CMLogItem.timestamp is on the same uptime clock as CACurrentMediaTime.
                let a = ChestDSP.Accel(t: d.timestamp, x: d.acceleration.x * 9.81, y: d.acceleration.y * 9.81, z: d.acceleration.z * 9.81)
                self.lock.withLock {
                    self.accel.append(a)
                    if self.accel.count > 8000 { self.accel.removeFirst(2000) }
                }
            }
        }
        return nil
    }

    func stop() {
        lock.withLock { running = false }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        motion.stopAccelerometerUpdates()
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            Log.error("chest: audio session interruption type \(type.map(String.init) ?? "?") (1 = began, 0 = ended)")
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { n in
            let reason = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            let route = AVAudioSession.sharedInstance().currentRoute
            Log.info("chest: audio route changed (reason \(reason.map(String.init) ?? "?")): in \(route.inputs.map(\.portName)) out \(route.outputs.map(\.portName))")
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            Log.error("chest: audio engine configuration changed (engine stopped by the system)")
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
            Log.error("chest: media services were reset")
        })
    }

    private func onAudio(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        var mono: AVAudioPCMBuffer = buf
        if let conv = converter {
            let cap = AVAudioFrameCount(Double(buf.frameLength) * format.sampleRate / buf.format.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buf
            }
            if err != nil { return }
            mono = out
        }
        guard let ch = mono.floatChannelData?[0] else { return }
        let n = Int(mono.frameLength)
        let first: Double? = when.isHostTimeValid
            ? AVAudioTime.seconds(forHostTime: when.hostTime) - AVAudioSession.sharedInstance().inputLatency
            : nil
        lock.withLock {
            guard running else { return }
            if let first { t0 = first - Double(framesTotal) / format.sampleRate }
            else if !t0.isFinite { t0 = CACurrentMediaTime() - Double(framesTotal + n) / format.sampleRate }
            audio.append(contentsOf: UnsafeBufferPointer(start: ch, count: n))
            framesTotal += n
            lastAudioArrival = CACurrentMediaTime()
            // Trim in 5 s chunks: shifting ~2 M floats on every 50 ms buffer is wasteful.
            if audio.count > Self.maxFrames + 48_000 * 5 {
                let drop = audio.count - Self.maxFrames
                audio.removeFirst(drop)
                framesDropped += drop
            }
        }
    }

    /// The last `seconds` of audio (or all of it) and the host time of its first sample.
    func audioSnapshot(seconds: Double? = nil) -> ([Float], Double) {
        lock.withLock {
            let keep = seconds.map { min(audio.count, Int($0 * format.sampleRate)) } ?? audio.count
            let arr = Array(audio.suffix(keep))
            let firstFrame = framesTotal - keep
            return (arr, t0 + Double(firstFrame) / format.sampleRate)
        }
    }

    func accelSnapshot() -> [ChestDSP.Accel] { lock.withLock { accel } }

    /// Envelopes for the analyzer (R = microphone, G = accelerometer) at 100 Hz.
    func chestSamples(seconds: Double? = nil) -> [RGBSample] {
        let (a, start) = audioSnapshot(seconds: seconds)
        return ChestDSP.chestSamples(audio: a, audioT0: start, accel: accelSnapshot())
    }

    /// Schedules the code 80 ms ahead on the audio clock and returns when it leaves the speaker
    /// (host-clock seconds). Precise to the sample, unlike timing the play command.
    func playCode(_ code: ChestDSP.SoundCode) -> Double {
        let pcm = ChestDSP.waveform(code)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)) else {
            return CACurrentMediaTime()
        }
        buf.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: pcm.count) }
        let startSec = CACurrentMediaTime() + 0.08
        let host = AVAudioTime.hostTime(forSeconds: startSec)
        player.scheduleBuffer(buf, at: AVAudioTime(hostTime: host), options: [], completionHandler: nil)
        return startSec + AVAudioSession.sharedInstance().outputLatency
    }
}
