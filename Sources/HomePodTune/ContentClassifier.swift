// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import AVFoundation
import Accelerate
import SoundAnalysis
import TuneCore

/// Classifies what the Mac is playing (speech / music / singing…) with Apple's built-in
/// sound classifier. Fed from the pre-EQ signal on the analysis queue, never from the mic.
final class ContentClassifier: NSObject, SNResultsObserving {
    static let resultInterval: Float = 1.5 // 3 s window, 50 % overlap
    static let rhythmLabels = ["drum_kit", "drum", "bass_drum", "snare_drum", "hi_hat", "cymbal", "bass_guitar", "synthesizer"]
    static let instrumentLabels = rhythmLabels + [
        "guitar", "electric_guitar", "acoustic_guitar", "piano", "electric_piano", "organ", "harpsichord", "orchestra",
        "violin_fiddle", "cello", "double_bass", "trumpet", "trombone", "french_horn", "saxophone", "flute", "clarinet",
        "harp", "banjo", "ukulele", "mandolin", "sitar", "accordion", "harmonica", "percussion", "tabla", "timpani",
        "marimba_xylophone", "vibraphone", "steelpan", "choir_singing",
    ]

    private let analyzer: SNAudioStreamAnalyzer
    private let format: AVAudioFormat
    private var lastTotal: Int?
    private var chunkSilent = true
    private let lock = NSLock()
    private var latest: ContentScores?

    init?(sampleRate: Double) {
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        format = f
        analyzer = SNAudioStreamAnalyzer(format: f)
        super.init()
        request.overlapFactor = 0.5
        guard (try? analyzer.add(request, withObserver: self)) != nil else { return nil }
    }

    /// Feeds the samples written to `ring` since the previous call.
    func feed(_ ring: Ring, total: Int) {
        guard let last = lastTotal else { lastTotal = total; return }
        let n = min(total - last, Int(format.sampleRate) * 3)
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let data = buf.floatChannelData?[0] else { return }
        ring.read(endingAt: total, count: n, into: data)
        buf.frameLength = AVAudioFrameCount(n)
        var rms: Float = 0
        vDSP_rmsqv(data, 1, &rms, vDSP_Length(n))
        chunkSilent = rms < 3e-4
        analyzer.analyze(buf, atAudioFramePosition: AVAudioFramePosition(total - n))
        lastTotal = total
    }

    /// The newest classification since the last call, if any.
    func take() -> ContentScores? {
        lock.lock(); defer { lock.unlock() }
        let s = latest
        latest = nil
        return s
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let c: (String) -> Float = { Float(r.classification(forIdentifier: $0)?.confidence ?? 0) }
        let rhythm = ContentClassifier.rhythmLabels.map(c).max() ?? 0
        let top = ContentClassifier.instrumentLabels.map { ($0, c($0)) }.max { $0.1 < $1.1 }
        let s = ContentScores(speech: c("speech"), music: c("music"), singing: max(c("singing"), c("choir_singing")),
                              rapping: c("rapping"), rhythm: rhythm,
                              instrument: top.flatMap { $0.1 >= 0.3 ? $0.0.replacingOccurrences(of: "_", with: " ") : nil },
                              silent: chunkSilent || c("silence") > 0.5)
        lock.lock()
        latest = s
        lock.unlock()
    }
}
