import Foundation
import PulseCore

/// Thread-safe buffer of everything the sensors deliver. Before the measurement it keeps the last
/// 10 s (for the live preview); during the measurement it keeps everything.
final class SampleStore: @unchecked Sendable {
    struct Snapshot {
        var face: [RGBSample]
        var finger: [RGBSample]
        var covered: [Bool]
        var frontFrames: [Double]

        /// Face regions only when they line up one-to-one with `face` (the analyzer's contract).
        var alignedRegions: [FaceRegions]? {
            guard !faceRegions.isEmpty, faceRegions.count == face.count else { return nil }
            return faceRegions
        }
        /// Per-region face colour (forehead, left cheek, right cheek), one entry per `face` sample
        /// with the same `t`. Defaults to empty so older call sites keep compiling.
        var faceRegions: [FaceRegions] = []
        /// TrueDepth face-relief measurements (empty without a depth camera).
        var relief: [ReliefSample] = []
    }

    private let lock = NSLock()
    private var face: [RGBSample] = []
    private var finger: [RGBSample] = []
    private var covered: [Bool] = []
    private var frontFrames: [Double] = []
    private var faceRegions: [FaceRegions] = []
    private var relief: [ReliefSample] = []
    private var keepAll = false
    private var _lastFaceTime = 0.0
    private var _lastFingerTime = 0.0
    private var _lastFingerCovered = false

    var lastFaceTime: Double { lock.withLock { _lastFaceTime } }
    var lastFingerTime: Double { lock.withLock { _lastFingerTime } }
    var lastFingerCovered: Bool { lock.withLock { _lastFingerCovered } }

    func noteFrontFrame(_ t: Double) {
        lock.withLock { frontFrames.append(t); trim(now: t) }
    }

    func addFace(_ s: RGBSample) {
        lock.withLock { face.append(s); _lastFaceTime = s.t; trim(now: s.t) }
    }

    /// Combined face sample plus its per-region values, appended under one lock so `face` and
    /// `faceRegions` are index-aligned in every snapshot. This is what CaptureEngine uses.
    func addFace(_ s: RGBSample, regions r: FaceRegions) {
        lock.withLock {
            face.append(s); faceRegions.append(r)
            _lastFaceTime = s.t
            trim(now: s.t)
        }
    }

    /// Per-region values for a face frame on their own. Call right after `addFace(_:)` with the same
    /// timestamp to keep `faceRegions` aligned with `face` (prefer `addFace(_:regions:)`).
    func addFaceRegions(_ r: FaceRegions) {
        lock.withLock { faceRegions.append(r); trim(now: r.t) }
    }

    func addFinger(_ s: RGBSample, covered c: Bool) {
        lock.withLock {
            finger.append(s); covered.append(c)
            _lastFingerTime = s.t; _lastFingerCovered = c
            trim(now: s.t)
        }
    }

    func addRelief(_ r: ReliefSample) {
        lock.withLock { relief.append(r); trim(now: r.t) }
    }

    func setKeepAll(_ v: Bool) { lock.withLock { keepAll = v } }

    func reset() {
        lock.withLock {
            face.removeAll(); faceRegions.removeAll(); relief.removeAll(); finger.removeAll(); covered.removeAll(); frontFrames.removeAll()
            keepAll = false
            _lastFaceTime = 0; _lastFingerTime = 0; _lastFingerCovered = false
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(face: face, finger: finger, covered: covered, frontFrames: frontFrames, faceRegions: faceRegions, relief: relief) }
    }

    /// Caller holds the lock.
    private func trim(now: Double) {
        guard !keepAll else { return }
        let cut = now - 10
        if let i = face.firstIndex(where: { $0.t >= cut }), i > 0 { face.removeFirst(i) }
        if let i = frontFrames.firstIndex(where: { $0 >= cut }), i > 0 { frontFrames.removeFirst(i) }
        if let i = faceRegions.firstIndex(where: { $0.t >= cut }), i > 0 { faceRegions.removeFirst(i) }
        if let i = relief.firstIndex(where: { $0.t >= cut }), i > 0 { relief.removeFirst(i) }
        if let i = finger.firstIndex(where: { $0.t >= cut }), i > 0 {
            finger.removeFirst(i); covered.removeFirst(i)
        }
    }
}
