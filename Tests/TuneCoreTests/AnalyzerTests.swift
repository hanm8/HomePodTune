// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import XCTest
@testable import TuneCore

/// RBJ peaking biquad, used as a synthetic "room".
struct Peak {
    var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    init(f: Float, gainDb: Float, q: Float, fs: Float) {
        let a = powf(10, gainDb / 40), w = 2 * Float.pi * f / fs, al = sinf(w) / (2 * q)
        let a0 = 1 + al / a
        b0 = (1 + al * a) / a0; b1 = -2 * cosf(w) / a0; b2 = (1 - al * a) / a0
        a1 = -2 * cosf(w) / a0; a2 = (1 - al / a) / a0
    }
    func apply(_ x: [Float]) -> [Float] {
        var y = x, x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        for i in 0..<x.count {
            let v = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x[i]; y2 = y1; y1 = v; y[i] = v
        }
        return y
    }
    func magDb(_ f: Float, fs: Float) -> Float {
        let w = 2 * Float.pi * f / fs
        let nr = b0 + b1 * cosf(w) + b2 * cosf(2 * w), ni = -b1 * sinf(w) - b2 * sinf(2 * w)
        let dr = 1 + a1 * cosf(w) + a2 * cosf(2 * w), di = -a1 * sinf(w) - a2 * sinf(2 * w)
        return 10 * log10f((nr * nr + ni * ni) / (dr * dr + di * di))
    }
}

struct LCG {
    var s: UInt64
    mutating func next() -> Float {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Float(s >> 40) / Float(1 << 24) * 2 - 1
    }
}

final class AnalyzerTests: XCTestCase {
    let fs: Float = 48000

    func noise(_ n: Int, seed: UInt64, amp: Float) -> [Float] {
        var g = LCG(s: seed)
        return (0..<n).map { _ in g.next() * amp }
    }

    func median(_ v: [Float]) -> Float { let s = v.sorted(); return s[s.count / 2] }
    func band(_ hz: Float) -> Int { Bands.nearest(hz) }

    func testBandLayout() {
        XCTAssertEqual(Bands.centers[band(250)], 250, accuracy: 0.5)
        XCTAssertTrue(Bands.isLow(band(250)))
        XCTAssertFalse(Bands.isLow(band(315)))
        XCTAssertEqual(Bands.centers.first!, 39.4, accuracy: 0.1)
        XCTAssertEqual(Bands.centers.last!, 8000, accuracy: 1)
        XCTAssertEqual(Bands.centers, Bands.centers.sorted())
        // Twice the resolution below the crossover.
        XCTAssertEqual(Bands.centers[1] / Bands.centers[0], powf(2, 1.0 / 6), accuracy: 0.001)
    }

    func testRecoversDelayAndRoomResponse() {
        let total = Analyzer.window + 48000
        let delay = 81603 // 1.7 s
        let x = noise(total, seed: 1, amp: 0.3)
        // A narrow room resonance at 63 Hz (as wide as one 1/6-octave band), a broad bass
        // hump at 200 Hz, and a midrange dip.
        let p0 = Peak(f: 63, gainDb: 9, q: 6, fs: fs)
        let p1 = Peak(f: 200, gainDb: 8, q: 1.2, fs: fs), p2 = Peak(f: 500, gainDb: -6, q: 1, fs: fs)
        let room = p2.apply(p1.apply(p0.apply(x))).map { $0 * 0.05 } // quiet, uncalibrated mic
        let bg = noise(total, seed: 2, amp: 0.0005)
        var y = [Float](repeating: 0, count: total)
        for i in 0..<total { y[i] = (i >= delay ? room[i - delay] : 0) + bg[i] }

        let analyzer = Analyzer(sampleRate: fs)
        let r = analyzer.process(ref: Array(x.suffix(Analyzer.window)), mic: Array(y.suffix(Analyzer.window)))
        XCTAssertTrue(r.locked)
        XCTAssertGreaterThan(r.confidence, Analyzer.lockThreshold)
        XCTAssertLessThanOrEqual(abs(r.delaySamples - delay), Analyzer.decim)

        var model = RoomModel()
        model.bassShelfDb = 0
        for _ in 0..<5 { model.update(r) }
        let truth = Bands.centers.map { p0.magDb($0, fs: fs) + p1.magDb($0, fs: fs) + p2.magDb($0, fs: fs) }
        let mid = median(Bands.centers.indices.filter { (400...2000).contains(Bands.centers[$0]) }.map { truth[$0] })
        let dev = model.deviation()
        for (b, fc) in Bands.centers.enumerated() where fc >= 45 {
            XCTAssertGreaterThan(r.bandCoh[b], 0.8, "coherence @\(fc)")
            XCTAssertEqual(dev[b]!, truth[b] - mid, accuracy: 2.0, "band \(fc) Hz")
        }
        // The narrow resonance is resolved: its band stands clear of the bands a third of an octave away.
        XCTAssertGreaterThan(dev[band(63)]!, dev[band(50)]! + 4)
        XCTAssertGreaterThan(dev[band(63)]!, dev[band(79)]! + 4)

        var gains: [Float] = []
        for _ in 0..<20 { gains = model.step() }
        XCTAssertLessThan(gains[band(63)], gains[band(50)] - 4)        // and cut on its own
        XCTAssertLessThan(gains[band(200)], gains[band(1000)] - 4)
        XCTAssertGreaterThan(gains[band(500)], gains[band(1000)] + 1)
        XCTAssertEqual(gains[band(8000)], 0)                           // no correction where the mic can't be trusted
        XCTAssertLessThanOrEqual(gains[band(500)], 4.001)              // boost is capped
        // Where correction is full strength and within its limits, response + gain lands on the target.
        let target = model.targetCurve()!
        for b in band(56)...band(250) where gains[b] < 0 {
            XCTAssertEqual(dev[b]! + gains[b], target[b], accuracy: 0.01, "band \(Bands.centers[b])")
        }
        XCTAssertNil(RoomModel().targetCurve())
    }

    func testDoesNotLockOnUnrelatedSound() {
        let x = noise(Analyzer.window, seed: 3, amp: 0.3)
        let y = noise(Analyzer.window, seed: 4, amp: 0.05)
        let r = Analyzer(sampleRate: fs).process(ref: x, mic: y)
        XCTAssertFalse(r.locked)
        var model = RoomModel()
        model.update(r)
        XCTAssertEqual(model.step().map(abs).max(), 0)
    }

    func testSilenceIsIgnored() {
        let z = [Float](repeating: 0, count: Analyzer.window)
        XCTAssertFalse(Analyzer(sampleRate: fs).process(ref: z, mic: noise(Analyzer.window, seed: 5, amp: 0.05)).locked)
    }

    // MARK: Target

    func flatRoom() -> CycleResult {
        var r = CycleResult()
        r.locked = true
        r.bandCoh = [Float](repeating: 0.9, count: Bands.count)
        return r
    }

    func testBassShelfTarget() {
        var m = RoomModel()
        m.bassShelfDb = 5
        XCTAssertEqual(m.targetShape(40), 5, accuracy: 0.01)     // full shelf in the deep bass
        XCTAssertEqual(m.targetShape(80), 5, accuracy: 0.01)
        XCTAssertEqual(m.targetShape(155), 2.5, accuracy: 0.3)   // half way down
        XCTAssertEqual(m.targetShape(300), 0, accuracy: 0.01)    // gone by 300 Hz
        XCTAssertEqual(m.targetShape(1000), 0, accuracy: 0.01)   // flat midrange: not a straight line
        XCTAssertEqual(m.targetShape(4000), -2, accuracy: 0.01)  // gentle treble roll-off

        // In a flat room a bigger shelf asks for more bass relative to the midrange,
        // but boost is capped at 2 dB so it can't eat the headroom.
        // (0.15 dB tolerance: the level reference includes bands on the treble slope.)
        func bassMinusMid(_ shelf: Float) -> Float {
            var m = RoomModel()
            m.bassShelfDb = shelf
            for _ in 0..<10 { m.update(flatRoom()) }
            var g: [Float] = []
            for _ in 0..<20 { g = m.step() }
            return g[band(63)] - g[band(630)]
        }
        XCTAssertEqual(bassMinusMid(0), 0, accuracy: 0.15)
        XCTAssertEqual(bassMinusMid(1.5), 1.5, accuracy: 0.15)
        XCTAssertEqual(bassMinusMid(7), 2, accuracy: 0.15)
    }

    func testCorrectionWeight() {
        XCTAssertEqual(RoomModel.weight(100), 1)
        XCTAssertEqual(RoomModel.weight(400), 1)           // the 250–400 Hz hump gets full correction
        XCTAssertEqual(RoomModel.weight(1000), 0.5, accuracy: 0.001)
        XCTAssertEqual(RoomModel.weight(4000), 0, accuracy: 0.001)
        XCTAssertEqual(RoomModel.weight(8000), 0)
    }

    // MARK: Filter

    func testGraphicEQRealisesCurve() {
        let eq = GraphicEQ(sampleRate: fs)
        // Hard case: a deep narrow cut right next to a boost, plus a broad bass cut.
        var t = [Float](repeating: 0, count: Bands.count)
        for b in 0..<Bands.count { t[b] = -6 * expf(-powf(log2f(Bands.centers[b] / 250) / 0.7, 2)) }
        t[band(63)] = -12
        t[band(71)] = 2
        t[band(1000)] = 4
        let d = eq.design(targetDb: t)
        XCTAssertTrue(GraphicEQ.isStable(d.coefs))
        for b in 0..<Bands.count { XCTAssertEqual(d.realisedDb[b], t[b], accuracy: 0.5, "band \(Bands.centers[b]) Hz") }
        // Between centres the response stays between its neighbours (no ringing overshoot).
        for b in 0..<Bands.count - 1 {
            let f = sqrtf(Bands.centers[b] * Bands.centers[b + 1])
            let r = eq.responseDb(d.coefs, at: [f])[0]
            XCTAssertGreaterThan(r, min(t[b], t[b + 1]) - 1.5, "below between \(Bands.centers[b]) and \(Bands.centers[b + 1])")
            XCTAssertLessThan(r, max(t[b], t[b + 1]) + 1.5, "above between \(Bands.centers[b]) and \(Bands.centers[b + 1])")
        }
        // Outside the corrected range it returns to unity.
        XCTAssertEqual(eq.responseDb(d.coefs, at: [16000])[0], 0, accuracy: 0.5)

        // A flat request is an exact pass-through.
        let flat = eq.design(targetDb: [Float](repeating: 0, count: Bands.count))
        XCTAssertEqual(flat.realisedDb.map(abs).max()!, 0, accuracy: 1e-4)
        // An unstable or non-finite section is detected.
        var bad = flat.coefs
        bad[4] = 1.2
        XCTAssertFalse(GraphicEQ.isStable(bad))
        bad[4] = .nan
        XCTAssertFalse(GraphicEQ.isStable(bad))
    }

    func testCascadeMatchesDesignAndSwapsWithoutClick() {
        let eq = GraphicEQ(sampleRate: fs)
        var t = [Float](repeating: 0, count: Bands.count)
        t[band(63)] = -9
        let a = eq.design(targetDb: t)
        t[band(63)] = -10 // the largest step the app ever makes in one update
        let b = eq.design(targetDb: t)

        let cascade = BiquadCascade(sections: Bands.count)
        a.coefs.withUnsafeBufferPointer { cascade.load($0.baseAddress!) }
        let f: Double = 63, n = 48000
        var x = (0..<n).map { 0.5 * sin(2 * Double.pi * f * Double($0) / Double(fs)) }
        x.withUnsafeMutableBufferPointer { p in
            cascade.process(p.baseAddress!, count: n / 2)
            b.coefs.withUnsafeBufferPointer { cascade.load($0.baseAddress!) } // swap mid-stream
            cascade.process(p.baseAddress! + n / 2, count: n / 2)
        }
        XCTAssertTrue(x.allSatisfy { $0.isFinite })
        // Steady-state amplitude before the swap matches the designed response at 63 Hz.
        let before = x[(n / 2 - 4800)..<(n / 2)].map(abs).max()!
        let want = 0.5 * pow(10, Double(eq.responseDb(a.coefs, at: [63])[0]) / 20)
        XCTAssertEqual(before, want, accuracy: want * 0.03)
        // No click: the largest sample-to-sample jump around the swap is no bigger than the
        // sine's own slope allows.
        let maxSlope = before * 2 * Double.pi * f / Double(fs)
        for i in (n / 2 - 5)..<(n / 2 + 200) { XCTAssertLessThan(abs(x[i + 1] - x[i]), maxSlope * 1.3) }
    }

    // MARK: Content

    func testDialogueCurveShape() {
        let g = DialogueCurve.gains(amountDb: 4)
        XCTAssertEqual(g[band(2000)], 4, accuracy: 0.01)   // full lift
        XCTAssertEqual(g[band(100)], -2, accuracy: 0.01)   // trimmed
        XCTAssertEqual(g[band(315)], 0, accuracy: 0.05)    // untouched
        XCTAssertEqual(g[band(8000)], 0, accuracy: 0.01)   // untouched
        XCTAssertEqual(DialogueCurve.gains(amountDb: 0).map(abs).max(), 0)
    }

    func testDialogueAutoStateMachine() {
        let talk = ContentScores(speech: 0.95, music: 0.3, singing: 0, rapping: 0, silent: false)
        let song = ContentScores(speech: 0.7, music: 0.95, singing: 0.8, rapping: 0, silent: false)
        let score = ContentScores(speech: 0.02, music: 0.95, singing: 0, rapping: 0, silent: false)
        let quiet = ContentScores(speech: 0, music: 0, singing: 0, rapping: 0, silent: true)
        let dt: Float = 1.5

        var a = DialogueAuto()
        XCTAssertFalse(a.update(talk, dt: dt))               // one result is not enough
        XCTAssertTrue(a.update(talk, dt: dt))                // engages within ~3 s of talk
        for _ in 0..<10 { a.update(talk, dt: dt) }
        for _ in 0..<20 { a.update(quiet, dt: dt) }
        XCTAssertTrue(a.isSpeech)                            // held through a silent pause
        for _ in 0..<3 { a.update(score, dt: dt) }
        XCTAssertTrue(a.isSpeech)                            // a short music sting doesn't flip it
        for _ in 0..<12 { a.update(score, dt: dt) }
        XCTAssertFalse(a.isSpeech)                           // sustained music releases it

        var b = DialogueAuto()
        for _ in 0..<40 { b.update(song, dt: dt) }
        XCTAssertFalse(b.isSpeech)                           // sung vocals never engage it
    }

    func testContentAutoPicksProfiles() {
        func run(_ s: ContentScores, _ n: Int = 12) -> ContentKind {
            var a = ContentAuto()
            for _ in 0..<n { a.update(s, dt: 1.5) }
            return a.kind
        }
        XCTAssertEqual(run(.init(speech: 0.9, music: 0.3, singing: 0, rapping: 0, silent: false)), .speech)
        XCTAssertEqual(run(.init(speech: 0.6, music: 0.9, singing: 0.8, rapping: 0, rhythm: 0.7, silent: false)), .vocals)
        XCTAssertEqual(run(.init(speech: 0.05, music: 0.9, singing: 0.1, rapping: 0, rhythm: 0.7, silent: false)), .rhythm)
        XCTAssertEqual(run(.init(speech: 0.05, music: 0.9, singing: 0.1, rapping: 0, rhythm: 0.1, silent: false)), .music)
        XCTAssertEqual(run(.init(speech: 0.05, music: 0.1, singing: 0, rapping: 0, rhythm: 0.9, silent: false)), .other) // drums-like noise without music
        XCTAssertEqual(run(.init(speech: 0.9, music: 0, singing: 0, rapping: 0, silent: true)), .other)                   // silence changes nothing

        // No profile ever exceeds the headroom Auto reserves, and non-speech profiles stay mild.
        for k in ContentKind.allCases {
            for (b, g) in ToneProfile.curve(for: k).enumerated() { XCTAssertLessThanOrEqual(g, ToneProfile.ceiling[b]) }
        }
        XCTAssertLessThanOrEqual(ToneProfile.curve(for: .vocals).map(abs).max()!, 2)
        XCTAssertLessThanOrEqual(ToneProfile.curve(for: .rhythm).map(abs).max()!, 2)
        XCTAssertEqual(ToneProfile.curve(for: .music).map(abs).max(), 0)
    }

    // MARK: Voice focus

    func testVoiceIsolatorWithoutFocusIsAPureDelay() throws {
        guard let iso = VoiceIsolator(sampleRate: 48000, maxFrames: 1024) else { throw XCTSkip("sound isolation unit unavailable") }
        XCTAssertEqual(Double(iso.latencyFrames) / 48000, 0.076, accuracy: 0.03)
        let n = 48000
        let x = noise(n, seed: 9, amp: 0.3), y = noise(n, seed: 10, amp: 0.3)
        var l = x, r = y
        var o = 0
        for size in [512, 256, 1024, 100, 512].cycled(until: n) { // irregular block sizes, like a real device
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in iso.process(lp.baseAddress! + o, rp.baseAddress! + o, frames: size, focusTarget: 0) }
            }
            o += size
        }
        // On a render error the unit falls back to the delayed dry signal, so the delay check below
        // still holds; only real hardware is expected to render without errors.
        if ProcessInfo.processInfo.environment["CI"] == nil { XCTAssertEqual(iso.renderErrors, 0) }
        let d = iso.latencyFrames
        for i in stride(from: d, to: o, by: 97) { // bit-exact: left stays left, right stays right
            XCTAssertEqual(l[i], x[i - d]); XCTAssertEqual(r[i], y[i - d])
        }
        XCTAssertEqual(l[..<d].map(abs).max(), 0)
    }

    func testVoiceFocusKeepsSpeechAndLowersBackground() throws {
        // Speech from the system synthesiser, written to a file (nothing is played aloud).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let aiff = dir.appendingPathComponent("s.aiff").path, wav = dir.appendingPathComponent("s.wav").path
        func run(_ tool: String, _ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
            try p.run(); p.waitUntilExit()
            if p.terminationStatus != 0 { throw XCTSkip("\(tool) failed") }
        }
        try run("/usr/bin/say", ["-o", aiff, "The quarterly numbers look better than expected, but we should still be careful about the forecast for next year."])
        try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEF32@48000", "-c", "1", aiff, wav])
        let data = try Data(contentsOf: URL(fileURLWithPath: wav))
        guard let at = data.range(of: Data("data".utf8))?.upperBound else { throw XCTSkip("no data chunk") }
        let speech: [Float] = data[(at + 4)...].withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        }
        let n = speech.count
        XCTAssertGreaterThan(n, 48000 * 3)
        var music = (0..<n).map { i -> Float in
            let t = Float(i) / 48000
            return [110, 164.8, 220, 277.2, 329.6, 440].map { sinf(2 * .pi * $0 * t) }.reduce(0, +) / 6
        }
        func energy(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        let k = sqrtf(energy(speech[...], speech[...]) / energy(music[...], music[...]))
        music = music.map { $0 * k } // as loud as the speech

        // The model's output on a CI virtual machine (no Neural Engine) isn't a fair test of quality.
        if ProcessInfo.processInfo.environment["CI"] != nil { throw XCTSkip("voice-isolation quality is checked on real hardware only") }
        guard let iso = VoiceIsolator(sampleRate: 48000, maxFrames: 512) else { throw XCTSkip("sound isolation unit unavailable") }
        var l = zip(speech, music).map(+), r = l
        var o = 0
        while o + 512 <= n {
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in iso.process(lp.baseAddress! + o, rp.baseAddress! + o, frames: 512, focusTarget: 1) }
            }
            o += 512
        }
        XCTAssertEqual(iso.renderErrors, 0)
        // Split the output into its speech and music parts (least squares), skipping the fade-in second.
        let d = iso.latencyFrames, from = 48000, c = o - d - from
        let out = l[(from + d)..<(from + d + c)], s = speech[from..<(from + c)], m = music[from..<(from + c)]
        let ss = energy(s, s), mm = energy(m, m), sm = energy(s, m), os = energy(out, s), om = energy(out, m)
        let det = ss * mm - sm * sm
        let speechDb = 20 * log10f(abs((os * mm - om * sm) / det)), musicDb = 20 * log10f(abs((om * ss - os * sm) / det))
        XCTAssertGreaterThan(speechDb, -2.5, "speech should stay near its original level")
        XCTAssertLessThan(musicDb, -5, "background should drop by several dB while someone speaks")
        XCTAssertGreaterThan(iso.presence, 0.3)
    }

    func testGlideDelayMovesWithoutJumpsAndIsExactAtBothEnds() {
        let g = GlideDelay(fullDelay: 3665)
        let n = 48000 * 10
        let x = (0..<n).map { 0.5 * sinf(2 * .pi * 440 * Float($0) / 48000) }
        var l = x, r = x
        let on = 48000..<(48000 * 5) // engaged from 1 s to 5 s
        var o = 0, fullAt: Int?
        while o + 128 <= n {
            let full = l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in g.process(lp.baseAddress! + o, rp.baseAddress! + o, frames: 128, engage: on.contains(o)) }
            }
            if full, fullAt == nil { fullAt = o }
            o += 128
        }
        // No discontinuity anywhere: a 440 Hz sine at 0.5 moves at most ~0.03 per sample.
        let jump = (1..<o).map { abs(l[$0] - l[$0 - 1]) }.max()!
        XCTAssertLessThan(jump, 0.035)
        XCTAssertEqual(l[1000], x[1000])                       // before: untouched
        XCTAssertEqual(l[48000 * 9 / 2], x[48000 * 9 / 2 - 3665])      // engaged: exactly the full delay
        XCTAssertEqual(l[o - 1], x[o - 1])                     // after: back to no delay
        XCTAssertEqual(Double(fullAt! - 48000) / 48000, 3665 / 0.025 / 48000, accuracy: 0.01) // ~3 s glide
        XCTAssertEqual(r[48000 * 9 / 2], l[48000 * 9 / 2])
    }
}

private extension Array where Element == Int {
    /// Repeats the sizes until they add up to at most `total`.
    func cycled(until total: Int) -> [Int] {
        var out: [Int] = [], sum = 0, i = 0
        while sum + self[i % count] <= total { out.append(self[i % count]); sum += self[i % count]; i += 1 }
        return out
    }
}
