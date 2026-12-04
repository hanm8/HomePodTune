// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Accelerate

/// Analysis bands: 1/6 octave below the crossover (where room resonances are narrow),
/// 1/3 octave above it. 40 Hz – 8 kHz.
public enum Bands {
    public static let crossoverHz: Float = 280
    public static let centers: [Float] =
        (-28 ... -12).map { 1000 * powf(2, Float($0) / 6) } + (-5...9).map { 1000 * powf(2, Float($0) / 3) }
    /// Half the band's width, in octaves.
    public static let halfWidthOct: [Float] = centers.map { $0 < crossoverHz ? 1.0 / 12 : 1.0 / 6 }
    public static var count: Int { centers.count }

    public static func isLow(_ b: Int) -> Bool { centers[b] < crossoverHz }
    public static func edges(_ b: Int) -> (lo: Float, hi: Float) {
        (centers[b] * powf(2, -halfWidthOct[b]), centers[b] * powf(2, halfWidthOct[b]))
    }
    public static func nearest(_ hz: Float) -> Int {
        centers.indices.min { abs(log2f(centers[$0] / hz)) < abs(log2f(centers[$1] / hz)) }!
    }
}

public struct CycleResult {
    public var locked = false
    public var delaySamples = 0
    public var confidence: Float = 0
    public var refDb: Float = -120
    public var micDb: Float = -120
    /// Coherent mic power / reference power per band, dB (uncalibrated absolute level).
    public var bandDb = [Float](repeating: 0, count: Bands.count)
    /// Fraction of mic power in each band that is explained by the reference (0…1).
    public var bandCoh = [Float](repeating: 0, count: Bands.count)

    public init() {}
}

/// Estimates the delay and the per-band transfer function between what was sent to the
/// speakers (`ref`) and what the microphone heard (`mic`). Because it is a transfer
/// function, the programme material cancels out: it measures the room, not the music.
public final class Analyzer {
    public static let decim = 8
    public static let corrN = 65536
    /// Samples each input must contain (both ending at the same instant).
    public static let window = decim * corrN
    static let maxDelaySeconds: Float = 4
    static let lockThreshold: Float = 8
    static let silenceRms: Float = 1e-4

    // Bands above the crossover: 2 s of full-rate audio, 5.9 Hz bins at 48 kHz.
    static let hiSeg = 96000, hiN = 8192, hiHop = 4096
    // Bands below it: 6 s of 1/8-rate audio, 1.5 Hz bins, so a 1/6-octave band at 40 Hz
    // (under 5 Hz wide) still spans several bins.
    static let loSeconds: Float = 6, loN = 4096, loHop = 1024

    private let fs: Float
    private let corr = DFT(n: Analyzer.corrN)
    private let hiDFT = DFT(n: Analyzer.hiN)
    private let loDFT = DFT(n: Analyzer.loN)
    private let hiHann: [Float]
    private let loHann: [Float]
    /// Triangular low-pass (two cascaded 8-sample averages) used before decimating by 8.
    private let decimFilter: [Float]
    private var xd = [Float](repeating: 0, count: Analyzer.corrN)
    private var yd = [Float](repeating: 0, count: Analyzer.corrN)
    private var lastDelay: Int?
    private var misses = 0

    public init(sampleRate: Float) {
        fs = sampleRate
        let hann: (Int) -> [Float] = { n in (0..<n).map { 0.5 - 0.5 * cosf(2 * .pi * Float($0) / Float(n)) } }
        hiHann = hann(Analyzer.hiN)
        loHann = hann(Analyzer.loN)
        let d = Analyzer.decim
        decimFilter = (1..<(2 * d)).map { Float(d - abs($0 - d)) / Float(d * d) }
    }

    public func reset() {
        lastDelay = nil
        misses = 0
    }

    public func process(ref: [Float], mic: [Float]) -> CycleResult {
        precondition(ref.count == Analyzer.window && mic.count == Analyzer.window)
        var r = CycleResult()
        let seg = Analyzer.hiSeg
        let w = Analyzer.window

        var refRms: Float = 0, micRms: Float = 0
        ref.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + (w - seg), 1, &refRms, vDSP_Length(seg)) }
        mic.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + (w - seg), 1, &micRms, vDSP_Length(seg)) }
        r.refDb = 20 * log10f(max(refRms, 1e-6))
        r.micDb = 20 * log10f(max(micRms, 1e-6))

        var wholeRms: Float = 0
        vDSP_rmsqv(ref, 1, &wholeRms, vDSP_Length(w))
        guard wholeRms > Analyzer.silenceRms else {
            misses += 1
            return r
        }

        // 1/8-rate copies, used for the delay search and the low bands.
        let n = Analyzer.corrN
        let d = Analyzer.decim
        xd[n - 1] = 0
        yd[n - 1] = 0
        vDSP_desamp(ref, vDSP_Stride(d), decimFilter, &xd, vDSP_Length(n - 1), vDSP_Length(decimFilter.count))
        vDSP_desamp(mic, vDSP_Stride(d), decimFilter, &yd, vDSP_Length(n - 1), vDSP_Length(decimFilter.count))

        // --- Delay: band-limited GCC-PHAT ---
        let (lag, conf) = estimateDelay()
        r.confidence = conf
        if conf >= Analyzer.lockThreshold {
            lastDelay = lag * d
            misses = 0
        } else {
            misses += 1
            if misses > 10 { lastDelay = nil }
        }
        guard let delay = lastDelay, refRms > Analyzer.silenceRms else { return r }
        r.locked = true
        r.delaySamples = delay

        // --- Transfer function: Welch cross-spectra, two resolutions ---
        let hi = ref.withUnsafeBufferPointer { x in
            mic.withUnsafeBufferPointer { y in
                welch(x: x.baseAddress! + (w - seg - delay), y: y.baseAddress! + (w - seg), count: seg,
                      n: Analyzer.hiN, hop: Analyzer.hiHop, dft: hiDFT, window: hiHann)
            }
        }
        let fsd = fs / Float(d)
        let loSeg = Int(Analyzer.loSeconds * fsd)
        let loEnd = n - 1
        let lo = xd.withUnsafeBufferPointer { x in
            yd.withUnsafeBufferPointer { y in
                welch(x: x.baseAddress! + (loEnd - loSeg - delay / d), y: y.baseAddress! + (loEnd - loSeg), count: loSeg,
                      n: Analyzer.loN, hop: Analyzer.loHop, dft: loDFT, window: loHann)
            }
        }

        for b in 0..<Bands.count {
            let s = Bands.isLow(b) ? lo : hi
            let df = (Bands.isLow(b) ? fsd : fs) / Float(s.sxx.count * 2)
            let e = Bands.edges(b)
            var kLo = Int((e.lo / df).rounded(.up))
            var kHi = Int((e.hi / df).rounded(.down))
            if kHi < kLo { kLo = Int((Bands.centers[b] / df).rounded()); kHi = kLo }
            kHi = min(kHi, s.sxx.count - 1)
            var coherent: Float = 0, px: Float = 0, py: Float = 0
            for k in kLo...kHi {
                coherent += (s.sxyR[k] * s.sxyR[k] + s.sxyI[k] * s.sxyI[k]) / max(s.sxx[k], 1e-20)
                px += s.sxx[k]
                py += s.syy[k]
            }
            r.bandDb[b] = 10 * log10f(max(coherent, 1e-20) / max(px, 1e-20))
            r.bandCoh[b] = min(1, coherent / max(py, 1e-20))
        }
        return r
    }

    private struct Spectra {
        var sxx: [Float], syy: [Float], sxyR: [Float], sxyI: [Float]
    }

    /// Averaged auto- and cross-spectra of two time-aligned signals.
    private func welch(x: UnsafePointer<Float>, y: UnsafePointer<Float>, count: Int,
                       n: Int, hop: Int, dft: DFT, window: [Float]) -> Spectra {
        let half = n / 2
        var s = Spectra(sxx: .init(repeating: 0, count: half), syy: .init(repeating: 0, count: half),
                        sxyR: .init(repeating: 0, count: half), sxyI: .init(repeating: 0, count: half))
        var bx = [Float](repeating: 0, count: n), by = bx
        var xr = bx, xi = bx, yr = bx, yi = bx
        let frames = (count - n) / hop + 1
        for f in 0..<max(frames, 0) {
            let o = f * hop
            vDSP_vmul(x + o, 1, window, 1, &bx, 1, vDSP_Length(n))
            vDSP_vmul(y + o, 1, window, 1, &by, 1, vDSP_Length(n))
            dft.forward(bx, re: &xr, im: &xi)
            dft.forward(by, re: &yr, im: &yi)
            for k in 0..<half {
                s.sxx[k] += xr[k] * xr[k] + xi[k] * xi[k]
                s.syy[k] += yr[k] * yr[k] + yi[k] * yi[k]
                s.sxyR[k] += yr[k] * xr[k] + yi[k] * xi[k]
                s.sxyI[k] += yi[k] * xr[k] - yr[k] * xi[k]
            }
        }
        return s
    }

    private func estimateDelay() -> (lag: Int, confidence: Float) {
        let n = Analyzer.corrN
        var xr = xd, xi = xd, yr = xd, yi = xd
        corr.forward(xd, re: &xr, im: &xi)
        corr.forward(yd, re: &yr, im: &yi)

        let fsd = fs / Float(Analyzer.decim)
        let kLo = max(1, Int(80 / fsd * Float(n)))
        let kHi = min(n / 2 - 1, Int(2500 / fsd * Float(n)))
        var cr = [Float](repeating: 0, count: n), ci = cr
        var meanMag: Float = 0
        for k in kLo...kHi {
            let re = yr[k] * xr[k] + yi[k] * xi[k]
            let im = yi[k] * xr[k] - yr[k] * xi[k]
            cr[k] = re
            ci[k] = im
            meanMag += sqrtf(re * re + im * im)
        }
        meanMag /= Float(kHi - kLo + 1)
        guard meanMag > 0 else { return (0, 0) }
        let eps = 0.05 * meanMag
        for k in kLo...kHi {
            let g = 1 / (sqrtf(cr[k] * cr[k] + ci[k] * ci[k]) + eps)
            cr[k] *= g
            ci[k] *= g
            cr[n - k] = cr[k]
            ci[n - k] = -ci[k]
        }
        var outR = xd, outI = xd
        corr.inverse(re: cr, im: ci, outRe: &outR, outIm: &outI)

        let maxLag = min(n / 2, Int(Analyzer.maxDelaySeconds * fsd))
        var peak: Float = 0
        var peakIdx: vDSP_Length = 0
        vDSP_maxmgvi(outR, 1, &peak, &peakIdx, vDSP_Length(maxLag))
        var rms: Float = 0
        vDSP_rmsqv(outR, 1, &rms, vDSP_Length(maxLag))
        return (Int(peakIdx), rms > 0 ? peak / rms : 0)
    }
}
