import CryptoKit
import Foundation

/// The short-lived "I am human" token, same format as the Android app:
/// base64(json) + "." + base64(HMAC-SHA256(base64(json))).
///
/// NOTE: the key is the demo key from the Android build. Anyone who has the app can forge tokens;
/// a real deployment needs a server-issued nonce and a device-bound key (App Attest / Play Integrity).
public enum HumanToken {
    public static let demoKey = "PULSAR-demo-key-2080"

    public static func issue(confidence: Double, now: Date = Date(), nonce: UUID = UUID()) -> String {
        let exp = Int(now.timeIntervalSince1970) + 120
        let json = "{\"conf\":\(Int(confidence)),\"exp\":\(exp),\"human\":true,\"nonce\":\"\(nonce.uuidString.lowercased())\"}"
        let body = Data(json.utf8).base64EncodedString()
        let mac = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: SymmetricKey(data: Data(demoKey.utf8)))
        return body + "." + Data(mac).base64EncodedString()
    }

    public static func verify(_ token: String, now: Date = Date()) -> Bool {
        let parts = token.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2, let sig = Data(base64Encoded: parts[1]),
              let json = Data(base64Encoded: parts[0]),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let exp = obj["exp"] as? Int else { return false }
        let ok = HMAC<SHA256>.isValidAuthenticationCode(sig, authenticating: Data(parts[0].utf8),
                                                       using: SymmetricKey(data: Data(demoKey.utf8)))
        return ok && exp >= Int(now.timeIntervalSince1970)
    }
}
