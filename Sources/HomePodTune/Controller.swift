// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import AVFoundation
import AppKit
import CoreAudio
import Foundation
import TuneCore

enum DialogueMode: String, CaseIterable, Identifiable {
    case off = "Off", auto = "Auto", on = "On"
    var id: String { rawValue }
    /// Off: room correction only. Auto: tone follows the content. Dialogue: speech clarity always on.
    var title: String { self == .on ? "Dialogue" : rawValue }
}

/// How much bass the target response has relative to the midrange (a low shelf).
enum Voicing: String, CaseIterable, Identifiable {
    case warm = "Warm", neutral = "Neutral", bright = "Bright"
    var id: String { rawValue }
    var bassShelfDb: Float { self == .warm ? 7 : self == .neutral ? 5 : 3 }
}

struct BandInfo: Identifiable {
    let id: Int
    let hz: Double
    let lo: Double           // band edges, Hz
    let hi: Double
    var deviation: Double?   // measured response vs flat, dB
    var gain: Double         // correction applied, dB
    var after: Double?       // response after correction, measured acoustically, dB
    var target: Double?      // what the correction and tone aim for, dB
    var coherence: Double
}

@MainActor
final class Controller: ObservableObject {
    @Published var running = false
    @Published var error: String?
    @Published var outputName = "—"
    @Published var micName = "—"
    @Published var locked = false
    @Published var delayMs = 0.0
    @Published var confidence = 0.0
    @Published var refDb = -120.0
    @Published var micDb = -120.0
    @Published var bands: [BandInfo] = Controller.emptyBands()
    @Published var mics: [AudioDevice] = []
    @Published var selectedMic: AudioObjectID = 0 {
        didSet {
            guard oldValue != selectedMic else { return }
            // Remember the choice by device UID (object IDs change between launches).
            if let uid = CA.uid(selectedMic) { UserDefaults.standard.set(uid, forKey: "micUID") }
            if running { restart() }
        }
    }
    @Published var enabled = true { didSet { let v = enabled; UserDefaults.standard.set(v, forKey: "enabled"); queue.async { self.model.enabled = v } } }
    /// Off / On are manual; Auto follows the content classifier.
    @Published var dialogueMode = DialogueMode.auto {
        didSet { let v = dialogueMode; UserDefaults.standard.set(v.rawValue, forKey: "dialogueMode"); queue.async { self.mode = v } }
    }
    @Published var voicing = Voicing.neutral {
        didSet { let v = voicing; UserDefaults.standard.set(v.rawValue, forKey: "voicing"); queue.async { self.model.bassShelfDb = v.bassShelfDb } }
    }
    /// Uses the system voice-isolation model to turn the background down under speech (adds 76 ms).
    @Published var voiceFocus = false {
        didSet { let v = voiceFocus; UserDefaults.standard.set(v, forKey: "voiceFocus"); queue.async { self.voiceWanted = v } }
    }
    @Published var voiceFocusAvailable = true
    @Published var voiceLatencyMs = 76.0
    @Published var content = "—"
    @Published var strength = 1.0 { didSet { let v = Float(strength); UserDefaults.standard.set(strength, forKey: "strength"); queue.async { self.model.strength = v } } }

    private let queue = DispatchQueue(label: "homepodtune.analysis", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var engine: AudioEngine?
    // Owned by `queue`.
    nonisolated(unsafe) private var model = RoomModel()
    nonisolated(unsafe) private var mode = DialogueMode.auto
    nonisolated(unsafe) private var auto = ContentAuto()
    nonisolated(unsafe) private var voiceWanted = false
    /// Content tone curve currently applied to the centre signal, per band (dB).
    nonisolated(unsafe) private var tone = [Float](repeating: 0, count: Bands.count)
    private let statusFile: String?

    init() {
        let args = CommandLine.arguments
        statusFile = args.firstIndex(of: "--status-file").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        refreshMics()
        // Use the remembered mic if it is connected, otherwise the system default input.
        let savedMic = UserDefaults.standard.string(forKey: "micUID")
        selectedMic = mics.first { CA.uid($0.id) == savedMic }?.id ?? CA.defaultInput()
        // Restore settings (property observers don't run in init, so apply them explicitly).
        let d = UserDefaults.standard
        d.register(defaults: ["enabled": true, "strength": 1.0, "dialogueMode": DialogueMode.auto.rawValue])
        d.removeObject(forKey: "dialogue") // replaced by dialogueMode
        enabled = d.bool(forKey: "enabled")
        strength = d.double(forKey: "strength")
        dialogueMode = DialogueMode(rawValue: d.string(forKey: "dialogueMode") ?? "") ?? .auto
        voicing = Voicing(rawValue: d.string(forKey: "voicing") ?? "") ?? .neutral
        model.bassShelfDb = voicing.bassShelfDb
        model.enabled = enabled
        model.strength = Float(strength)
        mode = dialogueMode
        voiceFocus = d.bool(forKey: "voiceFocus")
        voiceWanted = voiceFocus
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        start()
    }

    static func emptyBands() -> [BandInfo] {
        Bands.centers.indices.map { i in
            let e = Bands.edges(i)
            return BandInfo(id: i, hz: Double(Bands.centers[i]), lo: Double(e.lo), hi: Double(e.hi),
                     deviation: nil, gain: 0, after: nil, target: nil, coherence: 0)
        }
    }

    func refreshMics() { mics = CA.inputDevices() }

    func start() {
        guard !running else { return }
        error = nil
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                guard granted else {
                    self.fail("Microphone access was denied. Allow it in System Settings → Privacy & Security → Microphone.")
                    return
                }
                self.startEngine()
            }
        }
    }

    private func startEngine() {
        do {
            let e = try AudioEngine(micDevice: selectedMic == 0 ? nil : selectedMic)
            try e.start()
            engine = e
            outputName = e.outputName
            micName = e.micName
            voiceFocusAvailable = e.isolator != nil
            if let iso = e.isolator { voiceLatencyMs = Double(iso.latencyFrames) / e.sampleRate * 1000 }
            running = true
            startAnalysis(e)
        } catch {
            fail(error.localizedDescription)
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        queue.sync {}
        engine?.stop()
        engine = nil
        running = false
        locked = false
    }

    func restart() {
        stop()
        resetMeasurement() // a different mic has a different colour
        start()
    }

    func resetMeasurement() {
        queue.async { self.model.reset() }
        bands = Controller.emptyBands()
    }

    private func fail(_ message: String) {
        error = message
        writeStatus(["running": false, "error": message])
    }

    private func startAnalysis(_ e: AudioEngine) {
        let fs = e.sampleRate
        let analyzer = Analyzer(sampleRate: Float(fs))
        let verifier = Analyzer(sampleRate: Float(fs))
        let classifier = ContentClassifier(sampleRate: fs)
        var scores: ContentScores?
        var eqHeard = [Float?](repeating: nil, count: Bands.count)
        let eq = GraphicEQ(sampleRate: Float(fs))
        // Dense grid for finding the true peak of a realised filter (it can exceed the band centres).
        let grid: [Float] = (0..<160).map { 20 * powf(1000, Float($0) / 159) }
        var filterRefusals = 0
        let w = Analyzer.window
        var ref = [Float](repeating: 0, count: w), mic = ref, pre = ref
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let secPerTick = Double(tb.numer) / Double(tb.denom) / 1e9
        let io = e.ioChannels
        var cycle = 0

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Align both streams to a common end instant using host timestamps.
            let m = e.micRing.published(), r = e.refRing.published()
            let common = min(m.host, r.host)
            let micEnd = m.total - Int(Double(m.host - common) * secPerTick * fs)
            let refEnd = r.total - Int(Double(r.host - common) * secPerTick * fs)
            mic.withUnsafeMutableBufferPointer { e.micRing.read(endingAt: micEnd, count: w, into: $0.baseAddress!) }
            ref.withUnsafeMutableBufferPointer { e.refRing.read(endingAt: refEnd, count: w, into: $0.baseAddress!) }

            let res = analyzer.process(ref: ref, mic: mic)

            // What is playing? (classified from the pre-EQ signal, not the mic)
            let p = e.preRing.published()
            classifier?.feed(e.preRing, total: p.total)
            if let s = classifier?.take() {
                scores = s
                self.auto.update(s, dt: ContentClassifier.resultInterval)
            }
            let kind = self.auto.kind
            var content = "—"
            if let s = scores {
                if s.silent { content = "Silence" } else {
                    content = ["speech": "Speech", "vocals": "Vocals", "rhythm": "Rhythm", "music": "Music", "other": "Other"][kind.rawValue]!
                    if kind != .speech, kind != .other, let i = s.instrument { content += " · \(i)" }
                }
            }

            // Verification: the same measurement against the pre-EQ signal sees room × EQ, so the
            // difference between the two is the EQ as the microphone actually hears it.
            let preEnd = p.total - Int(Double(Int64(p.host) - Int64(common)) * secPerTick * fs)
            pre.withUnsafeMutableBufferPointer { e.preRing.read(endingAt: preEnd, count: w, into: $0.baseAddress!) }
            let ver = verifier.process(ref: pre, mic: mic)
            if res.locked && ver.locked {
                for b in 0..<Bands.count where res.bandCoh[b] >= RoomModel.cohThreshold && ver.bandCoh[b] >= RoomModel.cohThreshold {
                    let d = ver.bandDb[b] - res.bandDb[b]
                    eqHeard[b] = eqHeard[b].map { $0 + 0.3 * (d - $0) } ?? d
                }
            }
            // Voice focus: in Dialogue always, in Auto only while speech is playing (not singing).
            e.voiceFocusOn = self.voiceWanted && self.mode != .off
            e.focusTarget = self.mode == .on || (self.mode == .auto && kind == .speech) ? 1 : 0
            self.model.update(res)
            let gains = self.model.step()
            // Tone follows the content in Auto; each band fades at most 1.5 dB per second.
            let target = self.mode == .on ? ToneProfile.curve(for: .speech)
                : self.mode == .auto ? ToneProfile.curve(for: kind) : [Float](repeating: 0, count: Bands.count)
            for b in 0..<Bands.count { self.tone[b] += max(-1.5, min(1.5, target[b] - self.tone[b])) }
            // Centre (mid) signal: room correction + tone. Side signal: room correction only.
            let centre = zip(gains, self.tone).map(+)
            let side = eq.design(targetDb: gains)
            let mid = eq.design(targetDb: centre)
            // Headroom from the filters as actually realised, so the output can never clip. In Auto
            // the ceiling of every tone profile is reserved all the time, so a switch changes the
            // tone but never the loudness.
            var peak = max(0, eq.responseDb(side.coefs, at: grid).max() ?? 0, eq.responseDb(mid.coefs, at: grid).max() ?? 0)
            if self.mode != .off {
                let ceiling = self.mode == .auto ? ToneProfile.ceiling : ToneProfile.curve(for: .speech)
                let worst = eq.design(targetDb: zip(gains, ceiling).map(+))
                peak = max(peak, eq.responseDb(worst.coefs, at: grid).max() ?? 0)
            }
            let offset = -peak
            if !e.setFilters(mid: mid.coefs, side: side.coefs, gain: powf(10, offset / 20)) { filterRefusals += 1 }
            let dev = self.model.deviation()
            let heard = eqHeard
            // Aim: the room target plus whatever the current content profile adds.
            let aim = self.model.targetCurve().map { zip($0, self.tone).map(+) }
            cycle += 1

            let status: [String: Any] = [
                "running": true, "cycle": cycle, "output": e.outputName, "mic": e.micName,
                "sampleRate": fs, "tapChannels": io.input, "outChannels": io.output,
                "refFrames": r.total, "micFrames": m.total,
                "locked": res.locked, "delayMs": Double(res.delaySamples) / fs * 1000,
                "confidence": Double(res.confidence), "refDb": Double(res.refDb), "micDb": Double(res.micDb),
                "coherence": res.bandCoh.map { Double(($0 * 100).rounded() / 100) },
                "deviationDb": dev.map { $0.map { Double(($0 * 10).rounded() / 10) } as Any? ?? NSNull() },
                "gainDb": centre.map { Double((($0 + offset) * 10).rounded() / 10) }, "toneDb": self.tone.map { Double(($0 * 10).rounded() / 10) }, "mode": self.mode.rawValue, "kind": kind.rawValue, "content": content,
                "scores": scores.map { ["speech": Double($0.speech), "music": Double($0.music), "singing": Double($0.singing), "rapping": Double($0.rapping), "rhythm": Double($0.rhythm), "instrument": $0.instrument ?? "", "silent": $0.silent] as [String: Any] } as Any? ?? NSNull(),
                "speechLevel": Double(self.auto.speechLevel), "offsetDb": Double(offset),
                "hz": Bands.centers.map { Double($0.rounded()) }, "realisedDb": mid.realisedDb.map { Double((($0 + offset) * 10).rounded() / 10) },
                "voiceFocus": e.voiceFocusOn, "focusTarget": Double(e.focusTarget), "focusNow": Double(e.isolator?.focusNow ?? 0),
                "voicePresence": Double(e.isolator?.presence ?? 0),
                "voiceWorstRenderMs": e.isolator?.worstRenderMs ?? 0, "voiceRenderErrors": e.isolator?.renderErrors ?? 0,
                "voiceLatencyMs": e.isolator.map { Double($0.latencyFrames) / fs * 1000 } ?? 0,
                "overloads": e.overloads, "addedDelayMs": e.ioGapMs + e.voiceDelayFrames / fs * 1000, "ioFrames": e.ioFrames, "ioGapMs": e.ioGapMs,
                "faults": e.faults, "filterRefusals": filterRefusals, "cohAvg": (0..<Bands.count).map { Double((self.model.cohAvg[$0] * 100).rounded() / 100) },
                "eqHeardDb": heard.map { $0.map { Double(($0 * 10).rounded() / 10) } as Any? ?? NSNull() },
            ]
            self.writeStatus(status)

            DispatchQueue.main.async {
                self.locked = res.locked
                if self.content != content { self.content = content }
                self.delayMs = Double(res.delaySamples) / fs * 1000
                self.confidence = Double(res.confidence)
                self.refDb = Double(res.refDb)
                self.micDb = Double(res.micDb)
                for b in 0..<Bands.count {
                    self.bands[b].deviation = dev[b].map(Double.init)
                    self.bands[b].gain = Double(mid.realisedDb[b] + offset)
                    self.bands[b].target = aim.map { Double($0[b]) }
                    self.bands[b].after = zip2(dev[b], heard[b]).map { Double($0 + $1 - offset) }
                    self.bands[b].coherence = Double(res.bandCoh[b])
                }
            }
        }
        t.resume()
        timer = t
    }

    nonisolated private func writeStatus(_ s: [String: Any]) {
        guard let statusFile, let data = try? JSONSerialization.data(withJSONObject: s, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: statusFile), options: .atomic)
    }
}

private func zip2(_ a: Float?, _ b: Float?) -> (Float, Float)? {
    guard let a, let b else { return nil }
    return (a, b)
}
