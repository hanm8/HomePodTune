// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// Speech-clarity curve, applied to the centre (mid) signal only, where dialogue sits.
/// Lifts the consonant/presence range and trims the low end that masks speech.
public enum DialogueCurve {
    public static let maxAmountDb: Float = 4

    /// Per-band gain in dB for a given amount (0…maxAmountDb).
    public static func gains(amountDb: Float) -> [Float] {
        Bands.centers.map { f in
            // Presence lift: ramps in 500 Hz→1 kHz, full 1–4 kHz, ramps out by 8 kHz.
            let up = min(1, max(0, log2f(f / 500)))
            let down = min(1, max(0, 1 - log2f(f / 4000)))
            // Low trim: half the amount below 150 Hz, gone by 300 Hz.
            let low = min(1, max(0, 1 - log2f(f / 150)))
            return amountDb * (up * down - 0.5 * low)
        }
    }
}
