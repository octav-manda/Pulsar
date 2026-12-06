import Foundation

/// One averaged colour sample (or, in chest mode, R = mic envelope, G = accelerometer envelope).
public struct RGBSample: Sendable, Equatable {
    public var t: Double
    public var r: Double
    public var g: Double
    public var b: Double
    public init(t: Double, r: Double, g: Double, b: Double) {
        self.t = t; self.r = r; self.g = g; self.b = b
    }
}

/// What provides the second heartbeat signal next to the face.
public enum SecondMode: String, Sendable, CaseIterable {
    /// Back camera + torch, fingertip PPG.
    case finger
    /// Phone pressed on the chest: microphone (heart sounds) + accelerometer (seismocardiography).
    case chest
    /// A Bluetooth LE heart-rate wearable (chest strap / watch broadcasting the standard 0x180D service).
    case wearable

    public var shortName: String {
        switch self {
        case .finger: return "Finger"
        case .chest: return "Chest"
        case .wearable: return "Wearable"
        }
    }
}

public enum FlashColor: String, CaseIterable, Sendable {
    case magenta, cyan, yellow

    public var rgb: (Double, Double, Double) {
        switch self {
        case .magenta: return (1, 0, 1)
        case .cyan: return (0, 1, 1)
        case .yellow: return (1, 1, 0)
        }
    }

    public var displayName: String {
        switch self {
        case .magenta: return "magenta"
        case .cyan: return "cyan"
        case .yellow: return "yellow"
        }
    }

    /// Zero-mean projection weights: the colour direction the skin should move towards.
    public var weights: (Double, Double, Double) {
        let (r, g, b) = rgb
        let m = (r + g + b) / 3
        return (r - m, g - m, b - m)
    }
}

public struct ChallengeResult: Sendable, Equatable {
    public enum Category: Sendable, Equatable { case torch, flash, audio }
    public var category: Category
    public var label: String
    public var detected: Bool
    /// Seconds between the command and the first visible/audible response.
    public var delay: Double?
    public var strength: Double

    public init(category: Category, label: String, detected: Bool, delay: Double?, strength: Double) {
        self.category = category; self.label = label; self.detected = detected
        self.delay = delay; self.strength = strength
    }
}

public enum ChallengeKind: Sendable, Equatable {
    case torchBlink
    case screenFlash(FlashColor)
    /// Already evaluated (audio detection needs the whole recording); duration is used for masking.
    case audioCode(duration: Double, result: ChallengeResult)
}

public struct ChallengeEvent: Sendable, Equatable {
    public var kind: ChallengeKind
    /// Host-clock seconds when the challenge actually started.
    public var t: Double
    public init(kind: ChallengeKind, t: Double) { self.kind = kind; self.t = t }
}

/// What a check verifies, independent of its (log) wording.
public enum CheckKey: String, Sendable {
    case enoughData, faceSeen, secondPresent, facePulse, secondPulse, sameRate, sameHeart, inSync, challenge, colorFlash, beatMatch, beatDelay, face3D
}

public struct Check: Sendable, Identifiable, Equatable {
    public var id: String { key.rawValue }
    public var key: CheckKey
    public var name: String
    public var passed: Bool
    public var detail: String
    /// Non-blocking checks are shown as "bonus" and do not decide the verdict.
    public var blocking: Bool
    public init(_ key: CheckKey, name: String, passed: Bool, detail: String, blocking: Bool) {
        self.key = key; self.name = name; self.passed = passed; self.detail = detail; self.blocking = blocking
    }
}

public struct Thresholds: Sendable, Equatable {
    public var minFaceCoverage = 0.85
    public var minSecondCoverage = 0.85
    /// Face SNR gate on the HRV-tolerant harmonic-comb SNR of `DSP.pulseRate` (Android used −3 dB
    /// on the narrow ±0.1 Hz SNR). Synthetic: a photo (no pulse) has a median of ≈ 1 dB, so like
    /// before this gate only rejects about half of them; the waveform checks are what stop photos.
    /// Real iPhone face scans that the finger confirmed: −1…+5 dB, hence −2 dB.
    public var minFaceSNR = -2.0
    /// Second-signal SNR gate on the harmonic-comb SNR of `DSP.pulseRate` (all harmonics of the
    /// pulse count as signal, so sharp pulses at low heart rates are not penalised): pure noise
    /// stays below ~4.3 dB (p99), synthetic fingers sit around 12 dB (p5 ≈ 6.5 dB).
    public var minSecondSNR = 4.0
    /// Gate on the live 6 s preview before the measurement starts.
    public var liveMinSecondSNR = 2.0
    public var maxHRDiff = 6.0
    public var minCorr = 0.35
    /// Allowed face→second lag window (seconds, positive = second signal later).
    public var lagMin = -0.1
    public var lagMax = 0.3
    public var maxLagSpread = 0.15
    /// Looser lag-spread limit when ρ ≥ `strongCorr` (0 = off).
    public var maxLagSpreadStrong = 0.0
    public var minSegmentCorr = 0.25
    public var minIBIMatch = 0.6
    /// Beat-timing gate ("same heart", beat by beat): the face and second-source beats, aligned
    /// one-to-one at the waveform lag, must cover `minBeatCoverage` of all beats (2M / (Nface +
    /// Nsecond)) with a robust per-beat delay scatter (1.4826·MAD) of at most `maxBeatDelayScatter`.
    /// The pulse transit time of one heart is nearly constant, while another heart at the same mean
    /// rate drifts against it by tens of ms per beat. Synthetic sweep, finger: humans p50 43 ms,
    /// impostors p50 81 ms. When enabled, the mean-rate check is shown but no longer blocks (the
    /// timing gate is strictly stronger) and the face rate is never guided by the contact rate.
    public var useBeatTimingGate = true
    /// Finger mode: both waves are low-passed (zero phase) at this multiple of their OWN rate
    /// before beat peaks are picked; 0 picks them on the band-passed waves. On real 30 fps face
    /// video the systolic peak is jittered by frame noise: genuine delay scatter 28–80 ms raw,
    /// 46–63 ms after a 1.5× low-pass.
    public var beatPeakLowpass = 0.0
    public var minBeatCoverage = 0.6
    public var maxBeatDelayScatter = 0.06
    /// A looser scatter limit that applies only when the waveforms agree strongly (ρ ≥ `strongCorr`):
    /// frame-noise jitter on the face peaks should not fail a scan whose whole wave clearly matches.
    /// 0 disables it.
    public var maxBeatDelayScatterStrong = 0.0
    /// Scatter limit when the match is strong (ρ ≥ strongCorr) AND the lag is steady (spread ≤ maxLagSpread):
    /// the whole wave lines up throughout, so per-beat jitter is face-peak noise. 0 = off.
    public var maxBeatDelayScatterSteady = 0.0
    public var strongCorr = 1.0
    public var minTorchDrop = 0.25
    /// TrueDepth face relief (metres, see FaceRelief); 0 turns the check off. iPhone 14 Plus at ~30 cm:
    /// a real face 32–42 mm (median 39.5 over 165 depth frames), a face shown on a screen 1.7–2.4 mm.
    public var minFaceRelief = 0.012
    /// Depth measurements needed (with ≥ 50 % valid pixels) before the relief check applies; with
    /// fewer (no TrueDepth, glasses, sunlight) it is skipped rather than failing a real person.
    public var minReliefSamples = 10
    public var minFlashZ = 4.0
    /// How many screen flashes may be missed (a blink during a 400 ms flash should not fail a real person).
    public var allowedMissedFlashes = 1

    public init() {}

    /// Finger mode, calibrated on real iPhone 14 Plus scans (CrossPairTests: 7 genuine scans with
    /// a correct face rate vs. 110 cross pairs "face of session A + finger of session B" and 44
    /// own-face/time-shifted-finger pairs) together with the synthetic impostor sweep.
    /// Genuine: ρ 0.52–0.69, lag spread 5–51 ms, coverage 77–97 %, delay scatter 46–63 ms.
    /// Real impostor pairs: ρ ≤ 0.53, and none has both ρ ≥ 0.45 and lag spread ≤ 65 ms.
    public static let finger: Thresholds = {
        var t = Thresholds()
        t.minCorr = 0.45
        // Face → finger delay window. With the finger wave oriented by its shape, real scans sit at
        // −138…+8 ms (user −17…−52, second person −108/−138; the phone's two camera pipelines add their
        // own offset). Same width as before, shifted: real impostors 3 → 4 of 1008, synthetic 25 → 20.
        t.lagMin = -0.25
        t.lagMax = 0.15
        t.maxLagSpread = 0.065
        // A second real person (2 scans) drifted 89 and 123 ms: the face-to-finger delay itself moves
        // during 30 s. No real impostor pair (598) reaches ρ 0.60, and on the synthetic sweep 130 → 200 ms
        // adds one impostor in 760, so allow 200 ms when ρ ≥ 0.60 (same strong-match rule as the scatter
        // limit below). Set at the user's request.
        t.maxLagSpreadStrong = 0.20
        // 75 ms flat, or 85 ms when ρ ≥ 0.60. With 20 real sessions, genuine scans reach 76–83 ms, but
        // so do real impostor pairs (84–85 ms) — those all have ρ ≤ 0.54, the genuine ones at 76 ms ρ 0.67.
        t.maxBeatDelayScatter = 0.075
        t.maxBeatDelayScatterStrong = 0.085
        // …and 110 ms when ρ ≥ 0.60 and the lag spread is ≤ 65 ms: a real right-hand scan (ρ 0.62, spread
        // 35 ms, scatter 95 ms) failed only here; no real (1138) or synthetic impostor gets in through it.
        t.maxBeatDelayScatterSteady = 0.11
        t.strongCorr = 0.60
        t.beatPeakLowpass = 1.5
        // A real fingertip goes black when the torch turns off: 48/48 real blinks dropped 95–100 %.
        // A screen held to the camera lights itself, so require 80 % (was 25 %).
        t.minTorchDrop = 0.80
        return t
    }()

    /// Chest mode: heart sounds come *before* the face pulse.
    public static var chest: Thresholds {
        var t = Thresholds()
        t.minCorr = 0.45
        t.lagMin = -0.5
        t.lagMax = 0.05
        t.minSegmentCorr = 0.35
        t.minSecondSNR = 3.0 // chest envelopes still use the HRV-tolerant peak SNR (DSP.heartRate)
        t.useBeatTimingGate = false // heart-sound timing is not calibrated yet: rate gate + bonus check
        return t
    }

    /// Wearable mode: beat times come over BLE with an unknown (but constant) latency, and the
    /// wearable may measure the R-wave (strap, earlier) or the wrist pulse (watch, later).
    public static var wearable: Thresholds {
        var t = Thresholds()
        t.minCorr = 0.45          // synthetic tests: same heart ≥ 0.52 (95 %), other heart < 0.41 (95 %)
        t.lagMin = -0.6
        t.lagMax = 0.3
        t.maxLagSpread = 0.15
        t.minSegmentCorr = 0.4
        t.minSecondSNR = -99 // the reference wave is synthesised from beats; SNR is meaningless
        t.maxBeatDelayScatter = 0.05 // strap beat times are exact, only the face side jitters
        return t
    }

    public static func forMode(_ m: SecondMode) -> Thresholds {
        switch m {
        case .finger: return .finger
        case .chest: return .chest
        case .wearable: return .wearable
        }
    }
}

public struct AnalysisReport: Sendable {
    public var mode: SecondMode
    public var faceHR: Double
    public var secondHR: Double
    public var faceSNR: Double
    public var secondSNR: Double
    public var channel: String
    public var corr: Double
    /// Waveform lag from cross-correlation (seconds, positive = second signal later than face).
    public var lag: Double
    public var segmentCorrMedian: Double
    public var lagSpread: Double
    /// Beat alignment coverage (symmetric since the beat-timing gate; see `beatCoverage`).
    public var ibiMatchRatio: Double
    public var ibiCorr: Double?
    /// Median per-beat delay between matched beats (seconds) — the "finger vs face" pulse transit difference.
    public var beatPTT: Double?
    /// Inter-beat intervals (seconds) of matched beat pairs, same length, aligned.
    public var faceIBI: [Double]
    public var secondIBI: [Double]
    public var faceCoverage: Double
    public var secondCoverage: Double
    public var challenges: [ChallengeResult]
    public var checks: [Check]
    public var isHuman: Bool
    public var confidence: Double
    public var faceWave: [Double]
    public var secondWave: [Double]
    public var fs: Double
    /// How the face pulse was obtained (projection, regions and their weights, motion gating), for logs.
    public var faceMethod: String = ""
    /// Symmetric coverage of the one-to-one beat alignment, 2M / (Nface + Nsecond) (also in `ibiMatchRatio`).
    public var beatCoverage: Double = 0
    /// Robust scatter (1.4826·MAD, seconds) of the per-beat second − face delays.
    public var delayScatter: Double? = nil
    /// Median absolute difference of aligned consecutive inter-beat intervals (seconds).
    public var ibiMAE: Double? = nil
    /// Per-beat second − face delays (seconds) of the aligned beats, in chronological order.
    public var beatDelays: [Double] = []
    /// Median TrueDepth face relief (metres) over the scan, and how many measurements it used.
    public var faceRelief: Double? = nil
    public var reliefSamples = 0

    public static func empty(mode: SecondMode, challenges: [ChallengeResult], faceCoverage: Double,
                             secondCoverage: Double, reason: String) -> AnalysisReport {
        AnalysisReport(mode: mode, faceHR: 0, secondHR: 0, faceSNR: -99, secondSNR: -99, channel: "-",
                       corr: 0, lag: 0, segmentCorrMedian: 0, lagSpread: 0, ibiMatchRatio: 0, ibiCorr: nil,
                       beatPTT: nil, faceIBI: [], secondIBI: [], faceCoverage: faceCoverage,
                       secondCoverage: secondCoverage, challenges: challenges,
                       checks: [Check(.enoughData, name: "Enough data", passed: false, detail: reason, blocking: true)],
                       isHuman: false, confidence: 0, faceWave: [], secondWave: [], fs: DSP.fs)
    }
}

public struct LiveWaves: Sendable {
    public var face: [Double]
    public var second: [Double]
    public var faceHR: Double?
    public var secondHR: Double?
    public var faceSNR: Double?
    public var secondSNR: Double?
    public init(face: [Double], second: [Double], faceHR: Double?, secondHR: Double?, faceSNR: Double?, secondSNR: Double?) {
        self.face = face; self.second = second; self.faceHR = faceHR; self.secondHR = secondHR
        self.faceSNR = faceSNR; self.secondSNR = secondSNR
    }
}

/// Small deterministic RNG (SplitMix64) so decoys / tests are reproducible.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// One front-camera frame split by face region (shared contract between capture and analysis).
/// `regions` always has the same order: forehead, left cheek, right cheek (more may be appended).
/// Each entry is the mean colour over the skin pixels of that region, or nil when the region was
/// not usable in this frame. `skinFraction[i]` is the fraction of region i's pixels classified as
/// skin (0…1), a per-frame quality hint.
public struct FaceRegions: Sendable, Equatable {
    public var t: Double
    public var regions: [RGBSample?]
    public var skinFraction: [Double]
    public init(t: Double, regions: [RGBSample?], skinFraction: [Double]) {
        self.t = t; self.regions = regions; self.skinFraction = skinFraction
    }
}
