// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// What kind of programme is playing, as far as tone shaping is concerned.
public enum ContentKind: String, CaseIterable {
    case speech   // talk, film dialogue
    case vocals   // sung or rapped music
    case rhythm   // drum / bass / synth-led music
    case music    // other (mostly acoustic or instrumental) music
    case other
}

/// Tone shaping per content kind, applied to the centre signal on top of the room correction.
/// Deliberately mild except for speech: a wrong guess should be hard to hear.
public enum ToneProfile {
    public static func curve(for kind: ContentKind) -> [Float] {
        switch kind {
        case .speech:
            return DialogueCurve.gains(amountDb: DialogueCurve.maxAmountDb)
        case .vocals:
            // Half the presence lift, no bass trim: brings the voice forward without thinning the band.
            return Bands.centers.map { f in
                2 * min(1, max(0, log2f(f / 500))) * min(1, max(0, 1 - log2f(f / 4000)))
            }
        case .rhythm:
            // A little weight under kick and bass: +2 dB up to 80 Hz, gone by 160 Hz.
            return Bands.centers.map { f in 2 * min(1, max(0, 1 - log2f(f / 80))) }
        case .music, .other:
            return [Float](repeating: 0, count: Bands.count)
        }
    }

    /// Per-band maximum over all profiles: the headroom Auto must always reserve.
    public static let ceiling: [Float] = {
        var m = [Float](repeating: 0, count: Bands.count)
        for k in ContentKind.allCases {
            for (b, g) in curve(for: k).enumerated() { m[b] = max(m[b], g) }
        }
        return m
    }()
}

/// Turns a stream of classifier scores into a stable content kind.
public struct ContentAuto {
    private var speech = DialogueAuto()
    private var vocals = Latch(), rhythm = Latch(), music = Latch()
    public private(set) var kind = ContentKind.other
    public var speechLevel: Float { speech.level }

    public init() {}

    @discardableResult
    public mutating func update(_ s: ContentScores, dt: Float) -> ContentKind {
        guard !s.silent else { return kind } // hold through silence
        speech.update(s, dt: dt)
        vocals.update(max(s.singing, s.rapping), dt: dt)
        rhythm.update(min(s.rhythm, s.music), dt: dt)
        music.update(s.music, dt: dt)
        kind = speech.isSpeech ? .speech : vocals.on ? .vocals : rhythm.on ? .rhythm : music.on ? .music : .other
        return kind
    }

    /// Smoothed score with hysteresis.
    struct Latch {
        var level: Float = 0
        var on = false
        mutating func update(_ x: Float, dt: Float) {
            level += (x - level) * (1 - expf(-dt / (x > level ? 4 : 8)))
            if level >= 0.5 { on = true } else if level <= 0.25 { on = false }
        }
    }
}
