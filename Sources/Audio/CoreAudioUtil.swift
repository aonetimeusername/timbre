import CoreAudio
import Darwin
import Foundation

/// Thin, typed access to Core Audio object properties.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    static func has(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var a = address(sel, scope, element)
        return AudioObjectHasProperty(obj, &a)
    }

    static func value<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, initial: T) -> T? {
        var a = address(sel, scope, element)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
        return err == noErr ? v : nil
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = address(sel, scope)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr, let s = v?.takeRetainedValue() else { return nil }
        return s as String
    }

    static func list(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    // MARK: devices

    static func defaultOutput() -> AudioDeviceID? {
        let id: AudioDeviceID? = value(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0))
        return id.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static func devices() -> [AudioDeviceID] { list(system, kAudioHardwarePropertyDevices) }

    static func device(uid: String) -> AudioDeviceID? { devices().first { self.uid($0) == uid } }

    static func uid(_ d: AudioDeviceID) -> String? { string(d, kAudioDevicePropertyDeviceUID) }
    static func name(_ d: AudioDeviceID) -> String { string(d, kAudioObjectPropertyName) ?? "?" }
    static func transport(_ d: AudioDeviceID) -> UInt32 { value(d, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? 0 }
    static func nominalRate(_ d: AudioDeviceID) -> Double { value(d, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0 }
    static func isAlive(_ d: AudioDeviceID) -> Bool { (value(d, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) ?? 0) != 0 }

    /// Channels per stream buffer, as the IOProc will see them.
    static func streamChannels(_ d: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [Int] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(d, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    /// The device's stereo pair (1-based channel numbers), as set in Audio MIDI Setup.
    static func stereoPair(_ d: AudioDeviceID) -> [UInt32]? {
        var a = address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(d, &a) else { return nil }
        var pair: [UInt32] = [0, 0]
        var size = UInt32(MemoryLayout<UInt32>.size * 2)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &pair) == noErr, pair[0] > 0, pair[1] > 0 else { return nil }
        return pair
    }

    static func dataSource(_ d: AudioDeviceID) -> UInt32? { value(d, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, initial: UInt32(0)) }

    /// Bluetooth devices report a dB volume that is not the real one (AirPods: always 0 dB, range -100…0, while the
    /// system slider moves only the scalar). Their volume is read and set through the scalar (40·log10).
    static func dbVolumeUnreliable(_ d: AudioDeviceID) -> Bool {
        let t = transport(d)
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Output volume in dB (<= 0) if the device reports one; falls back to the scalar (as heard: 40·log10).
    static func volumeDb(_ d: AudioDeviceID) -> Double? {
        if dbVolumeUnreliable(d) {
            guard let s = volumeScalar(d) else { return nil }
            return s <= 0.0001 ? -90 : 40 * log10(s)
        }
        for el: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            if has(d, kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, el),
               let db: Float32 = value(d, kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, el, initial: Float32(0)) {
                return Double(db)
            }
        }
        if let s = volumeScalar(d) { return s <= 0.0001 ? -90 : 40 * log10(s) }
        return nil
    }

    static func volumeScalar(_ d: AudioDeviceID) -> Double? {
        for el: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            if has(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el),
               let v: Float32 = value(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, initial: Float32(0)) {
                return Double(v)
            }
        }
        return nil
    }

    static func isMuted(_ d: AudioDeviceID) -> Bool {
        (value(d, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, initial: UInt32(0)) ?? 0) != 0
    }

    /// Total latency of the device output path in frames (device + safety offset + buffer).
    static func outputLatencyFrames(_ d: AudioDeviceID) -> Int {
        let lat = value(d, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, initial: UInt32(0)) ?? 0
        let safety = value(d, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, initial: UInt32(0)) ?? 0
        let buf = value(d, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0)) ?? 0
        var streamLat: UInt32 = 0
        let streams = list(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        if let s = streams.first { streamLat = value(s, kAudioStreamPropertyLatency, initial: UInt32(0)) ?? 0 }
        return Int(lat + safety + buf + streamLat)
    }

    // MARK: processes

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var p = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
        return err == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    static func processes() -> [AudioObjectID] { list(system, kAudioHardwarePropertyProcessObjectList) }
    static func pid(ofProcess p: AudioObjectID) -> pid_t { value(p, kAudioProcessPropertyPID, initial: pid_t(-1)) ?? -1 }
    static func bundleID(ofProcess p: AudioObjectID) -> String? { string(p, kAudioProcessPropertyBundleID) }
    static func isRunningInput(_ p: AudioObjectID) -> Bool { (value(p, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0 }
    static func isRunningOutput(_ p: AudioObjectID) -> Bool { (value(p, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0 }
    static func inputDevices(ofProcess p: AudioObjectID) -> [AudioObjectID] { list(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput) }

    static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    /// A real microphone (not a tap, aggregate or virtual loopback).
    static func isPhysical(_ d: AudioDeviceID) -> Bool {
        let t = transport(d)
        return t != kAudioDeviceTransportTypeAggregate && t != kAudioDeviceTransportTypeAutoAggregate &&
            t != kAudioDeviceTransportTypeVirtual && t != kAudioDeviceTransportTypeUnknown
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? "\(v)"
    }
}

/// The output we process for, with an educated guess of what it is.
struct OutputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let hasInput: Bool
    let dataSource: UInt32?

    init?(_ id: AudioDeviceID) {
        guard let uid = CA.uid(id) else { return nil }
        self.id = id
        self.uid = uid
        self.name = CA.name(id)
        self.transport = CA.transport(id)
        self.hasInput = !CA.streamChannels(id, kAudioObjectPropertyScopeInput).isEmpty
            || Self.hasMicSibling(uid: uid, among: CA.devices().compactMap { CA.uid($0) })
        self.dataSource = CA.dataSource(id)
    }

    /// A stand-in for previews and snapshots (no Core Audio object behind it).
    init(demoName: String, uid: String, transport: UInt32) {
        id = 0; self.uid = uid; name = demoName; self.transport = transport; hasInput = false; dataSource = nil
    }

    var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }

    /// Aggregates, multi-output and virtual loopbacks are left alone: we can't tell where they end up.
    var unsupportedReason: String? {
        switch transport {
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return tr("\(name) is a combined device", "\(name) — составное устройство")
        case kAudioDeviceTransportTypeVirtual:
            return tr("\(name) is a virtual device", "\(name) — виртуальное устройство")
        default:
            return nil
        }
    }

    /// Key used to remember settings. Built-in speakers and the headphone jack share one UID, so split them.
    var settingsKey: String {
        if isBuiltIn, let ds = dataSource { return uid + "#" + CA.fourCC(ds) }
        return uid
    }

    /// A Bluetooth headset's microphone is a device of its own ("<address>:input" beside "<address>:output"), so the
    /// output's own input streams say nothing about it: two renamed headsets were taken for speakers.
    static func hasMicSibling(uid: String, among uids: [String]) -> Bool {
        let tail = ":output"
        guard uid.hasSuffix(tail) else { return false }
        return uids.contains(uid.dropLast(tail.count) + ":input")
    }

    var guessedFit: HeadphoneFit { Self.guessFit(name: name) }

    /// Earbuds or over-ear, from the name alone. A name that says nothing means earbuds: the listener can change it
    /// in Settings. Words for earbuds win ("... Studio Buds", "QuietComfort ... Earbuds").
    static func guessFit(name: String) -> HeadphoneFit {
        let n = name.lowercased()
        if n.contains("airpods max") { return .overEar }
        if ["bud", "wf-", "in-ear", "earphone", "earpods"].contains(where: { n.contains($0) }) { return .inEar }
        let overEarWords = ["quietcomfort", "wh-", "over-ear", "on-ear", "studio", "solo", "marshall major", "marshall monitor",
                            "px7", "px8", "mdr-", "ath-m"]
        return overEarWords.contains(where: { n.contains($0) }) ? .overEar : .inEar
    }

    var guessedKind: DeviceKind {
        Self.guessKind(name: name, isBuiltIn: isBuiltIn, dataSource: dataSource.map { CA.fourCC($0) }, transport: transport,
                       hasInput: hasInput)
    }

    /// What an output probably is, from its name first and then from how it is connected and whether it has a
    /// microphone (a headset does, a speaker mostly does not).
    static func guessKind(name: String, isBuiltIn: Bool, dataSource: String?, transport: UInt32, hasInput: Bool) -> DeviceKind {
        let isBluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        let n = name.lowercased()
        let headphoneWords = ["airpods", "beats", "buds", "headphone", "headset", "earbud", "earphone", "наушник", "wh-", "wf-",
                              "quietcomfort", "qc ", "momentum", "pods", "jabra", "marshall major", "marshall minor", "marshall motif"]
        let speakerWords = ["speaker", "колонк", "jbl", "boom", "marshall", "soundlink", "sonos", "homepod", "станция", "alice",
                            "flip", "charge", "xtreme", "pulse", "clip", "beosound", "srs-", "soundcore motion", "partybox", "tv"]
        if isBuiltIn {
            if dataSource == "hdpn" { return .headphones }
            return n.contains("headphone") ? .headphones : .laptop
        }
        if headphoneWords.contains(where: { n.contains($0) }) { return .headphones }
        if speakerWords.contains(where: { n.contains($0) }) { return isBluetooth || transport == kAudioDeviceTransportTypeAirPlay ? .speaker : .external }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return hasInput ? .headphones : .speaker
        case kAudioDeviceTransportTypeAirPlay:
            return .speaker
        case kAudioDeviceTransportTypeUSB:
            return hasInput ? .headphones : .external
        default:
            return .external
        }
    }
}
