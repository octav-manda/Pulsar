import CryptoKit
import Foundation
import PulseCore

/// The phone's signing key for website proofs. It is generated inside the Secure Enclave and never
/// leaves it: the app only keeps an opaque handle that works on this one device. Falls back to a
/// software key where there is no Secure Enclave (the simulator); proofs say which one signed.
final class DeviceKey: @unchecked Sendable {
    static let shared = DeviceKey()

    let publicKey: Data
    let kind: String
    private let signer: (Data) throws -> Data

    private init() {
        let d = UserDefaults.standard
        if SecureEnclave.isAvailable {
            do {
                let key: SecureEnclave.P256.Signing.PrivateKey
                if let blob = d.data(forKey: "pulsar.proofKey.se"),
                   let k = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob) {
                    key = k
                } else {
                    key = try SecureEnclave.P256.Signing.PrivateKey()
                    d.set(key.dataRepresentation, forKey: "pulsar.proofKey.se")
                }
                publicKey = key.publicKey.x963Representation
                kind = "se"
                signer = { try key.signature(for: $0).rawRepresentation }
                return
            } catch {
                Log.error("secure enclave key unavailable: \(error)")
            }
        }
        let key: P256.Signing.PrivateKey
        if let raw = d.data(forKey: "pulsar.proofKey.sw"), let k = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            key = k
        } else {
            key = P256.Signing.PrivateKey()
            d.set(key.rawRepresentation, forKey: "pulsar.proofKey.sw")
        }
        publicKey = key.publicKey.x963Representation
        kind = "sw"
        signer = { try key.signature(for: $0).rawRepresentation }
    }

    func proof(for report: AnalysisReport, challenge: WebChallenge) -> String? {
        let claims = HumanProof.claims(for: report, challenge: challenge, keyKind: kind)
        do {
            return try HumanProof.make(claims, publicKey: publicKey, sign: signer)
        } catch {
            Log.error("proof signing failed: \(error)")
            return nil
        }
    }

    /// Short, human-comparable fingerprint (also shown by the website).
    var fingerprint: String {
        SHA256.hash(data: publicKey).prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
