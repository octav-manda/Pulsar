import XCTest
@testable import PulseCore

final class FaceReliefTests: XCTestCase {
    /// Depth-map-like grid over a face box: 60×80 points, 1 px ≈ 2 mm at ~35 cm.
    private func grid(_ depth: (Double, Double) -> Double, noise: Double = 0.0015) -> ([Double], [Double], [Double]) {
        var g = SystemRandomNumberGenerator()
        var x: [Double] = [], y: [Double] = [], z: [Double] = []
        for j in 0..<80 { for i in 0..<60 {
            let u = (Double(i) - 30) / 30, v = (Double(j) - 40) / 40 // −1…1 across the box
            x.append(Double(i)); y.append(Double(j))
            let n = noise * (Double.random(in: -1...1, using: &g) + Double.random(in: -1...1, using: &g))
            z.append(depth(u, v) + n)
        } }
        return (x, y, z)
    }

    func testFlatScreenIsFlatEvenWhenTilted() throws {
        for tilt in [0.0, 0.05, 0.12] { // up to 12 cm depth change across the box (~45°)
            let (x, y, z) = grid { u, v in 0.35 + tilt * u + 0.3 * tilt * v }
            let r = try XCTUnwrap(FaceRelief.measure(x: x, y: y, z: z))
            XCTAssertLessThan(r, 0.006, "flat at tilt \(tilt): \(r)")
        }
    }

    func testFaceHasRelief() throws {
        // Cheeks/forehead curve away (~2.5 cm at the edges), nose sticks out ~2 cm in the middle.
        let (x, y, z) = grid { u, v in
            let curve = 0.025 * (u * u) + 0.012 * (v * v)
            let nose = 0.02 * exp(-(u * u) / 0.02 - pow(v - 0.05, 2) / 0.12)
            return 0.35 + curve - nose + 0.03 * u // also tilted
        }
        let r = try XCTUnwrap(FaceRelief.measure(x: x, y: y, z: z))
        XCTAssertGreaterThan(r, 0.015, "face relief \(r)")
    }

    func testBackgroundAtTheEdgeIsIgnored() throws {
        let (x, y, z0) = grid { _, _ in 0.35 }
        let z = z0.enumerated().map { $0.offset % 60 < 4 ? 1.5 : $0.element } // wall behind, left edge
        let r = try XCTUnwrap(FaceRelief.measure(x: x, y: y, z: z))
        XCTAssertLessThan(r, 0.006)
    }
}
