import CryptoKit
import Foundation

/// A website's request to be verified, read from the QR code it shows: `pulsar://v?n=<nonce>&s=<site>`.
/// The nonce is fresh per page session, so a proof made for it cannot be replayed elsewhere or later.
public struct WebChallenge: Equatable, Sendable {
    public var nonce: String
    public var site: String

    public init(nonce: String, site: String) {
        self.nonce = nonce; self.site = site
    }

    public static func parse(_ text: String) -> WebChallenge? {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme?.lowercased() == "pulsar" else { return nil }
        let items = c.queryItems ?? []
        guard let n = items.first(where: { $0.name == "n" })?.value, (8...64).contains(n.count),
              n.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        let site = (items.first { $0.name == "s" }?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return WebChallenge(nonce: n, site: site.isEmpty ? "a website" : String(site.prefix(40)))
    }
}

/// The answer the phone shows back as a QR code: "PULSAR1.<payload>.<signature>.<public key>", all
/// base64url. The payload is JSON claims bound to the website's nonce; the signature is ECDSA P-256 /
/// SHA-256 (raw r‖s, what WebCrypto verifies) made by a key that lives in the phone's Secure Enclave and
/// cannot be copied out; the public key (X9.63 uncompressed) lets the website check it is a device it trusts.
public enum HumanProof {
    public static let prefix = "PULSAR1"

    public struct Claims: Codable, Equatable, Sendable {
        /// Format version.
        public var v = 1
        /// The website's nonce.
        public var n: String
        /// Site name, as the website named itself.
        public var s: String
        /// Verdict (only `true` proofs are ever issued).
        public var h: Bool
        /// Confidence, %.
        public var c: Int
        /// Second sensor: finger / chest / wearable.
        public var m: String
        /// Issued at, Unix seconds.
        public var t: Int
        /// Heart rate, bpm.
        public var hr: Int
        /// Face depth relief, mm (TrueDepth), when measured.
        public var d: Int?
        /// Random challenges passed / given, e.g. "5/5".
        public var ch: String
        /// Where the signing key lives: "se" (Secure Enclave) or "sw" (software fallback).
        public var k: String

        public init(n: String, s: String, h: Bool, c: Int, m: String, t: Int, hr: Int, d: Int?, ch: String, k: String) {
            self.n = n; self.s = s; self.h = h; self.c = c; self.m = m; self.t = t; self.hr = hr; self.d = d; self.ch = ch; self.k = k
        }
    }

    public static func claims(for report: AnalysisReport, challenge: WebChallenge, keyKind: String, now: Date = Date()) -> Claims {
        let hr = report.secondHR > 0 ? report.secondHR : report.faceHR
        let passed = report.challenges.filter(\.detected).count
        return Claims(n: challenge.nonce, s: challenge.site, h: report.isHuman, c: Int(report.confidence.rounded()),
                      m: report.mode.rawValue, t: Int(now.timeIntervalSince1970), hr: Int(hr.rounded()),
                      d: report.faceRelief.map { Int(($0 * 1000).rounded()) },
                      ch: "\(passed)/\(report.challenges.count)", k: keyKind)
    }

    public static func payload(_ claims: Claims) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(claims)) ?? Data()
    }

    /// `sign` returns the raw (r‖s) ECDSA P-256 signature over the bytes it is given.
    public static func make(_ claims: Claims, publicKey: Data, sign: (Data) throws -> Data) rethrows -> String {
        let body = payload(claims)
        let sig = try sign(body)
        return [prefix, b64url(body), b64url(sig), b64url(publicKey)].joined(separator: ".")
    }

    /// Checks the format and the signature only (freshness, nonce and trust are the website's job).
    public static func verify(_ text: String) -> (claims: Claims, publicKey: Data)? {
        let p = text.split(separator: ".").map(String.init)
        guard p.count == 4, p[0] == prefix, let body = unb64url(p[1]), let sig = unb64url(p[2]), let pk = unb64url(p[3]),
              let key = try? P256.Signing.PublicKey(x963Representation: pk),
              let s = try? P256.Signing.ECDSASignature(rawRepresentation: sig),
              key.isValidSignature(s, for: body),
              let claims = try? JSONDecoder().decode(Claims.self, from: body) else { return nil }
        return (claims, pk)
    }

    public static func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func unb64url(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}
