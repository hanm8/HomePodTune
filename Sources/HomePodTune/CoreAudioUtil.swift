// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import CoreAudio
import Foundation

struct EngineError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

struct AudioDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let name: String
}

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func addr(_ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw EngineError("\(what) failed (OSStatus \(status))") }
    }

    static func devices() -> [AudioObjectID] {
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr else { return nil }
        return s?.takeRetainedValue() as String?
    }

    static func value<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
        var a = addr(sel)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func channels(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func name(_ id: AudioObjectID) -> String { string(id, kAudioObjectPropertyName) ?? "Device \(id)" }
    static func uid(_ id: AudioObjectID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }
    static func sampleRate(_ id: AudioObjectID) -> Double { value(id, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0 }
    static func transport(_ id: AudioObjectID) -> UInt32 { value(id, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0 }
    static func defaultOutput() -> AudioObjectID { value(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)) ?? 0 }
    static func defaultInput() -> AudioObjectID { value(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0)) ?? 0 }

    /// The AirPlay output (the HomePod pair). Prefers the current default output.
    static func airPlayOutput() -> AudioObjectID? {
        let isAirPlayOut: (AudioObjectID) -> Bool = {
            transport($0) == kAudioDeviceTransportTypeAirPlay && channels($0, kAudioObjectPropertyScopeOutput) > 0
        }
        let def = defaultOutput()
        if isAirPlayOut(def) { return def }
        return devices().first(where: isAirPlayOut)
    }

    static func inputDevices() -> [AudioDevice] {
        devices()
            .filter { channels($0, kAudioObjectPropertyScopeInput) > 0 && transport($0) != kAudioDeviceTransportTypeVirtual
                && transport($0) != kAudioDeviceTransportTypeAggregate }
            .map { AudioDevice(id: $0, name: name($0)) }
    }

    static func ownProcessObject() -> AudioObjectID {
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return obj
    }
}
