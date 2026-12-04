// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// A stereo delay whose length glides between 0 and `fullDelay` samples by playing very
/// slightly slow or fast, so a delay can be brought in or out without repeating or skipping
/// any sound. At either end the output is bit-exact (no interpolation). Realtime-safe.
public final class GlideDelay {
    public let fullDelay: Int
    /// Speed difference while gliding (0.025 = 2.5 %, about a third of a semitone).
    public let rate: Double
    public private(set) var delay = 0.0
    private let mask: Int
    private let bufL: UnsafeMutablePointer<Float>
    private let bufR: UnsafeMutablePointer<Float>
    private var w = 0

    public init(fullDelay: Int, rate: Double = 0.025) {
        self.fullDelay = fullDelay
        self.rate = rate
        var cap = 2
        while cap < fullDelay + 4 { cap *= 2 }
        mask = cap - 1
        bufL = .allocate(capacity: cap); bufL.initialize(repeating: 0, count: cap)
        bufR = .allocate(capacity: cap); bufR.initialize(repeating: 0, count: cap)
    }

    deinit { bufL.deallocate(); bufR.deallocate() }

    public func reset() {
        bufL.update(repeating: 0, count: mask + 1)
        bufR.update(repeating: 0, count: mask + 1)
        delay = 0
    }

    /// Delays `l`/`r` in place, moving toward the full delay (`engage`) or toward none.
    /// Returns true if the delay was exactly `fullDelay` for the whole block.
    @discardableResult
    public func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int, engage: Bool) -> Bool {
        let full = Double(fullDelay)
        var allFull = delay == full
        for i in 0..<frames {
            bufL[w] = l[i]; bufR[w] = r[i]
            delay = engage ? min(full, delay + rate) : max(0, delay - rate)
            if delay != full { allFull = false }
            let whole = Int(delay), frac = Float(delay - Double(whole))
            let a = (w - whole) & mask
            if frac == 0 {
                l[i] = bufL[a]; r[i] = bufR[a]
            } else {
                let b = (a - 1) & mask
                l[i] = bufL[a] + frac * (bufL[b] - bufL[a])
                r[i] = bufR[a] + frac * (bufR[b] - bufR[a])
            }
            w = (w + 1) & mask
        }
        return allFull
    }
}
