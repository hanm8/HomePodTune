// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Accelerate
import CoreAudio
import Foundation
import TuneCore

/// Audio path:
///   apps → (process tap on the AirPlay device, apps muted there) → mid/side biquad EQ → AirPlay device
///   microphone → ring buffer
/// The post-EQ signal is also written to a ring buffer as the analysis reference.
final class AudioEngine {
    let sampleRate: Double
    let outputName: String
    let micName: String
    let refRing: Ring
    /// What the apps played, before the EQ. Used only to verify the correction acoustically.
    let preRing: Ring
    let micRing: Ring

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let micDevice: AudioObjectID
    private var micProcID: AudioDeviceIOProcID?

    // Realtime state (touched only by the IO thread, except `pending` under the lock).
    private let maxFrames = 8192
    private let nCoefs = Bands.count * GraphicEQ.coefsPerSection
    private let inL: UnsafeMutablePointer<Float>
    private let inR: UnsafeMutablePointer<Float>
    private let mono: UnsafeMutablePointer<Float>
    private let midD: UnsafeMutablePointer<Double>
    private let sideD: UnsafeMutablePointer<Double>
    /// Centre signal gets room correction + content tone; side signal gets room correction only.
    private let midEQ = BiquadCascade(sections: Bands.count)
    private let sideEQ = BiquadCascade(sections: Bands.count)
    private var gain: Float = 1
    private let pendingMid: UnsafeMutablePointer<Double>
    private let pendingSide: UnsafeMutablePointer<Double>
    private var pendingGain: Float = 1
    /// Times the output went non-finite and the filters were reset (should stay 0).
    private(set) var faults = 0
    private let outL: UnsafeMutablePointer<Float>
    private let outR: UnsafeMutablePointer<Float>
    private let micScratch: UnsafeMutablePointer<Float>
    private let micIn: UnsafeMutablePointer<Float>
    private let micStep: Double   // mic samples per output sample
    private var micPos = 0.0
    private var micPrev: Float = 0
    private var hasPending = false
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let ticksPerSample: Double

    /// Voice focus (nil if the system's sound-isolation unit is unavailable at this sample rate).
    let isolator: VoiceIsolator?
    /// Set from the controller; read by the IO thread.
    var voiceFocusOn = false
    var focusTarget: Float = 0
    private var voiceWasOn = false
    private let glide: GlideDelay?
    private var glideFull = false
    /// Delay currently added for voice focus, in samples (0 … the model's latency).
    private(set) var voiceDelayFrames = 0.0
    private let isoL: UnsafeMutablePointer<Float>
    private let isoR: UnsafeMutablePointer<Float>
    /// Times Core Audio reported that the IO callback missed its deadline.
    private(set) var overloads = 0
    private var overloadListener: AudioObjectPropertyListenerBlock?
    /// Host-time gap between the tapped input and the output of the same IO cycle, ms.
    private(set) var ioGapMs = 0.0
    private(set) var ioFrames = 0
    private let msPerTick: Double

    init(micDevice requestedMic: AudioObjectID?) throws {
        guard let out = CA.airPlayOutput(), let outUID = CA.uid(out) else {
            throw EngineError("No AirPlay output found. Choose your HomePods as this Mac's sound output, then press Start.")
        }
        outputName = CA.name(out)
        sampleRate = CA.sampleRate(out)
        guard sampleRate > 0 else { throw EngineError("Could not read the HomePod sample rate.") }

        let mic = requestedMic ?? CA.defaultInput()
        guard mic != 0, CA.channels(mic, kAudioObjectPropertyScopeInput) > 0 else {
            throw EngineError("No microphone available.")
        }
        micDevice = mic
        micName = CA.name(mic)
        // Mics often run at another rate (e.g. 24 kHz webcams); resample rather than reconfigure the device.
        let micRate = CA.sampleRate(mic)
        guard micRate >= 16000 else { throw EngineError("Microphone sample rate (\(Int(micRate)) Hz) is too low. Pick another microphone.") }
        micStep = micRate / sampleRate

        let ringCap = Int(sampleRate * 16)
        refRing = Ring(capacity: ringCap)
        micRing = Ring(capacity: ringCap)
        preRing = Ring(capacity: ringCap)
        inL = .allocate(capacity: maxFrames); inL.initialize(repeating: 0, count: maxFrames)
        inR = .allocate(capacity: maxFrames); inR.initialize(repeating: 0, count: maxFrames)
        mono = .allocate(capacity: maxFrames); mono.initialize(repeating: 0, count: maxFrames)
        midD = .allocate(capacity: maxFrames); midD.initialize(repeating: 0, count: maxFrames)
        sideD = .allocate(capacity: maxFrames); sideD.initialize(repeating: 0, count: maxFrames)
        pendingMid = .allocate(capacity: nCoefs); pendingMid.initialize(repeating: 0, count: nCoefs)
        pendingSide = .allocate(capacity: nCoefs); pendingSide.initialize(repeating: 0, count: nCoefs)
        isoL = .allocate(capacity: maxFrames); isoL.initialize(repeating: 0, count: maxFrames)
        isoR = .allocate(capacity: maxFrames); isoR.initialize(repeating: 0, count: maxFrames)
        outL = .allocate(capacity: maxFrames); outL.initialize(repeating: 0, count: maxFrames)
        outR = .allocate(capacity: maxFrames); outR.initialize(repeating: 0, count: maxFrames)
        micScratch = .allocate(capacity: maxFrames * 4); micScratch.initialize(repeating: 0, count: maxFrames * 4)
        micIn = .allocate(capacity: maxFrames); micIn.initialize(repeating: 0, count: maxFrames)
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksPerSample = 1e9 / sampleRate * Double(tb.denom) / Double(tb.numer)
        msPerTick = Double(tb.numer) / Double(tb.denom) / 1e6
        isolator = VoiceIsolator(sampleRate: sampleRate, maxFrames: maxFrames)
        glide = isolator.map { GlideDelay(fullDelay: $0.latencyFrames) }

        // Tap everything headed for the HomePods except our own output (which would feed back).
        let own = CA.ownProcessObject()
        guard own != kAudioObjectUnknown else { throw EngineError("Could not identify this app to Core Audio.") }
        let desc = CATapDescription(excludingProcesses: [own], deviceUID: outUID, stream: 0)
        desc.name = "HomePodTune"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        try CA.check(AudioHardwareCreateProcessTap(desc, &tapID), "Creating the system audio tap")

        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "HomePodTune",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        do {
            try CA.check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID), "Creating the audio device")
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    deinit {
        stop()
        for p in [micIn, inL, inR, mono, outL, outR, micScratch, isoL, isoR] { p.deallocate() }
        for p in [midD, sideD, pendingMid, pendingSide] { p.deallocate() }
        lock.deallocate()
    }

    var ioChannels: (input: Int, output: Int) {
        (CA.channels(aggID, kAudioObjectPropertyScopeInput), CA.channels(aggID, kAudioObjectPropertyScopeOutput))
    }

    func start() throws {
        try CA.check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { [unowned self] _, inData, inTime, outData, outTime in
            if inTime.pointee.mFlags.contains(.hostTimeValid), outTime.pointee.mFlags.contains(.hostTimeValid),
               outTime.pointee.mHostTime > inTime.pointee.mHostTime {
                self.ioGapMs = Double(outTime.pointee.mHostTime - inTime.pointee.mHostTime) * self.msPerTick
            }
            self.render(inData, outData, outTime)
        }, "Creating the audio callback")
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.overloads += 1 }
        overloadListener = listener
        AudioObjectAddPropertyListenerBlock(aggID, &addr, DispatchQueue.main, listener)
        try CA.check(AudioDeviceStart(aggID, procID), "Starting playback to the HomePods")

        try CA.check(AudioDeviceCreateIOProcIDWithBlock(&micProcID, micDevice, nil) { [unowned self] _, inData, inTime, _, _ in
            self.capture(inData, inTime)
        }, "Creating the microphone callback")
        try CA.check(AudioDeviceStart(micDevice, micProcID), "Starting the microphone")
    }

    func stop() {
        if let p = micProcID {
            AudioDeviceStop(micDevice, p)
            AudioDeviceDestroyIOProcID(micDevice, p)
            micProcID = nil
        }
        if let p = procID {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
            procID = nil
        }
        if aggID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Hands new filters to the audio thread. `mid` and `side` are flat biquad coefficient
    /// arrays from `GraphicEQ`; `gain` is the linear headroom gain applied after them.
    /// Unstable or non-finite filters are refused.
    @discardableResult
    func setFilters(mid: [Double], side: [Double], gain g: Float) -> Bool {
        guard mid.count == nCoefs, side.count == nCoefs, g.isFinite, g > 0, g <= 1,
              GraphicEQ.isStable(mid), GraphicEQ.isStable(side) else { return false }
        os_unfair_lock_lock(lock)
        mid.withUnsafeBufferPointer { pendingMid.update(from: $0.baseAddress!, count: nCoefs) }
        side.withUnsafeBufferPointer { pendingSide.update(from: $0.baseAddress!, count: nCoefs) }
        pendingGain = g
        hasPending = true
        os_unfair_lock_unlock(lock)
        return true
    }

    // MARK: Realtime

    /// Copies channel `ch` of a Float32 buffer list (interleaved or not) into `dst`. Returns frames copied.
    @inline(__always)
    private func copyChannel(_ abl: UnsafeMutableAudioBufferListPointer, _ ch: Int,
                             _ dst: UnsafeMutablePointer<Float>, max: Int) -> Int {
        var base = 0
        for b in abl {
            let n = Int(b.mNumberChannels)
            if n > 0, ch < base + n, let data = b.mData {
                let frames = min(max, Int(b.mDataByteSize) / (4 * n))
                cblas_scopy(Int32(frames), data.assumingMemoryBound(to: Float.self) + (ch - base), Int32(n), dst, 1)
                return frames
            }
            base += n
        }
        return 0
    }

    private func hostEnd(_ t: UnsafePointer<AudioTimeStamp>, frames: Int) -> UInt64 {
        let start = t.pointee.mFlags.contains(.hostTimeValid) ? t.pointee.mHostTime : mach_absolute_time()
        return start + UInt64(Double(frames) * ticksPerSample)
    }

    private func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>,
                        _ outTime: UnsafePointer<AudioTimeStamp>) {
        let out = UnsafeMutableAudioBufferListPointer(outData)
        guard let first = out.first, first.mNumberChannels > 0 else { return }
        let frames = min(maxFrames, Int(first.mDataByteSize) / (4 * Int(first.mNumberChannels)))
        guard frames > 0 else { return }

        if os_unfair_lock_trylock(lock) {
            if hasPending {
                midEQ.load(pendingMid)
                sideEQ.load(pendingSide)
                gain = pendingGain
                hasPending = false
            }
            os_unfair_lock_unlock(lock)
        }

        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let gotL = copyChannel(input, 0, inL, max: frames)
        if gotL < frames { vDSP_vclr(inL + gotL, 1, vDSP_Length(frames - gotL)) }
        let gotR = copyChannel(input, 1, inR, max: frames)
        if gotR == 0 {
            memcpy(inR, inL, frames * 4) // mono source
        } else if gotR < frames {
            vDSP_vclr(inR + gotR, 1, vDSP_Length(frames - gotR))
        }

        ioFrames = frames
        // Voice focus, before everything else so the analysis sees what is actually played.
        // The model's 76 ms delay is only present while speech is being focused. It is brought
        // in and out by gliding (playing 2.5 % slow or fast for ~3 s), so nothing is repeated
        // or skipped; focus starts once the glide has reached the model's delay, where the
        // model's own output (with no focus) is identical to the glided signal.
        let voiceOn = voiceFocusOn
        if voiceOn, let iso = isolator, let glide {
            if !voiceWasOn { iso.clear(); glide.reset(); glideFull = false }
            memcpy(isoL, inL, frames * 4)
            memcpy(isoR, inR, frames * 4)
            iso.process(isoL, isoR, frames: frames, focusTarget: glideFull ? focusTarget : 0)
            let want = focusTarget > 0 || iso.focusNow > 0.001
            let full = glide.process(inL, inR, frames: frames, engage: want)
            if full && glideFull { memcpy(inL, isoL, frames * 4); memcpy(inR, isoR, frames * 4) }
            glideFull = full
            voiceDelayFrames = glide.delay
        } else if let glide, glide.delay > 0 {
            // Switched off mid-speech: glide back to no delay rather than cutting.
            glide.process(inL, inR, frames: frames, engage: false)
            voiceDelayFrames = glide.delay
        }
        voiceWasOn = voiceOn

        let end = hostEnd(outTime, frames: frames)
        let n = vDSP_Length(frames)
        var half: Float = 0.5
        // Mid = (L+R)/2, side = (L−R)/2.
        vDSP_vasm(inL, 1, inR, 1, &half, mono, 1, n)
        preRing.write(mono, count: frames, endHost: end)
        vDSP_vspdp(mono, 1, midD, 1, n)
        vDSP_vsbsm(inL, 1, inR, 1, &half, outL, 1, n)
        vDSP_vspdp(outL, 1, sideD, 1, n)

        midEQ.process(midD, count: frames)
        sideEQ.process(sideD, count: frames)

        // L = mid + side, R = mid − side, then the headroom gain.
        vDSP_vdpsp(midD, 1, outL, 1, n)   // outL = mid'
        vDSP_vdpsp(sideD, 1, outR, 1, n)  // outR = side'
        vDSP_vsub(outR, 1, outL, 1, mono, 1, n)  // mono = mid' − side' (right)
        vDSP_vadd(outL, 1, outR, 1, outL, 1, n)  // outL = mid' + side' (left)
        memcpy(outR, mono, frames * 4)
        var g = gain
        vDSP_vsmul(outL, 1, &g, outL, 1, n)
        vDSP_vsmul(outR, 1, &g, outR, 1, n)

        // Safety net: an IIR filter can blow up where the old FIR could not. If anything is
        // non-finite, clear the filters and pass the input through untouched.
        var sumL: Float = 0, sumR: Float = 0
        vDSP_svemg(outL, 1, &sumL, n)
        vDSP_svemg(outR, 1, &sumR, n)
        if !(sumL.isFinite && sumR.isFinite) {
            midEQ.reset()
            sideEQ.reset()
            memcpy(outL, inL, frames * 4)
            memcpy(outR, inR, frames * 4)
            faults += 1
        }
        var lo: Float = -1, hi: Float = 1
        vDSP_vclip(outL, 1, &lo, &hi, outL, 1, n)
        vDSP_vclip(outR, 1, &lo, &hi, outR, 1, n)

        var chIndex = 0
        for b in out {
            let n = Int(b.mNumberChannels)
            guard let data = b.mData else { chIndex += n; continue }
            let p = data.assumingMemoryBound(to: Float.self)
            let f = min(frames, Int(b.mDataByteSize) / (4 * max(n, 1)))
            for c in 0..<n {
                switch chIndex + c {
                case 0: cblas_scopy(Int32(f), outL, 1, p + c, Int32(n))
                case 1: cblas_scopy(Int32(f), outR, 1, p + c, Int32(n))
                default: vDSP_vclr(p + c, vDSP_Stride(n), vDSP_Length(f))
                }
            }
            chIndex += n
        }

        // Reference for analysis: post-EQ mono (reuse outL as scratch).
        vDSP_vasm(outL, 1, outR, 1, &half, outL, 1, vDSP_Length(frames))
        refRing.write(outL, count: frames, endHost: end)
    }

    private func capture(_ inData: UnsafePointer<AudioBufferList>, _ inTime: UnsafePointer<AudioTimeStamp>) {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let end = hostEnd(inTime, frames: 0)
        if micStep == 1 {
            let frames = copyChannel(input, 0, micScratch, max: maxFrames)
            guard frames > 0 else { return }
            micRing.write(micScratch, count: frames, endHost: end + UInt64(Double(frames) * ticksPerSample))
            return
        }
        // Linear-interpolation resample to the output rate (ample for analysis below 8 kHz).
        let frames = copyChannel(input, 0, micIn, max: maxFrames)
        guard frames > 0 else { return }
        var n = 0
        var pos = micPos // position in this buffer; index -1 is the previous buffer's last sample
        while pos < Double(frames) && n < maxFrames * 4 {
            let i = Int(pos)
            let frac = Float(pos - Double(i))
            let a = i == 0 ? micPrev : micIn[i - 1]
            micScratch[n] = a + frac * (micIn[i] - a)
            n += 1
            pos += micStep
        }
        micPos = pos - Double(frames)
        micPrev = micIn[frames - 1]
        micRing.write(micScratch, count: n, endHost: end + UInt64(Double(n) * ticksPerSample))
    }
}
