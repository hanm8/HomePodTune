// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// Designs a cascade of peaking biquads, one per band, that realises a per-band gain curve.
/// Minimum-phase, so it adds no delay (unlike the linear-phase FIR it replaced) and can
/// resolve narrow bass bands. Neighbouring sections overlap, so the section gains are
/// solved for rather than set directly.
public final class GraphicEQ {
    public static let coefsPerSection = 5 // b0 b1 b2 a1 a2, a0 normalised to 1
    public static let maxSectionGainDb: Double = 18

    private let fs: Double
    private let q: [Double]
    /// Inverse of the interaction matrix: dB at centre i per dB of section j.
    private let inverse: [[Double]]

    public init(sampleRate: Float) {
        fs = Double(sampleRate)
        // Each section is ~1.3 bands wide: wide enough that the sum is smooth between centres.
        q = Bands.halfWidthOct.map { h in
            let bw = 1.3 * 2 * Double(h)
            return sqrt(pow(2, bw)) / (pow(2, bw) - 1)
        }
        let n = Bands.count
        let proto = 6.0
        var m = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for j in 0..<n {
            let c = GraphicEQ.peaking(f: Double(Bands.centers[j]), gainDb: proto, q: q[j], fs: fs)
            for i in 0..<n { m[i][j] = GraphicEQ.sectionDb(c, f: Double(Bands.centers[i]), fs: fs) / proto }
        }
        inverse = GraphicEQ.invert(m)
    }

    /// Returns the flat coefficient array (5 per section) and the response it realises at the band centres.
    public func design(targetDb: [Float]) -> (coefs: [Double], realisedDb: [Float]) {
        let n = Bands.count
        precondition(targetDb.count == n)
        let t = targetDb.map(Double.init)
        var g = [Double](repeating: 0, count: n)
        var coefs = sections(g)
        // Section responses are only roughly proportional to their gain in dB, so iterate.
        for _ in 0..<5 {
            let r = responseDb(coefs, at: Bands.centers).map(Double.init)
            for i in 0..<n {
                var d = 0.0
                for j in 0..<n { d += inverse[i][j] * (t[j] - r[j]) }
                g[i] = max(-GraphicEQ.maxSectionGainDb, min(GraphicEQ.maxSectionGainDb, g[i] + d))
            }
            coefs = sections(g)
        }
        return (coefs, responseDb(coefs, at: Bands.centers))
    }

    /// Magnitude response of a coefficient array at the given frequencies, dB.
    public func responseDb(_ coefs: [Double], at freqs: [Float]) -> [Float] {
        freqs.map { f in
            var db = 0.0
            for s in stride(from: 0, to: coefs.count, by: 5) {
                db += GraphicEQ.sectionDb(Array(coefs[s..<s + 5]), f: Double(f), fs: fs)
            }
            return Float(db)
        }
    }

    /// True if every section is a stable filter with finite coefficients.
    public static func isStable(_ coefs: [Double]) -> Bool {
        for s in stride(from: 0, to: coefs.count, by: 5) {
            let a1 = coefs[s + 3], a2 = coefs[s + 4]
            guard coefs[s..<s + 5].allSatisfy({ $0.isFinite }), abs(a2) < 1, abs(a1) < 1 + a2 else { return false }
        }
        return true
    }

    private func sections(_ gainsDb: [Double]) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(gainsDb.count * 5)
        for (b, g) in gainsDb.enumerated() {
            out += GraphicEQ.peaking(f: Double(Bands.centers[b]), gainDb: g, q: q[b], fs: fs)
        }
        return out
    }

    static func peaking(f: Double, gainDb: Double, q: Double, fs: Double) -> [Double] {
        let a = pow(10, gainDb / 40), w = 2 * Double.pi * f / fs, al = sin(w) / (2 * q)
        let a0 = 1 + al / a
        return [(1 + al * a) / a0, -2 * cos(w) / a0, (1 - al * a) / a0, -2 * cos(w) / a0, (1 - al / a) / a0]
    }

    static func sectionDb(_ c: [Double], f: Double, fs: Double) -> Double {
        let w = 2 * Double.pi * f / fs, c1 = cos(w), c2 = cos(2 * w)
        let num = c[0] * c[0] + c[1] * c[1] + c[2] * c[2] + 2 * (c[0] * c[1] + c[1] * c[2]) * c1 + 2 * c[0] * c[2] * c2
        let den = 1 + c[3] * c[3] + c[4] * c[4] + 2 * (c[3] + c[3] * c[4]) * c1 + 2 * c[4] * c2
        return 10 * log10(max(num, 1e-30) / max(den, 1e-30))
    }

    /// Gauss–Jordan inverse with partial pivoting.
    static func invert(_ m: [[Double]]) -> [[Double]] {
        let n = m.count
        var a = m
        var inv = (0..<n).map { i in (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        for col in 0..<n {
            let pivot = (col..<n).max { abs(a[$0][col]) < abs(a[$1][col]) }!
            a.swapAt(col, pivot)
            inv.swapAt(col, pivot)
            let p = a[col][col]
            for k in 0..<n { a[col][k] /= p; inv[col][k] /= p }
            for row in 0..<n where row != col {
                let f = a[row][col]
                guard f != 0 else { continue }
                for k in 0..<n { a[row][k] -= f * a[col][k]; inv[row][k] -= f * inv[col][k] }
            }
        }
        return inv
    }
}

/// Runs a biquad cascade in place. Realtime-safe: no allocation after init, double-precision
/// state (single precision is too noisy for narrow filters at 40 Hz).
public final class BiquadCascade {
    public let sections: Int
    private let c: UnsafeMutablePointer<Double>
    private let z: UnsafeMutablePointer<Double>

    public init(sections: Int) {
        self.sections = sections
        c = .allocate(capacity: sections * 5)
        z = .allocate(capacity: sections * 2)
        c.initialize(repeating: 0, count: sections * 5)
        z.initialize(repeating: 0, count: sections * 2)
        for s in 0..<sections { c[s * 5] = 1 } // identity
    }

    deinit {
        c.deallocate()
        z.deallocate()
    }

    /// Copies `sections * 5` coefficients. The filter state is kept, so a small change is click-free.
    public func load(_ src: UnsafePointer<Double>) { c.update(from: src, count: sections * 5) }

    public func reset() { z.update(repeating: 0, count: sections * 2) }

    public func process(_ x: UnsafeMutablePointer<Double>, count: Int) {
        for s in 0..<sections {
            let b0 = c[s * 5], b1 = c[s * 5 + 1], b2 = c[s * 5 + 2], a1 = c[s * 5 + 3], a2 = c[s * 5 + 4]
            var z1 = z[s * 2], z2 = z[s * 2 + 1]
            for i in 0..<count { // transposed direct form II
                let v = x[i]
                let y = b0 * v + z1
                z1 = b1 * v - a1 * y + z2
                z2 = b2 * v - a2 * y
                x[i] = y
            }
            z[s * 2] = z1
            z[s * 2 + 1] = z2
        }
    }
}
