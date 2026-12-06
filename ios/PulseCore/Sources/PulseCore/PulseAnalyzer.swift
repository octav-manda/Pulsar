import Foundation

/// The second heartbeat source handed to the analyzer.
public enum SecondInput: Sendable {
    /// Finger: R/G of the fingertip under the torch. Chest: R = mic envelope, G = accelerometer envelope.
    case samples([RGBSample])
    /// Wearable: absolute beat times (host-clock seconds) reconstructed from BLE RR intervals.
    case beats([Double])
}

public enum PulseAnalyzer {
    static let segLen = 240   // 8 s windows
    static let segHop = 120   // 4 s hop

    /// Full decision. `faceCoverage` / `secondCoverage` are fractions (0…1) computed by the caller
    /// from the frames the sensors actually delivered (fix: Android assumed a fixed 30 fps here).
    public static func analyze(face: [RGBSample],
                               second: SecondInput,
                               events: [ChallengeEvent],
                               start: Double, end: Double,
                               faceCoverage: Double, secondCoverage: Double,
                               thresholds th: Thresholds,
                               mode: SecondMode,
                               faceRegions: [FaceRegions]? = nil,
                               relief: [ReliefSample]? = nil) -> AnalysisReport {
        let fs = DSP.fs
        let chest = mode == .chest
        let faceIn = face.filter { $0.t >= start && $0.t <= end }
        let secondSamples: [RGBSample]
        let beatsIn: [Double]
        switch second {
        case .samples(let s): secondSamples = s; beatsIn = []
        case .beats(let b): secondSamples = []; beatsIn = b.filter { $0 >= start - 2 && $0 <= end + 2 }
        }
        let secondIn = secondSamples.filter { $0.t >= start && $0.t <= end }

        // 1. Random challenges
        let challenges: [ChallengeResult] = events.map { e in
            switch e.kind {
            case .torchBlink: return detectTorchBlink(finger: secondSamples, t: e.t, minDrop: th.minTorchDrop)
            case .screenFlash(let c): return detectFlash(face: face, t: e.t, color: c, minZ: th.minFlashZ)
            case .audioCode(_, let r): return r
            }
        }

        let n = Int((end - start) * fs)
        let enoughSecond = mode == .wearable ? beatsIn.count >= 8 : secondIn.count > 30
        guard n > 300, faceIn.count > 30, enoughSecond else {
            return .empty(mode: mode, challenges: challenges, faceCoverage: faceCoverage,
                          secondCoverage: secondCoverage, reason: "Too little data")
        }

        // 2. Uniform 30 Hz grids
        var fr = DSP.resample(faceIn.map { ($0.t, $0.r) }, start: start, n: n)
        var fg = DSP.resample(faceIn.map { ($0.t, $0.g) }, start: start, n: n)
        var fb = DSP.resample(faceIn.map { ($0.t, $0.b) }, start: start, n: n)
        var dr = DSP.resample(secondIn.map { ($0.t, $0.r) }, start: start, n: n)
        var dg = DSP.resample(secondIn.map { ($0.t, $0.g) }, start: start, n: n)

        // 3. Hide challenge artefacts from the pulse estimate (straight line first, periodic fill below)
        var faceGaps: [ClosedRange<Int>] = [], secGaps: [ClosedRange<Int>] = []
        var faceGapTimes: [(a: Double, b: Double)] = []
        func maskSecond(_ a: Double, _ b: Double) {
            DSP.maskInterval(&dr, from: a, to: b); DSP.maskInterval(&dg, from: a, to: b)
            if let g = DSP.gapRange(from: a, to: b, n: n) { secGaps.append(g) }
        }
        for e in events {
            switch e.kind {
            case .torchBlink:
                // Fix: mask until the fingertip has actually recovered (≤ Android's fixed 1.5 s).
                let endT = torchArtefactEnd(finger: secondSamples, t: e.t)
                maskSecond(e.t - 0.1 - start, endT - start)
            case .screenFlash:
                let a = e.t - 0.1 - start, b = e.t + 1.2 - start
                DSP.maskInterval(&fr, from: a, to: b)
                DSP.maskInterval(&fg, from: a, to: b)
                DSP.maskInterval(&fb, from: a, to: b)
                faceGapTimes.append((a, b))
                if let g = DSP.gapRange(from: a, to: b, n: n) { faceGaps.append(g) }
            case .audioCode(let dur, _):
                maskSecond(e.t - 0.1 - start, e.t + dur + 0.4 - start)
            }
        }
        var facePeriod: Int?
        if !faceGaps.isEmpty {
            let hr = DSP.heartRate(DSP.bandpass(DSP.pbv(r: fr, g: fg, b: fb))).bpm
            if hr > 0 {
                let p = Int((fs * 60 / hr).rounded())
                facePeriod = p
                DSP.fillGapsPeriodic(&fr, gaps: faceGaps, period: p)
                DSP.fillGapsPeriodic(&fg, gaps: faceGaps, period: p)
                DSP.fillGapsPeriodic(&fb, gaps: faceGaps, period: p)
            }
        }
        if !secGaps.isEmpty && mode != .wearable {
            let hr = DSP.heartRate(DSP.bandpass(dr), harmonic: chest).bpm
            if hr > 0 {
                let p = Int((fs * 60 / hr).rounded())
                DSP.fillGapsPeriodic(&dr, gaps: secGaps, period: p)
                DSP.fillGapsPeriodic(&dg, gaps: secGaps, period: p)
            }
        }

        // 4. Pulse waves. Face: PBV projection (per region and fused when regions are given), with
        // motion bursts gated; see FaceSignal.swift.
        let facePulse = FacePulse.extract(plain: .init(r: fr, g: fg, b: fb, invalid: [], validFraction: 1),
                                          regions: faceRegions?.filter { $0.t >= start - 0.5 && $0.t <= end + 0.5 },
                                          start: start, n: n, gaps: faceGapTimes, period: facePeriod)
        let faceSig = DSP.zscore(facePulse.wave)
        var (faceHR, faceSNR) = DSP.pulseRate(faceSig)

        var secondSig: [Double]
        var secondHR: Double
        var secondSNR: Double
        var channel: String
        var rrPlausible = 1.0
        if mode == .wearable {
            secondSig = DSP.zscore(DSP.bandpass(DSP.beatWave(beats: beatsIn, start: start, n: n)))
            let inWin = beatsIn.filter { $0 >= start && $0 <= end }
            let ibis = zip(inWin.dropFirst(), inWin).map { $0 - $1 }
            // spectral, like the face rate: with HRV the median interval and the spectral rate differ
            secondHR = ibis.isEmpty ? 0 : DSP.pulseRate(secondSig).bpm
            secondSNR = DSP.heartRate(secondSig).snr
            rrPlausible = ibis.isEmpty ? 0 : Double(ibis.filter { $0 > 0.3 && $0 < 1.6 }.count) / Double(ibis.count)
            channel = "Bluetooth RR"
        } else {
            // Finger: more blood = darker, so invert. Chest envelopes rise with each heart sound.
            let sign = chest ? 1.0 : -1.0
            let sR = DSP.zscore(DSP.bandpass(dr)).map { $0 * sign }
            let sG = DSP.zscore(DSP.bandpass(dg)).map { $0 * sign }
            // Chest envelopes keep the calibrated harmonic peak search; PPG uses the comb estimator.
            let (hrR, snrR) = chest ? DSP.heartRate(sR, harmonic: true, hrvTolerant: true) : DSP.pulseRate(sR)
            let (hrG, snrG) = chest ? DSP.heartRate(sG, harmonic: true, hrvTolerant: true) : DSP.pulseRate(sG)
            // With the torch shining through a fingertip, green is almost fully absorbed (real iPhone
            // scans: mean ≈ 0.3 of 255), so it is mostly quantisation and its beat timing is unreliable
            // (it came out ~200 ms off red). Only consider green when it carries real light.
            let greenUsable = chest || DSP.mean(dg) >= 8
            let useR = !greenUsable || snrR >= snrG
            secondSig = useR ? sR : sG
            secondHR = useR ? hrR : hrG
            secondSNR = max(snrR, snrG)
            channel = chest ? (useR ? "microphone" : "accelerometer") : (useR ? "red" : "green")
        }

        // Fix: the face spectrum is noisy and, with normal heart-rate variability, its peak is split; the
        // global maximum can land on a neighbouring sub-peak or the 2nd harmonic. If the face has a
        // strong peak (≥ 50 % of its maximum) at the contact signal's rate, read the face rate there.
        // Only where the rate check still decides (no beat-timing gate, i.e. chest): the guided rate
        // would otherwise steer the face beat detection with the contact signal, which an impostor
        // could exploit. With the timing gate the face rate comes from the face alone.
        var faceGuided: Double?
        if !th.useBeatTimingGate, abs(faceHR - secondHR) > th.maxHRDiff,
           let g = DSP.guidedRate(faceSig, near: secondHR, halfWidth: th.maxHRDiff), g.relPower >= 0.5 {
            faceHR = g.bpm; faceGuided = g.relPower // the face SNR stays the comb SNR of the face's own rate
        }

        // 5. Same heart? Global cross-correlation, then consistency over 8 s segments.
        var corr: Double, lag: Double
        var faceRef = faceSig
        var lagChecked = true
        if mode == .wearable {
            // The face pulse (PBV, like POS) is *inverted* blood volume (skin gets darker with more
            // blood), and the beat reference has a known polarity, so correlate signed. The BLE
            // latency is unknown, so search exactly one beat period: no aliasing, and the absolute lag
            // is not evidence (only its stability over time is).
            faceRef = faceSig.map { -$0 }
            let period = 60 / max(40, secondHR > 0 ? secondHR : faceHR)
            let c = -0.15
            (corr, lag) = DSP.xcorr(faceRef, secondSig, minLag: c - period / 2, maxLag: c + period / 2, signed: true)
            lagChecked = false
        } else {
            // Finger: orient the fingertip wave by its own shape instead of by the correlation. A pulse
            // rises fast and falls slowly, so the skew of its derivative gives the polarity; at the
            // finger's SNR it is unambiguous (26/26 real scans with a plausible delay: −0.5…−1.3). Letting
            // the correlation choose sometimes matched the face to an upside-down finger wave a third of
            // a beat away (+255…+424 ms; a real second person and the user's other hand were rejected).
            var signedSearch = false
            if mode == .finger {
                let d = zip(secondSig.dropFirst(), secondSig).map { $0 - $1 }
                let sk = DSP.skewness(d)
                if abs(sk) >= 0.3 {
                    if sk > 0 { secondSig = secondSig.map { -$0 } }
                    signedSearch = true
                }
            }
            (corr, lag) = DSP.xcorr(faceSig, secondSig, minLag: th.lagMin - 0.15, maxLag: th.lagMax + 0.15, signed: signedSearch)
            if corr < 0 && !signedSearch {
                secondSig = secondSig.map { -$0 }
                corr = -corr
            }
        }
        // Fix: segments search ±0.2 s around the global lag. Android searched the whole window, so at
        // higher heart rates a segment could lock onto the neighbouring beat (lag ± one period) and a
        // real person failed "lag spread".
        var segCorrs: [Double] = [], segLags: [Double] = []
        var s = 0
        while s + segLen <= n {
            let (c, l) = DSP.xcorr(Array(faceRef[s..<(s + segLen)]), Array(secondSig[s..<(s + segLen)]),
                                   minLag: lag - 0.2, maxLag: lag + 0.2, signed: true)
            segCorrs.append(c); segLags.append(l)
            s += segHop
        }
        let segMedian = DSP.median(segCorrs)
        let lagSpread = (segLags.max() ?? 0) - (segLags.min() ?? 0)

        // 6. Beat-to-beat: each side's beats are detected on its own wave, then aligned one-to-one and
        // monotonically at the single waveform lag (DSP.alignBeats). Finger/wearable use systolic
        // peaks of the positive blood-volume wave: at 30 fps they were more stable than
        // intersecting-tangent feet (per-beat delay SD p50 43 vs 49 ms on the synthetic sweep).
        let facePeaks: [Double], secondPeaks: [Double]
        switch mode {
        case .finger:
            // faceSig and (sign-aligned) secondSig are inverted blood volume
            // Peaks are picked after an optional zero-phase low-pass at a multiple of each side's OWN
            // rate (Thresholds.beatPeakLowpass); nothing from one side shapes the other's beats.
            func sm(_ x: [Double], _ hr: Double) -> [Double] {
                guard hr > 0, th.beatPeakLowpass > 0 else { return x }
                return DSP.filtfilt(x, stages: [.lowpass(min(DSP.bandHi, th.beatPeakLowpass * hr / 60), fs: fs)], pad: 60)
            }
            facePeaks = DSP.findPeaks(sm(faceSig, faceHR).map { -$0 }, hrHz: faceHR / 60).map { $0 + start }
            secondPeaks = DSP.findPeaks(sm(secondSig, secondHR).map { -$0 }, hrHz: secondHR / 60).map { $0 + start }
        case .wearable:
            facePeaks = DSP.findPeaks(faceRef, hrHz: faceHR / 60).map { $0 + start } // faceRef = +BV
            secondPeaks = beatsIn.filter { $0 >= start && $0 <= end }
        case .chest:
            facePeaks = DSP.findPeaks(faceRef, hrHz: faceHR / 60).map { $0 + start }
            secondPeaks = DSP.findPeaks(secondSig, hrHz: secondHR / 60).map { $0 + start }
        }
        let bm = DSP.alignBeats(face: facePeaks, second: secondPeaks, lag: lag, tol: 0.15)
        let hrDiff = abs(faceHR - secondHR)
        var scatterLimit = corr >= th.strongCorr ? max(th.maxBeatDelayScatter, th.maxBeatDelayScatterStrong) : th.maxBeatDelayScatter
        if corr >= th.strongCorr && lagSpread <= th.maxLagSpread { scatterLimit = max(scatterLimit, th.maxBeatDelayScatterSteady) }
        let timingPass = bm.coverage >= th.minBeatCoverage && (bm.delayScatter ?? .infinity) <= scatterLimit

        // 7. Checks
        let torch = challenges.filter { $0.category == (chest ? .audio : .torch) }
        let flash = challenges.filter { $0.category == .flash }
        let flashHits = flash.filter(\.detected).count
        let secondName: String = {
            switch mode { case .finger: return "finger"; case .chest: return "chest"; case .wearable: return "wearable" }
        }()

        var checks: [Check] = []
        checks.append(Check(.faceSeen, name: "Face detected", passed: faceCoverage >= th.minFaceCoverage,
                            detail: "\(pct(faceCoverage)) of frames", blocking: true))
        switch mode {
        case .finger:
            checks.append(Check(.secondPresent, name: "Finger on camera", passed: secondCoverage >= th.minSecondCoverage,
                                detail: "\(pct(secondCoverage)) of time", blocking: true))
            checks.append(Check(.secondPulse, name: "Finger pulse", passed: secondSNR >= th.minSecondSNR,
                                detail: String(format: "SNR %.1f dB (%@ channel)", secondSNR, channel), blocking: true))
        case .chest:
            checks.append(Check(.secondPresent, name: "Chest signal recorded", passed: secondCoverage >= th.minSecondCoverage,
                                detail: "\(pct(secondCoverage)) of time", blocking: true))
            checks.append(Check(.secondPulse, name: "Heartbeat in chest", passed: secondSNR >= th.minSecondSNR,
                                detail: String(format: "SNR %.1f dB (%@ channel)", secondSNR, channel), blocking: true))
        case .wearable:
            checks.append(Check(.secondPresent, name: "Wearable beats received", passed: secondCoverage >= th.minSecondCoverage,
                                detail: "\(pct(secondCoverage)) of time covered by RR intervals", blocking: true))
            checks.append(Check(.secondPulse, name: "Plausible RR intervals", passed: rrPlausible >= 0.9,
                                detail: "\(pct(rrPlausible)) between 0.3 and 1.6 s", blocking: true))
        }
        checks.insert(Check(.facePulse, name: "Face pulse", passed: faceSNR >= th.minFaceSNR,
                            detail: String(format: "SNR %.1f dB", faceSNR), blocking: true), at: 2)
        checks.append(Check(.sameRate, name: "Same rate", passed: hrDiff <= th.maxHRDiff,
                            detail: String(format: "face %.0f vs %@ %.0f bpm", faceHR, secondName, secondHR)
                                + (faceGuided.map { String(format: " (face secondary peak, %.0f%%)", $0 * 100) } ?? ""),
                            blocking: !th.useBeatTimingGate))
        checks.append(Check(.sameHeart, name: "Same heart (waveform)",
                            passed: corr >= th.minCorr && (!lagChecked || (lag >= th.lagMin && lag <= th.lagMax)),
                            detail: String(format: "ρ = %.2f, lag %+.0f ms", corr, lag * 1000), blocking: true))
        checks.append(Check(.inSync, name: "In sync throughout",
                            passed: segMedian >= th.minSegmentCorr
                                && lagSpread <= (corr >= th.strongCorr ? max(th.maxLagSpread, th.maxLagSpreadStrong) : th.maxLagSpread),
                            detail: String(format: "median ρ %.2f, lag spread %.0f ms", segMedian, lagSpread * 1000),
                            blocking: true))
        if mode != .wearable {
            checks.append(Check(.challenge, name: chest ? "Random sound code heard on time" : "Reacts to random torch blink",
                                passed: torch.allSatisfy(\.detected),
                                detail: torch.map { $0.detected ? "✓" : "✗" }.joined(separator: " "), blocking: true))
        }
        checks.append(Check(.colorFlash, name: "Reacts to coloured flash",
                            passed: flashHits >= flash.count - th.allowedMissedFlashes,
                            detail: "\(flashHits)/\(flash.count) " + flash.map { $0.detected ? "✓" : "✗" }.joined(separator: " "),
                            blocking: true))
        var ibiDetail = pct(bm.coverage)
        if let sc = bm.delayScatter { ibiDetail += String(format: ", delay scatter %.0f ms", sc * 1000) }
        if let c = bm.ibiCorr { ibiDetail += String(format: ", ρ IBI %.2f", c) }
        checks.append(Check(.beatMatch, name: th.useBeatTimingGate ? "Beat by beat in step" : "Beats matched one-to-one",
                            passed: th.useBeatTimingGate ? timingPass : bm.coverage >= th.minIBIMatch,
                            detail: ibiDetail, blocking: th.useBeatTimingGate))
        if let ptt = bm.medianDelay {
            let label = mode == .wearable ? "Face → wearable delay" : "Face → \(secondName) delay (per beat)"
            checks.append(Check(.beatDelay, name: label, passed: ptt >= th.lagMin && ptt <= th.lagMax,
                                detail: String(format: "%+.0f ms median over %d beats", ptt * 1000, bm.pairs.count),
                                blocking: false))
        }

        // Face shape (TrueDepth): a screen or a photo is flat.
        let rel = (relief ?? []).filter { $0.t >= start && $0.t <= end && $0.valid >= 0.5 }.map(\.relief)
        let faceRelief = rel.count >= th.minReliefSamples ? DSP.median(rel) : nil
        if th.minFaceRelief > 0, let fr = faceRelief {
            checks.append(Check(.face3D, name: "Face has 3D shape", passed: fr >= th.minFaceRelief,
                                detail: String(format: "relief %.1f mm over %d depth frames", fr * 1000, rel.count), blocking: true))
        }

        let isHuman = checks.filter(\.blocking).allSatisfy(\.passed)
        var parts: [Double] = [
            DSP.sat(corr, 0.35, 0.85),
            DSP.sat(segMedian, 0.25, 0.75),
            1 - DSP.sat(hrDiff, 0, th.maxHRDiff),
            DSP.sat(faceSNR, th.minFaceSNR, 6),
            mode == .wearable ? rrPlausible : DSP.sat(secondSNR, th.minSecondSNR, 10),
            bm.coverage,
        ]
        parts.append(challenges.isEmpty ? 1 : Double(challenges.filter(\.detected).count) / Double(challenges.count))
        var confidence = DSP.mean(parts) * 100
        if !isHuman { confidence = min(confidence, 49) }

        return AnalysisReport(mode: mode, faceHR: faceHR, secondHR: secondHR, faceSNR: faceSNR, secondSNR: secondSNR,
                              channel: channel, corr: corr, lag: lag, segmentCorrMedian: segMedian, lagSpread: lagSpread,
                              ibiMatchRatio: bm.coverage, ibiCorr: bm.ibiCorr, beatPTT: bm.medianDelay,
                              faceIBI: bm.faceIBI, secondIBI: bm.secondIBI,
                              faceCoverage: faceCoverage, secondCoverage: secondCoverage, challenges: challenges,
                              checks: checks, isHuman: isHuman, confidence: confidence,
                              faceWave: faceRef, secondWave: secondSig, fs: fs, faceMethod: facePulse.description, beatCoverage: bm.coverage,
                              delayScatter: bm.delayScatter, ibiMAE: bm.ibiMAE, beatDelays: bm.delays,
                              faceRelief: faceRelief, reliefSamples: rel.count)
    }

    // MARK: - Live preview (last few seconds)

    public static func liveWaves(face: [RGBSample], second: SecondInput, now: Double, seconds: Double = 6,
                                 mode: SecondMode, faceRegions: [FaceRegions]? = nil) -> LiveWaves {
        let start = now - seconds
        let n = Int(DSP.fs * seconds)
        let f = face.filter { $0.t >= start }
        var faceW: [Double] = [], faceHR: Double?, faceSNR: Double?
        if f.count > 60 {
            let r = DSP.resample(f.map { ($0.t, $0.r) }, start: start, n: n)
            let g = DSP.resample(f.map { ($0.t, $0.g) }, start: start, n: n)
            let b = DSP.resample(f.map { ($0.t, $0.b) }, start: start, n: n)
            let fp = FacePulse.extract(plain: .init(r: r, g: g, b: b, invalid: [], validFraction: 1),
                                       regions: faceRegions?.filter { $0.t >= start - 0.5 }, start: start, n: n,
                                       gaps: [], period: nil)
            faceW = DSP.zscore(fp.wave)
            let (hr, snr) = DSP.heartRate(faceW)
            faceSNR = snr
            faceHR = snr > -2 ? hr : nil
        }
        var secW: [Double] = [], secHR: Double?, secSNR: Double?
        switch second {
        case .beats(let beats):
            let b = beats.filter { $0 >= start - 2 }
            if b.count >= 3 {
                secW = DSP.zscore(DSP.beatWave(beats: b, start: start, n: n))
                let inWin = b.filter { $0 >= start }
                let ibis = zip(inWin.dropFirst(), inWin).map { $0 - $1 }
                if !ibis.isEmpty { secHR = 60 / DSP.median(ibis); secSNR = 10 }
            }
        case .samples(let all):
            let d = all.filter { $0.t >= start }
            guard d.count > 60 else { break }
            if mode == .chest {
                let a = DSP.zscore(DSP.bandpass(DSP.resample(d.map { ($0.t, $0.r) }, start: start, n: n)))
                let b = DSP.zscore(DSP.bandpass(DSP.resample(d.map { ($0.t, $0.g) }, start: start, n: n)))
                let (ha, sa) = DSP.heartRate(a, harmonic: true, hrvTolerant: true)
                let (hb, sb) = DSP.heartRate(b, harmonic: true, hrvTolerant: true)
                secW = sa >= sb ? a : b
                secSNR = max(sa, sb)
                if max(sa, sb) > 1 { secHR = sa >= sb ? ha : hb }
            } else {
                secW = DSP.zscore(DSP.bandpass(DSP.resample(d.map { ($0.t, $0.r) }, start: start, n: n))).map { -$0 }
                let (hr, snr) = DSP.heartRate(secW, hrvTolerant: true)
                secSNR = snr
                if snr > 1 { secHR = hr }
            }
        }
        return LiveWaves(face: faceW, second: secW, faceHR: faceHR, secondHR: secHR, faceSNR: faceSNR, secondSNR: secSNR)
    }

    // MARK: - Challenge detectors

    /// When the fingertip signal is back to its pre-blink level (within 4 % for 3 samples), clamped to
    /// [t + 0.6, t + 1.5] s.
    static func torchArtefactEnd(finger: [RGBSample], t: Double) -> Double {
        let pre = finger.filter { $0.t >= t - 1 && $0.t < t - 0.02 }.map(\.r)
        let post = finger.filter { $0.t >= t + 0.35 && $0.t <= t + 1.5 }
        guard pre.count >= 5, post.count >= 3 else { return t + 1.5 }
        let base = DSP.median(pre)
        guard base > 1e-6 else { return t + 1.5 }
        var run = 0
        for smp in post {
            run = abs(smp.r - base) / base < 0.04 ? run + 1 : 0
            if run >= 3 { return min(t + 1.5, max(t + 0.6, smp.t + 0.15)) }
        }
        return t + 1.5
    }

    /// Torch switched off for 300 ms: the fingertip's red level must drop by at least `minDrop`.
    public static func detectTorchBlink(finger: [RGBSample], t: Double, minDrop: Double) -> ChallengeResult {
        let label = "Torch off"
        let pre = finger.filter { $0.t >= t - 1 && $0.t < t - 0.02 }.map(\.r)
        let post = finger.filter { $0.t >= t && $0.t <= t + 0.9 }
        guard pre.count >= 5, post.count >= 5 else {
            return ChallengeResult(category: .torch, label: label, detected: false, delay: nil, strength: 0)
        }
        let base = DSP.median(pre)
        guard base > 1e-6 else {
            return ChallengeResult(category: .torch, label: label, detected: false, delay: nil, strength: 0)
        }
        let minV = post.map(\.r).min() ?? base
        let drop = (base - minV) / base
        let firstLow = post.first { $0.r < (1 - 0.5 * drop) * base }
        return ChallengeResult(category: .torch, label: label, detected: drop >= minDrop,
                               delay: firstLow.map { $0.t - t }, strength: drop)
    }

    /// Full-screen colour flash: the face colour must move towards the flashed colour (z-score vs. the
    /// second before), and more than towards either of the two other colours.
    public static func detectFlash(face: [RGBSample], t: Double, color: FlashColor, minZ: Double) -> ChallengeResult {
        let label = "Flash \(color.displayName)"
        let pre = face.filter { $0.t >= t - 1 && $0.t < t - 0.02 }
        let post = face.filter { $0.t >= t + 0.03 && $0.t <= t + 0.8 }
        guard pre.count >= 8, post.count >= 5 else {
            return ChallengeResult(category: .flash, label: label, detected: false, delay: nil, strength: 0)
        }
        let mr = DSP.mean(pre.map(\.r)), mg = DSP.mean(pre.map(\.g)), mb = DSP.mean(pre.map(\.b))
        guard mr > 1e-6, mg > 1e-6, mb > 1e-6 else {
            return ChallengeResult(category: .flash, label: label, detected: false, delay: nil, strength: 0)
        }
        func feature(_ s: RGBSample, _ c: FlashColor) -> Double {
            let w = c.weights
            return w.0 * s.r / mr + w.1 * s.g / mg + w.2 * s.b / mb
        }
        var deltas: [FlashColor: Double] = [:]
        var zTarget = 0.0
        var delay: Double?
        for c in FlashColor.allCases {
            let base = pre.map { feature($0, c) }
            let m = DSP.mean(base)
            let sd = max(DSP.stdev(base), 1e-4)
            let peak = post.map { feature($0, c) }.max() ?? m
            deltas[c] = peak - m
            if c == color {
                zTarget = (peak - m) / sd
                delay = post.first { (feature($0, c) - m) / sd > minZ }.map { $0.t - t }
            }
        }
        let target = deltas[color] ?? 0
        let othersMax = FlashColor.allCases.filter { $0 != color }.map { deltas[$0] ?? 0 }.max() ?? 0
        let detected = zTarget >= minZ && target > 0.002 && target > othersMax
        return ChallengeResult(category: .flash, label: label, detected: detected, delay: delay, strength: zTarget)
    }

    static func pct(_ v: Double) -> String { String(format: "%.0f%%", 100 * v) }
}
