import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// Mono capture from the Mac's *built-in* microphone (never a headset's: opening AirPods' mic would switch
/// them to their low-quality call profile). Raw AUHAL, input only.
final class MicCapture {
    private var unit: AudioUnit?
    private(set) var sampleRate: Double = 48000
    private var scratch = [Float](repeating: 0, count: 8192)
    private var lock = os_unfair_lock()
    private var collected: [Float] = []
    /// Called on the capture thread with each new chunk (mono).
    var onChunk: ((UnsafePointer<Float>, Int) -> Void)?
    var keep = false            // also append everything to `collected`

    static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        switch permission {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    static func builtInMic() -> AudioDeviceID? {
        CA.devices().first { CA.transport($0) == kAudioDeviceTransportTypeBuiltIn && !CA.streamChannels($0, kAudioObjectPropertyScopeInput).isEmpty }
    }

    func start() throws {
        guard unit == nil else { return }
        guard let mic = Self.builtInMic() else { throw NSError(domain: "Timbre", code: 10, userInfo: [NSLocalizedDescriptionKey: tr("No built-in microphone", "Нет встроенного микрофона")]) }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw NSError(domain: "Timbre", code: 11) }
        var u: AudioUnit?
        guard AudioComponentInstanceNew(comp, &u) == noErr, let au = u else { throw NSError(domain: "Timbre", code: 12) }
        func check(_ err: OSStatus, _ what: String) throws {
            guard err == noErr else {
                AudioComponentInstanceDispose(au)
                Log.write("mic: \(what) failed: \(err)")
                throw NSError(domain: "Timbre", code: Int(err), userInfo: [NSLocalizedDescriptionKey: tr("Microphone: \(what) failed (\(err))", "Микрофон: ошибка «\(what)» (\(err))")])
            }
        }
        var one: UInt32 = 1, zero: UInt32 = 0
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "enable input")
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4), "disable output")
        var dev = mic
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "select device")
        let rate = CA.nominalRate(mic)
        sampleRate = rate > 0 ? rate : 48000
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                               mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
                                               mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set format")
        var cb = AURenderCallbackStruct(inputProc: { ref, flags, ts, bus, frames, _ in
            let me = Unmanaged<MicCapture>.fromOpaque(ref).takeUnretainedValue()
            return me.render(flags, ts, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set callback")
        try check(AudioUnitInitialize(au), "initialize")
        unit = au          // before start: the callback may fire right away
        let err = AudioOutputUnitStart(au)
        guard err == noErr else {
            unit = nil
            AudioUnitUninitialize(au); AudioComponentInstanceDispose(au)
            Log.write("mic: start failed: \(err)")
            throw NSError(domain: "Timbre", code: Int(err), userInfo: [NSLocalizedDescriptionKey: tr("Microphone did not start (\(err))", "Микрофон не запустился (\(err))")])
        }
        Log.write("mic: built-in microphone on at \(Int(sampleRate)) Hz")
    }

    func stop() {
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
        Log.write("mic: off")
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let au = unit, Int(frames) <= scratch.count else { return noErr }
        return scratch.withUnsafeMutableBufferPointer { buf -> OSStatus in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4,
                                                                                 mData: UnsafeMutableRawPointer(buf.baseAddress!)))
            let err = AudioUnitRender(au, flags, ts, bus, frames, &list)
            guard err == noErr else { return err }
            onChunk?(buf.baseAddress!, Int(frames))
            if keep {
                os_unfair_lock_lock(&lock)
                collected.append(contentsOf: UnsafeBufferPointer(start: buf.baseAddress!, count: Int(frames)))
                os_unfair_lock_unlock(&lock)
            }
            return noErr
        }
    }

    /// Samples collected so far (when `keep`).
    func take() -> [Float] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return collected
    }

    var collectedCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return collected.count
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        collected.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&lock)
    }
}
