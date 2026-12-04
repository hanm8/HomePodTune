// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// Long-term estimate of the room response shape and the correction derived from it.
public struct RoomModel {
    public static let cohThreshold: Float = 0.5
    public static let minUpdates = 3
    public static let maxCutDb: Float = 12
    /// Level reference: the midrange, where the response is most trustworthy. Using a fixed
    /// range keeps "0 dB" from drifting toward the bass now that bass has twice as many bands.
    static let anchorHz: ClosedRange<Float> = 400...2000
    static let slewDbPerStep: Float = 1

    /// Per-band response relative to the overall level, dB.
    public private(set) var shape = [Float](repeating: 0, count: Bands.count)
    public private(set) var updates = [Int](repeating: 0, count: Bands.count)
    /// Running average of each band's coherence; a band that is usually incoherent is not a measurement.
    public private(set) var cohAvg = [Float](repeating: 0, count: Bands.count)
    /// A band becomes trusted once its coherence has averaged above the threshold, and then
    /// stays trusted until Reset.
    private var valid = [Bool](repeating: false, count: Bands.count)
    /// Correction currently requested per band, dB.
    public private(set) var gains = [Float](repeating: 0, count: Bands.count)
    public var enabled = true { didSet { if !enabled { gains = gains.map { _ in 0 } } } }
    public var strength: Float = 1
    /// Target: how much louder bass should be than the midrange (a shelf, full below 80 Hz and
    /// gone by 300 Hz). A response that measures flat in a room sounds thin.
    public var bassShelfDb: Float = 5
    /// Target: gentle roll-off above 1 kHz.
    public var trebleSlopeDbPerOctave: Float = -1

    public init() {}

    public mutating func reset() {
        shape = shape.map { _ in 0 }
        updates = updates.map { _ in 0 }
        cohAvg = cohAvg.map { _ in 0 }
        valid = valid.map { _ in false }
        gains = gains.map { _ in 0 }
    }

    public func isValid(_ b: Int) -> Bool { valid[b] }

    private static func isAnchor(_ b: Int) -> Bool { anchorHz.contains(Bands.centers[b]) }

    public mutating func update(_ r: CycleResult) {
        guard r.locked else { return }
        for b in 0..<Bands.count { cohAvg[b] += 0.15 * (r.bandCoh[b] - cohAvg[b]) }
        let good = (0..<Bands.count).filter { r.bandCoh[$0] >= RoomModel.cohThreshold }
        guard good.count >= 6 else { return }
        // Overall level (mic gain, HomePod volume) is unknown and can change; remove it each
        // cycle using the bands we already know, so only the shape is averaged.
        let anchors = good.filter(RoomModel.isAnchor)
        let level = median((anchors.count >= 3 ? anchors : good).map { r.bandDb[$0] - (updates[$0] > 0 ? shape[$0] : 0) })
        for b in good {
            let v = r.bandDb[b] - level
            // Low bands come from a 6 s window, so they are averaged more slowly.
            let alpha: Float = Bands.isLow(b) ? 0.08 : 0.15
            if updates[b] == 0 { shape[b] = v } else { shape[b] += alpha * (v - shape[b]) }
            updates[b] += 1
        }
        for b in 0..<Bands.count {
            // Once measured, a band stays known. Otherwise talk (which has no deep bass) would make
            // the bass bands drop out and the bass correction would come and go with the content.
            if cohAvg[b] >= RoomModel.cohThreshold && updates[b] >= RoomModel.minUpdates { valid[b] = true }
        }
    }

    /// Measured response per band relative to the midrange level (dB); nil where unknown.
    public func deviation() -> [Float?] {
        let known = (0..<Bands.count).filter(isValid)
        guard !known.isEmpty else { return Array(repeating: nil, count: Bands.count) }
        let anchors = known.filter(RoomModel.isAnchor)
        let mid = median((anchors.isEmpty ? known : anchors).map { shape[$0] })
        return (0..<Bands.count).map { isValid($0) ? shape[$0] - mid : nil }
    }

    /// Shape of the target response (dB, 0 in the midrange).
    public func targetShape(_ hz: Float) -> Float {
        let t = min(1, max(0, logf(hz / 80) / logf(300.0 / 80)))
        let shelf = bassShelfDb * 0.5 * (1 + cosf(.pi * t))
        return shelf + trebleSlopeDbPerOctave * max(0, log2f(hz / 1000))
    }

    /// How strongly a band is corrected. Full strength through the range where the room
    /// dominates, half strength in the midrange, nothing where the mic can't be trusted.
    public static func weight(_ hz: Float) -> Float {
        if hz <= 450 { return 1 }
        if hz <= 1000 { return 1 - 0.5 * log2f(hz / 450) / log2f(1000.0 / 450) }
        return max(0, 0.5 * (1 - log2f(hz / 1000) / 2)) // zero at 4 kHz
    }

    /// Boosting fills dips that are usually cancellations (which boosting can't fix) and costs
    /// headroom, so allow little of it, least of all in the bass.
    static func maxBoost(_ hz: Float) -> Float { hz < 450 ? 2 : 4 }

    /// Error of each band vs the target, and the level the target sits at.
    private func targetError() -> (err: [Float?], centre: Float) {
        let dev = deviation()
        var err = [Float?](repeating: nil, count: Bands.count)
        for b in 0..<Bands.count {
            if let d = dev[b] { err[b] = d - targetShape(Bands.centers[b]) }
        }
        // Above the crossover, smooth broadly (about an octave): only the overall tonal
        // balance is worth correcting there. Below it, keep every band: resonances are narrow.
        var smooth = err
        let taps: [Float] = [1, 2, 3, 2, 1]
        for b in 0..<Bands.count where !Bands.isLow(b) && err[b] != nil {
            var sum: Float = 0, wsum: Float = 0
            for (i, w) in taps.enumerated() {
                let n = b + i - 2
                if n >= 0, n < Bands.count, !Bands.isLow(n), let e = err[n] { sum += w * e; wsum += w }
            }
            smooth[b] = sum / wsum
        }
        let anchors = (0..<Bands.count).compactMap { RoomModel.isAnchor($0) ? smooth[$0] : nil }
        let fallback = (0..<Bands.count).compactMap { RoomModel.weight(Bands.centers[$0]) > 0 ? smooth[$0] : nil }
        let basis = anchors.isEmpty ? fallback : anchors
        return (smooth, basis.isEmpty ? 0 : median(basis))
    }

    /// The response the correction aims for, on the same scale as `deviation()`. Nil until measured.
    public func targetCurve() -> [Float]? {
        guard (0..<Bands.count).contains(where: isValid) else { return nil }
        let centre = targetError().centre
        return Bands.centers.map { targetShape($0) + centre }
    }

    /// Moves the requested gains one step toward the target and returns them.
    @discardableResult
    public mutating func step() -> [Float] {
        let (err, centre) = targetError()
        for b in 0..<Bands.count {
            var target: Float = 0
            if enabled, let e = err[b] {
                let f = Bands.centers[b]
                target = min(RoomModel.maxBoost(f), max(-RoomModel.maxCutDb, -(e - centre) * RoomModel.weight(f) * strength))
            }
            let delta = target - gains[b]
            gains[b] += max(-RoomModel.slewDbPerStep, min(RoomModel.slewDbPerStep, delta))
        }
        return gains
    }

    private func median(_ v: [Float]) -> Float {
        let s = v.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }
}
