import CryptoKit
import XCTest
@testable import PulseCore

final class HumanProofTests: XCTestCase {
    func testParsesTheWebsiteCode() throws {
        let c = try XCTUnwrap(WebChallenge.parse("pulsar://v?n=Ab3_x-9QkLm2&s=Aurora%20Bank"))
        XCTAssertEqual(c, WebChallenge(nonce: "Ab3_x-9QkLm2", site: "Aurora Bank"))
        XCTAssertNil(WebChallenge.parse("https://example.com/?n=Ab3_x-9QkLm2"))
        XCTAssertNil(WebChallenge.parse("pulsar://v?n=short"))
        XCTAssertNil(WebChallenge.parse("pulsar://v?n=bad%20nonce%20here"))
        XCTAssertEqual(WebChallenge.parse("pulsar://v?n=Ab3_x-9QkLm2")?.site, "a website")
    }

    func testSignedProofVerifiesAndTamperingIsCaught() throws {
        let key = P256.Signing.PrivateKey()
        let claims = HumanProof.Claims(n: "Ab3_x-9QkLm2", s: "Aurora Bank", h: true, c: 83, m: "finger",
                                       t: 1_765_000_000, hr: 83, d: 36, ch: "5/5", k: "sw")
        let proof = try HumanProof.make(claims, publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).rawRepresentation
        }
        let (got, pk) = try XCTUnwrap(HumanProof.verify(proof))
        XCTAssertEqual(got, claims)
        XCTAssertEqual(pk, key.publicKey.x963Representation)
        print("proof (\(proof.count) chars): \(proof)")

        // Change one claim (confidence 83 → 99) but keep the signature: must fail.
        var parts = proof.split(separator: ".").map(String.init)
        var forged = claims; forged.c = 99
        parts[1] = HumanProof.b64url(HumanProof.payload(forged))
        XCTAssertNil(HumanProof.verify(parts.joined(separator: ".")))
        // A different key's public key with the original signature: must fail.
        parts = proof.split(separator: ".").map(String.init)
        parts[3] = HumanProof.b64url(P256.Signing.PrivateKey().publicKey.x963Representation)
        XCTAssertNil(HumanProof.verify(parts.joined(separator: ".")))
    }
}
