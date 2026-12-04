// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Foundation

/// Classifier confidences (0…1) for what the Mac is currently playing.
public struct ContentScores: Equatable {
    public var speech: Float, music: Float, singing: Float, rapping: Float
    /// Strongest drum / bass / synth score.
    public var rhythm: Float
    /// Most confident instrument label, for display only.
    public var instrument: String?
    public var silent: Bool
    public init(speech: Float, music: Float, singing: Float, rapping: Float, rhythm: Float = 0,
                instrument: String? = nil, silent: Bool) {
        self.speech = speech; self.music = music; self.singing = singing; self.rapping = rapping
        self.rhythm = rhythm; self.instrument = instrument; self.silent = silent
    }
}

/// Decides when Dialogue mode should be on in Auto: quick to engage on talk, slow to let go
/// (so a pause or a music sting inside a scene doesn't flip it), and never on for sung vocals.
public struct DialogueAuto {
    public static let onThreshold: Float = 0.5
    public static let offThreshold: Float = 0.2
    static let attackSeconds: Float = 3
    static let releaseSeconds: Float = 10

    public private(set) var isSpeech = false
    /// Smoothed evidence that spoken dialogue is playing (0…1).
    public private(set) var level: Float = 0

    public init() {}

    public static func evidence(_ s: ContentScores) -> Float {
        // Vocals in songs also score as "speech"; singing/rapping vetoes that.
        // Background music does not: film dialogue usually sits over a score.
        max(0, min(1, s.speech - max(s.singing, s.rapping)))
    }

    @discardableResult
    public mutating func update(_ s: ContentScores, dt: Float) -> Bool {
        guard !s.silent else { return isSpeech } // hold through silence
        let e = DialogueAuto.evidence(s)
        let tau = e > level ? DialogueAuto.attackSeconds : DialogueAuto.releaseSeconds
        level += (e - level) * (1 - expf(-dt / tau))
        if level >= DialogueAuto.onThreshold { isSpeech = true }
        else if level <= DialogueAuto.offThreshold { isSpeech = false }
        return isSpeech
    }
}
