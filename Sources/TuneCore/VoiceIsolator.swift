// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Accelerate
import AudioToolbox
import Foundation

/// Voice focus: separates voices from everything else with Apple's sound-isolation unit
/// (a neural model that ships with macOS) and turns the background down while someone speaks.
///
///     out = a · dry + (1 − a) · voice        a = 1 → untouched, a = backgroundGain → full focus
///
/// The model looks ahead, so everything passing through is delayed by `latencyFrames` (about
/// 76 ms); the dry signal is delayed to match, so with no focus the output is the input, late.
/// Realtime-safe after init.
public final class VoiceIsolator {
    /// Background level at full focus (−8 dB). Voices stay at their original level.
    public static let backgroundGain: Float = 0.4

    public private(set) var latencyFrames: Int
    public let sampleRate: Double
    private let unit: AudioUnit
    private let maxFrames: Int
    private let voiceL: UnsafeMutablePointer<Float>
    private let voiceR: UnsafeMutablePointer<Float>
    private let dryL: UnsafeMutablePointer<Float>
    private let dryR: UnsafeMutablePointer<Float>
    private var ringL: UnsafeMutablePointer<Float>
    private var ringR: UnsafeMutablePointer<Float>
    private var ringPos = 0
    private let outABL: UnsafeMutableAudioBufferListPointer
    fileprivate var srcL: UnsafePointer<Float>?
    fileprivate var srcR: UnsafePointer<Float>?
    private var sampleTime: Float64 = 0
    private var focus: Float = 0
    private var mixA: Float = 1
    private let ticksToMs: Double

    /// How much of the current sound is voice (0…1, smoothed).
    public private(set) var presence: Float = 0
    public private(set) var renderErrors = 0
    /// Longest time one call into the model has taken, in ms (must stay well under the IO period).
    public private(set) var worstRenderMs = 0.0

    public init?(sampleRate: Double, maxFrames: Int) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }
        var au: AudioUnit?
        guard AudioComponentInstanceNew(comp, &au) == noErr, let au else { return nil }
        unit = au
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksToMs = Double(tb.numer) / Double(tb.denom) / 1e6

        let alloc: (Int) -> UnsafeMutablePointer<Float> = { n in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        voiceL = alloc(maxFrames); voiceR = alloc(maxFrames); dryL = alloc(maxFrames); dryR = alloc(maxFrames)
        outABL = AudioBufferList.allocate(maximumBuffers: 2)

        // Non-interleaved stereo Float32 in and out.
        var fmt = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var slice = UInt32(maxFrames)
        var ok = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, fmtSize) == noErr
        ok = ok && AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, fmtSize) == noErr
        ok = ok && AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice, 4) == noErr
        AudioUnitSetParameter(au, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0, AudioUnitParameterValue(kAUSoundIsolationSoundType_Voice), 0)
        AudioUnitSetParameter(au, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, 100, 0)

        // Placeholder so all stored properties are set before `self` is used for the callback.
        latencyFrames = 0
        ringL = alloc(1); ringR = alloc(1)
        var cb = AURenderCallbackStruct(inputProc: voiceIsolatorInput, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        ok = ok && AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb,
                                        UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr
        ok = ok && AudioUnitInitialize(au) == noErr
        var latency: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        ok = ok && AudioUnitGetProperty(au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &size) == noErr
        let frames = Int((latency * sampleRate).rounded())
        guard ok, frames > 0 else {
            AudioComponentInstanceDispose(au)
            for p in [voiceL, voiceR, dryL, dryR, ringL, ringR] { p.deallocate() }
            free(outABL.unsafeMutablePointer)
            return nil
        }
        ringL.deallocate(); ringR.deallocate()
        latencyFrames = frames
        ringL = alloc(frames); ringR = alloc(frames)
        // Warm up here, not on the audio thread: the first calls load the model.
        let n = min(maxFrames, 512)
        for _ in 0..<40 { process(dryL, dryR, frames: n, focusTarget: 0); vDSP_vclr(dryL, 1, vDSP_Length(n)); vDSP_vclr(dryR, 1, vDSP_Length(n)) }
        clear()
        worstRenderMs = 0
        renderErrors = 0
    }

    public func resetStats() { worstRenderMs = 0 }
    public var focusNow: Float { focus }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for p in [voiceL, voiceR, dryL, dryR, ringL, ringR] { p.deallocate() }
        free(outABL.unsafeMutablePointer)
    }

    /// Forgets the delayed audio (call when the path is switched in, so stale sound isn't replayed).
    public func clear() {
        ringL.update(repeating: 0, count: latencyFrames)
        ringR.update(repeating: 0, count: latencyFrames)
        ringPos = 0
        presence = 0
        mixA = 1
        focus = 0
    }

    /// Processes `frames` (≤ maxFrames) samples in place. `focusTarget` is 0…1: how much voice
    /// focus is wanted right now (0 = just the delay).
    public func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int, focusTarget: Float) {
        guard frames > 0, frames <= maxFrames else { return }
        srcL = UnsafePointer(l)
        srcR = UnsafePointer(r)

        // Matching dry delay first: the model may overwrite the input buffers it is handed.
        var pos = ringPos
        for i in 0..<frames {
            dryL[i] = ringL[pos]; ringL[pos] = l[i]
            dryR[i] = ringR[pos]; ringR[pos] = r[i]
            pos += 1
            if pos == latencyFrames { pos = 0 }
        }
        ringPos = pos

        outABL.count = 2
        outABL[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: voiceL)
        outABL[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: voiceR)
        var flags = AudioUnitRenderActionFlags()
        var ts = AudioTimeStamp()
        ts.mSampleTime = sampleTime
        ts.mFlags = .sampleTimeValid
        let t0 = mach_absolute_time()
        let err = AudioUnitRender(unit, &flags, &ts, 0, UInt32(frames), outABL.unsafeMutablePointer)
        worstRenderMs = max(worstRenderMs, Double(mach_absolute_time() - t0) * ticksToMs)
        sampleTime += Float64(frames)
        // The unit may hand back its own buffers.
        let vL = outABL[0].mData?.assumingMemoryBound(to: Float.self) ?? voiceL
        let vR = outABL[1].mData?.assumingMemoryBound(to: Float.self) ?? voiceR

        guard err == noErr else {
            renderErrors += 1
            memcpy(l, dryL, frames * 4)
            memcpy(r, dryR, frames * 4)
            mixA = 1
            return
        }

        // How much of this block is voice: ratio of separated-voice level to total level.
        let n = vDSP_Length(frames)
        var a: Float = 0, b: Float = 0, c: Float = 0, d: Float = 0
        vDSP_measqv(vL, 1, &a, n); vDSP_measqv(vR, 1, &b, n)
        vDSP_measqv(dryL, 1, &c, n); vDSP_measqv(dryR, 1, &d, n)
        let total = sqrtf(c + d)
        let ratio = total > 1e-4 ? sqrtf(a + b) / total : 0
        let wanted = min(1, max(0, (ratio - 0.25) / 0.35))
        let dt = Float(frames) / Float(sampleRate)
        // Quick to duck when a voice starts, slow to let the background back up between words.
        presence += (wanted - presence) * (1 - expf(-dt / (wanted > presence ? 0.03 : 0.4)))
        focus += max(-2 * dt, min(2 * dt, focusTarget - focus)) // fades over half a second

        let target = 1 - focus * presence * (1 - VoiceIsolator.backgroundGain)
        let step = (target - mixA) / Float(frames)
        var m = mixA
        for i in 0..<frames {
            m += step
            l[i] = m * dryL[i] + (1 - m) * vL[i]
            r[i] = m * dryR[i] + (1 - m) * vR[i]
        }
        mixA = target
    }
}

private func voiceIsolatorInput(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                                _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return kAudio_ParamError }
    let me = Unmanaged<VoiceIsolator>.fromOpaque(refCon).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    for i in 0..<abl.count {
        guard let src = i == 0 ? me.srcL : me.srcR else { return kAudio_ParamError }
        if let dst = abl[i].mData {
            memcpy(dst, src, Int(frames) * 4)
        } else {
            abl[i].mData = UnsafeMutableRawPointer(mutating: src)
        }
        abl[i].mDataByteSize = frames * 4
    }
    return noErr
}
