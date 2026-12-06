import Foundation

/// Bluetooth SIG Heart Rate Measurement (characteristic 0x2A37) parsing and beat-time reconstruction.
public enum HeartRateMeasurement {
    public struct Parsed: Sendable, Equatable {
        public var bpm: Int
        public var sensorContact: Bool?
        /// RR intervals in seconds, oldest first.
        public var rr: [Double]
    }

    public static func parse(_ data: [UInt8]) -> Parsed? {
        guard data.count >= 2 else { return nil }
        let flags = data[0]
        var i = 1
        let bpm: Int
        if flags & 0x01 != 0 {
            guard data.count >= 3 else { return nil }
            bpm = Int(data[1]) | Int(data[2]) << 8
            i = 3
        } else {
            bpm = Int(data[1])
            i = 2
        }
        let contactSupported = flags & 0x04 != 0
        let contact: Bool? = contactSupported ? (flags & 0x02 != 0) : nil
        if flags & 0x08 != 0 { i += 2 } // energy expended
        var rr: [Double] = []
        if flags & 0x10 != 0 {
            while i + 1 < data.count {
                let v = Int(data[i]) | Int(data[i + 1]) << 8
                rr.append(Double(v) / 1024)
                i += 2
            }
        }
        return Parsed(bpm: bpm, sensorContact: contact, rr: rr)
    }
}

/// Turns RR intervals (which carry no absolute time) into beat times on the host clock.
///
/// The strap's RR sum is a precise clock; only its offset to the phone clock is unknown. Every
/// notification's last beat happened *before* the notification arrived, so
/// offset ≤ arrival − cumulativeRR for every notification; the tightest bound (smallest value)
/// is the notification with the least latency. Strap clock drift (~50 ppm) is negligible over 30 s.
public struct BeatClock: Sendable {
    private var cumulative: [Double] = []   // cumulative RR at each beat (strap time)
    private var sum = 0.0
    private var offset = Double.infinity
    public private(set) var notifications = 0
    public private(set) var notificationsWithRR = 0
    public private(set) var lastBPM: Int?
    public private(set) var lastArrival: Double?

    public init() {}

    public mutating func reset() { self = BeatClock() }

    public mutating func add(_ m: HeartRateMeasurement.Parsed, arrival: Double) {
        notifications += 1
        lastBPM = m.bpm
        lastArrival = arrival
        guard !m.rr.isEmpty else { return }
        notificationsWithRR += 1
        if cumulative.isEmpty { cumulative.append(0) } // the beat that opens the first interval
        for r in m.rr where r > 0.2 && r < 2.5 {
            sum += r
            cumulative.append(sum)
        }
        offset = min(offset, arrival - sum)
    }

    /// Beat times on the host clock (empty until the first RR arrives).
    public var beats: [Double] {
        guard offset.isFinite else { return [] }
        return cumulative.map { $0 + offset }
    }

    public var hasRR: Bool { notificationsWithRR > 0 }

    /// Fraction of [start, end] covered by RR intervals.
    public func coverage(start: Double, end: Double) -> Double {
        let b = beats
        guard b.count >= 2, end > start else { return 0 }
        var covered = 0.0
        for (t0, t1) in zip(b, b.dropFirst()) {
            covered += max(0, min(t1, end) - max(t0, start))
        }
        return min(1, covered / (end - start))
    }
}
