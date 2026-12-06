import Foundation
import CoreVideo
import CoreGraphics
import Vision
import PulseCore

/// `process` is confined to the serial capture queue. Vision owns its reusable request.
/// The lock protects tracking, request admission, reset generations and logging; it is
/// never held during Vision or pixel sampling. Histograms belong only to the capture queue.
final class FaceRegionsExtractor: @unchecked Sendable {
    struct Output {
        let combined: RGBSample?
        let regions: FaceRegions
        let faceBox: CGRect // Pixels, origin at the top left.
    }

    private struct RegionRect {
        var a0: CGFloat = 0
        var a1: CGFloat = 0
        var b0: CGFloat = 0
        var b1: CGFloat = 0
        var usable = false

        func smoothed(from old: RegionRect) -> RegionRect {
            guard usable, old.usable else { return self }
            return RegionRect(a0: (old.a0 + a0) * 0.5,
                              a1: (old.a1 + a1) * 0.5,
                              b0: (old.b0 + b0) * 0.5,
                              b1: (old.b1 + b1) * 0.5, usable: true)
        }
    }

    private struct Geometry {
        var mid: CGPoint
        var u: CGPoint
        var v: CGPoint
        var d: CGFloat
        var forehead: RegionRect
        var left: RegionRect
        var right: RegionRect
        var faceBox: CGRect
        let width: Int
        let height: Int

        /// True when `self` (a fresh detection) is within landmark jitter of `old`: same regions usable,
        /// centre moved < 4 % of the face scale, size changed < 4 %, roll changed < ~3°. Moving the
        /// regions by a pixel or two changes their mean colour about as much as the pulse does, so the
        /// regions must stay put while the head is still (real 14 Plus scans were limited by this).
        func isJitter(of old: Geometry) -> Bool {
            guard width == old.width, height == old.height, old.d > 0,
                  forehead.usable == old.forehead.usable, left.usable == old.left.usable,
                  right.usable == old.right.usable else { return false }
            let moved = hypot(mid.x - old.mid.x, mid.y - old.mid.y) / old.d
            let scaled = abs(d - old.d) / old.d
            let rolled = abs(asin(max(-1, min(1, old.u.x * u.y - old.u.y * u.x))))
            return moved < 0.04 && scaled < 0.04 && rolled < 0.05
        }

        func smoothed(from old: Geometry) -> Geometry {
            guard width == old.width, height == old.height,
                  hypot(mid.x - old.mid.x, mid.y - old.mid.y) <= 0.35 * old.d,
                  abs(d - old.d) <= 0.25 * old.d else { return self }
            var result = self
            result.mid = CGPoint(x: (old.mid.x + mid.x) * 0.5,
                                 y: (old.mid.y + mid.y) * 0.5)
            let ux = (old.u.x + u.x) * 0.5
            let uy = (old.u.y + u.y) * 0.5
            let length = hypot(ux, uy)
            guard length > 0.0001 else { return self }
            result.u = CGPoint(x: ux / length, y: uy / length)
            result.v = CGPoint(x: -result.u.y, y: result.u.x)
            if result.v.x * v.x + result.v.y * v.y < 0 {
                result.v.x = -result.v.x
                result.v.y = -result.v.y
            }
            result.d = (old.d + d) * 0.5
            result.forehead = forehead.smoothed(from: old.forehead)
            result.left = left.smoothed(from: old.left)
            result.right = right.smoothed(from: old.right)
            result.faceBox = CGRect(x: (old.faceBox.minX + faceBox.minX) * 0.5,
                                    y: (old.faceBox.minY + faceBox.minY) * 0.5,
                                    width: (old.faceBox.width + faceBox.width) * 0.5,
                                    height: (old.faceBox.height + faceBox.height) * 0.5)
            return result
        }
    }

    /// Capturing this value retains the buffer until asynchronous Vision finishes.
    private struct DetectionFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let t: Double
        let generation: UInt64
    }

    private struct PixelStats {
        var total = 0
        var skin = 0
        var r = 0
        var g = 0
        var b = 0

        var fraction: Double { total > 0 ? Double(skin) / Double(total) : 0 }

        func sample(t: Double) -> RGBSample? {
            guard skin >= 25, fraction >= 0.2 else { return nil }
            return RGBSample(t: t, r: Double(r) / Double(skin),
                             g: Double(g) / Double(skin), b: Double(b) / Double(skin))
        }
    }

    private let visionQueue = DispatchQueue(label: "pulsar.face-regions.vision", qos: .userInitiated)
    private let faceRequest: VNDetectFaceLandmarksRequest
    private let lock = NSLock()

    // Both queues (and reset/logging callers), always under lock.
    private var geometry: Geometry?
    private var lastDetectionTime: Double?
    private var latestFrameTime: Double?
    private var inFlight = false
    private var generation: UInt64 = 0
    private var skinVersion: UInt64 = 0
    private var skinExpired = false
    private var modelInfo = "generic"

    // Capture queue only. Reset invalidates these lazily through skinVersion.
    private var alternateFrame = false
    private var captureSkinVersion: UInt64 = 0
    private var skinStartTime: Double?
    /// 256 Cb bins followed by 256 Cr bins; allocated once, never reallocated.
    private let histogram = UnsafeMutablePointer<Int>.allocate(capacity: 512)
    private var histogramCount = 0
    private var adaptive = false
    private var cbMin = 77
    private var cbMax = 127
    private var crMin = 133
    private var crMax = 173

    init() {
        faceRequest = VNDetectFaceLandmarksRequest()
        faceRequest.revision = VNDetectFaceLandmarksRequestRevision3
        histogram.initialize(repeating: 0, count: 512)
    }

    deinit { histogram.deallocate() }

    var skinModelInfo: String {
        lock.lock()
        defer { lock.unlock() }
        return modelInfo
    }

    /// Called on the capture queue for every front frame. Returns nil while no face is tracked.
    func process(_ pb: CVPixelBuffer, t: Double) -> Output? {
        guard t.isFinite, CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        guard width > 0, height > 0 else { return nil }
        alternateFrame.toggle()

        lock.lock()
        latestFrameTime = t
        if let last = lastDetectionTime {
            if t - last > 0.7 { geometry = nil }
            if t - last > 1.5, !skinExpired {
                invalidateSkinLocked()
            }
        }
        let current = geometry
        let detectedAt = lastDetectionTime
        let version = skinVersion
        let shouldDetect = !alternateFrame && !inFlight
        let requestGeneration = generation
        if shouldDetect { inFlight = true }
        lock.unlock()

        if shouldDetect {
            let frame = DetectionFrame(buffer: pb, t: t, generation: requestGeneration)
            visionQueue.async { [self, frame] in detect(frame) }
        }

        if captureSkinVersion != version {
            resetCaptureSkin()
            captureSkinVersion = version
        }
        guard let current, current.width == width, current.height == height else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let pixels = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
        if skinStartTime == nil { skinStartTime = detectedAt ?? t }
        let elapsed = t - (skinStartTime ?? t)
        // Learn the person's skin colour from the first seconds (keep trying up to 6 s if too few
        // pixels passed the generic box), then switch to the adaptive box once.
        let collect = !adaptive && elapsed >= 0 && elapsed < 6.0

        // Fixed value accumulators: no arrays, closures or allocations in the pixel path.
        let forehead = sample(current.forehead, geometry: current, pixels: pixels,
                              bytesPerRow: bytesPerRow, collect: collect)
        let left = sample(current.left, geometry: current, pixels: pixels,
                          bytesPerRow: bytesPerRow, collect: collect)
        let right = sample(current.right, geometry: current, pixels: pixels,
                           bytesPerRow: bytesPerRow, collect: collect)
        if !adaptive, elapsed >= 2.0, histogramCount >= 1500 {
            adaptSkin(version: version)
        }

        let f = forehead.sample(t: t)
        let l = left.sample(t: t)
        let r = right.sample(t: t)
        var count = 0, sumR = 0, sumG = 0, sumB = 0
        if f != nil {
            count += forehead.skin; sumR += forehead.r; sumG += forehead.g; sumB += forehead.b
        }
        if l != nil {
            count += left.skin; sumR += left.r; sumG += left.g; sumB += left.b
        }
        if r != nil {
            count += right.skin; sumR += right.r; sumG += right.g; sumB += right.b
        }
        let combined: RGBSample? = count >= 60
            ? RGBSample(t: t, r: Double(sumR) / Double(count),
                        g: Double(sumG) / Double(count), b: Double(sumB) / Double(count)) : nil
        // The output contract requires these two arrays, created only after sampling.
        let regions = FaceRegions(t: t, regions: [f, l, r],
                                  skinFraction: [forehead.fraction, left.fraction, right.fraction])
        return Output(combined: combined, regions: regions, faceBox: current.faceBox)
    }

    /// Forget face, geometry and skin model (called when the camera restarts).
    /// Safe during an outstanding detection; its result cannot cross this reset.
    func reset() {
        lock.lock()
        generation &+= 1
        geometry = nil
        lastDetectionTime = nil
        latestFrameTime = nil
        invalidateSkinLocked()
        lock.unlock()
    }

    private func invalidateSkinLocked() {
        skinVersion &+= 1
        skinExpired = true
        modelInfo = "generic"
    }

    // MARK: - Vision queue

    private func detect(_ frame: DetectionFrame) {
        let detected: Geometry?
        do {
            let handler = VNImageRequestHandler(cvPixelBuffer: frame.buffer, orientation: .up)
            try handler.perform([faceRequest])
            var largest: VNFaceObservation?
            var largestArea: CGFloat = 0
            for face in faceRequest.results ?? [] where face.boundingBox.width >= 0.18 {
                let area = face.boundingBox.width * face.boundingBox.height
                if area > largestArea {
                    largest = face
                    largestArea = area
                }
            }
            if let largest {
                detected = Self.makeGeometry(largest, width: CVPixelBufferGetWidth(frame.buffer),
                                             height: CVPixelBufferGetHeight(frame.buffer))
            } else {
                detected = nil
            }
        } catch {
            detected = nil
        }

        lock.lock()
        defer { inFlight = false; lock.unlock() }
        guard frame.generation == generation, let detected,
              let latest = latestFrameTime, latest - frame.t <= 0.7 else { return }
        // Account for long gaps even if this success arrives before the next capture timeout.
        if let last = lastDetectionTime, frame.t - last > 1.5, !skinExpired {
            invalidateSkinLocked()
        }
        if let previous = geometry, let last = lastDetectionTime, frame.t - last <= 0.7 {
            // Hold the regions still through landmark jitter; follow real head movement.
            if !detected.isJitter(of: previous) {
                geometry = detected.smoothed(from: previous)
            }
        } else {
            geometry = detected
        }
        lastDetectionTime = frame.t
        skinExpired = false
    }

    private static func imagePoints(_ region: VNFaceLandmarkRegion2D?, size: CGSize) -> [CGPoint]? {
        guard let region, region.pointCount > 0 else { return nil }
        var points = region.pointsInImage(imageSize: size)
        for i in points.indices {
            guard points[i].x.isFinite, points[i].y.isFinite else { return nil }
            points[i].y = size.height - points[i].y
        }
        return points
    }

    private static func mean(_ points: [CGPoint]) -> CGPoint {
        var x: CGFloat = 0, y: CGFloat = 0
        for p in points { x += p.x; y += p.y }
        return CGPoint(x: x / CGFloat(points.count), y: y / CGFloat(points.count))
    }

    private static func makeGeometry(_ face: VNFaceObservation, width: Int, height: Int) -> Geometry? {
        let size = CGSize(width: width, height: height)
        guard let landmarks = face.landmarks,
              let leftEye = imagePoints(landmarks.leftEye, size: size),
              let rightEye = imagePoints(landmarks.rightEye, size: size),
              let leftBrow = imagePoints(landmarks.leftEyebrow, size: size),
              let rightBrow = imagePoints(landmarks.rightEyebrow, size: size),
              let nose = imagePoints(landmarks.nose, size: size),
              let lips = imagePoints(landmarks.outerLips, size: size) else { return nil }
        let l = mean(leftEye), r = mean(rightEye)
        let eyeA = l.x <= r.x ? l : r
        let eyeB = l.x <= r.x ? r : l
        let mid = CGPoint(x: (eyeA.x + eyeB.x) * 0.5, y: (eyeA.y + eyeB.y) * 0.5)
        let d = hypot(eyeB.x - eyeA.x, eyeB.y - eyeA.y)
        guard d >= 20 else { return nil }
        let u = CGPoint(x: (eyeB.x - eyeA.x) / d, y: (eyeB.y - eyeA.y) / d)
        var v = CGPoint(x: -u.y, y: u.x)
        let noseCenter = mean(imagePoints(landmarks.noseCrest, size: size) ?? nose)
        if (noseCenter.x - mid.x) * v.x + (noseCenter.y - mid.y) * v.y < 0 {
            v.x = -v.x; v.y = -v.y
        }
        func a(_ p: CGPoint) -> CGFloat { (p.x - mid.x) * u.x + (p.y - mid.y) * u.y }
        func b(_ p: CGPoint) -> CGFloat { (p.x - mid.x) * v.x + (p.y - mid.y) * v.y }

        var browTop = CGFloat.infinity
        for p in leftBrow { browTop = min(browTop, b(p)) }
        for p in rightBrow { browTop = min(browTop, b(p)) }
        var eyeBottom = -CGFloat.infinity
        for p in leftEye { eyeBottom = max(eyeBottom, b(p)) }
        for p in rightEye { eyeBottom = max(eyeBottom, b(p)) }
        var noseBottom = -CGFloat.infinity
        var noseMinA = CGFloat.infinity, noseMaxA = -CGFloat.infinity
        for p in nose {
            noseBottom = max(noseBottom, b(p))
            noseMinA = min(noseMinA, a(p)); noseMaxA = max(noseMaxA, a(p))
        }
        // Mouth corners: extremes along the eye line, so head roll does not pick the wrong points.
        var leftCorner = lips[0], rightCorner = lips[0]
        for p in lips {
            if a(p) < a(leftCorner) { leftCorner = p }
            if a(p) > a(rightCorner) { rightCorner = p }
        }
        let mouthCornerB = (b(leftCorner) + b(rightCorner)) * 0.5
        let cheekB0 = eyeBottom + 0.18 * d
        let cheekB1 = min(mouthCornerB - 0.08 * d, noseBottom + 0.15 * d)
        let leftA0 = a(eyeA) - 0.30 * d, leftA1 = noseMinA - 0.12 * d
        let rightA0 = noseMaxA + 0.12 * d, rightA1 = a(eyeB) + 0.30 * d
        let tallEnough = cheekB1 - cheekB0 >= 0.15 * d
        let box = face.boundingBox
        let pixelBox = CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                              width: box.width * size.width, height: box.height * size.height)
        return Geometry(mid: mid, u: u, v: v, d: d,
                        forehead: RegionRect(a0: -0.45 * d, a1: 0.45 * d,
                                             b0: browTop - 0.55 * d, b1: browTop - 0.12 * d, usable: true),
                        left: RegionRect(a0: leftA0, a1: leftA1, b0: cheekB0, b1: cheekB1,
                                         usable: tallEnough && leftA1 - leftA0 >= 0.15 * d),
                        right: RegionRect(a0: rightA0, a1: rightA1, b0: cheekB0, b1: cheekB1,
                                          usable: tallEnough && rightA1 - rightA0 >= 0.15 * d),
                        faceBox: pixelBox, width: width, height: height)
    }

    // MARK: - Capture queue pixels and skin model

    private func sample(_ rect: RegionRect, geometry g: Geometry, pixels: UnsafePointer<UInt8>,
                        bytesPerRow: Int, collect: Bool) -> PixelStats {
        var stats = PixelStats()
        guard rect.usable else { return stats }
        let centerA = (rect.a0 + rect.a1) * 0.5, centerB = (rect.b0 + rect.b1) * 0.5
        let halfA = (rect.a1 - rect.a0) * 0.5, halfB = (rect.b1 - rect.b0) * 0.5
        let cx = g.mid.x + centerA * g.u.x + centerB * g.v.x
        let cy = g.mid.y + centerA * g.u.y + centerB * g.v.y
        let hx = halfA * abs(g.u.x) + halfB * abs(g.v.x)
        let hy = halfA * abs(g.u.y) + halfB * abs(g.v.y)
        let x0 = Int(max(0, min(CGFloat(g.width), floor(cx - hx))))
        let x1 = Int(max(0, min(CGFloat(g.width), ceil(cx + hx))))
        let y0 = Int(max(0, min(CGFloat(g.height), floor(cy - hy))))
        let y1 = Int(max(0, min(CGFloat(g.height), ceil(cy + hy))))
        guard x1 > x0, y1 > y0 else { return stats }
        // Every pixel: regions are a few thousand pixels, and averaging all of them is what pushes the
        // sensor noise below the ~0.5 % pulse (real-device scans were noise-limited with a step of 2–3).
        let step = (x1 - x0) * (y1 - y0) > 40000 ? 2 : 1
        // Locals: class properties read per pixel would pay for exclusivity checks.
        let cbLo = cbMin, cbHi = cbMax, crLo = crMin, crHi = crMax
        let hist = histogram
        let ux = g.u.x, uy = g.u.y, vx = g.v.x, vy = g.v.y
        let ra0 = rect.a0, ra1 = rect.a1, rb0 = rect.b0, rb1 = rect.b1
        var collected = 0
        var y = y0
        while y < y1 {
            let row = pixels + y * bytesPerRow
            let dy = CGFloat(y) + 0.5 - g.mid.y
            var x = x0
            while x < x1 {
                let dx = CGFloat(x) + 0.5 - g.mid.x
                let a = dx * ux + dy * uy
                let b = dx * vx + dy * vy
                if a >= ra0, a <= ra1, b >= rb0, b <= rb1 {
                    stats.total += 1
                    let pixel = row + x * 4 // BGRA
                    let blue = Int(pixel[0]), green = Int(pixel[1]), red = Int(pixel[2])
                    let luma = (77 * red + 150 * green + 29 * blue) >> 8
                    if red < 250, green < 250, blue < 250, luma >= 35 {
                        let cb = ((-43 * red - 85 * green + 128 * blue) >> 8) + 128
                        let cr = ((128 * red - 107 * green - 21 * blue) >> 8) + 128
                        if collect, cb >= 77, cb <= 127, cr >= 133, cr <= 173 {
                            hist[cb] += 1
                            hist[256 + cr] += 1
                            collected += 1
                        }
                        if cb >= cbLo, cb <= cbHi, cr >= crLo, cr <= crHi {
                            stats.skin += 1
                            stats.r += red; stats.g += green; stats.b += blue
                        }
                    }
                }
                x += step
            }
            y += step
        }
        histogramCount += collected
        return stats
    }

    private func resetCaptureSkin() {
        histogram.update(repeating: 0, count: 512)
        histogramCount = 0
        skinStartTime = nil
        adaptive = false
        cbMin = 77; cbMax = 127; crMin = 133; crMax = 173
    }

    private func adaptSkin(version: UInt64) {
        let middle = (histogramCount + 1) / 2
        var cbTotal = 0, crTotal = 0
        var medCb = 0, medCr = 0
        var foundCb = false, foundCr = false
        for i in 0..<256 {
            cbTotal += histogram[i]; crTotal += histogram[256 + i]
            if !foundCb, cbTotal >= middle { medCb = i; foundCb = true }
            if !foundCr, crTotal >= middle { medCr = i; foundCr = true }
            if foundCb && foundCr { break }
        }
        cbMin = max(77 - 6, medCb - 20); cbMax = min(127 + 6, medCb + 20)
        crMin = max(133 - 6, medCr - 20); crMax = min(173 + 6, medCr + 20)
        adaptive = true
        lock.lock()
        if skinVersion == version { modelInfo = "adaptive Cb \(medCb) Cr \(medCr)" }
        lock.unlock()
    }
}
