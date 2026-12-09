import AppKit
import CoreAudio
import Foundation

/// Keeps Timbre from sounding quieter than the original. To keep loud masters clean the auto level plays up to
/// 4 dB below the original (headroom); this raises the device volume by the same amount while Timbre processes,
/// and puts it back the moment it stops (off, call, test, other device, quit; a device unplugged while raised,
/// or a crash, when the device is seen again).
///
/// The listener's own volume is always `device volume − applied`: a volume key press is taken as it is (never
/// fought or undone), and everything that depends on the volume (loudness compensation, headroom budget) reads
/// the listener's level, not the raised one. Never raises a device at the bottom of its range (turned down
/// means silent) or a muted one.
final class VolumeMakeup {
    private(set) var applied = 0.0              // dB currently added on top of the listener's volume
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var deviceUID = ""
    private var unsupportedLogged = Set<String>()
    private var refused = Set<String>()          // jumped past what was asked once: never raised again this run
    private var stuck: (uid: String, want: Double)?   // the device didn't move for this step: don't retry it
    /// A write whose read-back still showed the old volume: it may reach the device a moment later (Bluetooth).
    private var lateWrite: (uid: String, user: Double, from: Double, asked: Double, at: Date)?
    private let defaults: UserDefaults?
    private let io: Backend
    private let log: (String) -> Void
    private static let pendingKey = "volumeMakeupPending2"
    /// The most the volume moves per update (the engine polls twice a second).
    static let step = 0.5

    /// Device volume access; Core Audio in the app, a fake device in the self-test.
    struct Backend {
        var get: (AudioDeviceID) -> Double?
        var set: (AudioDeviceID, Double) -> Bool
        var canSet: (AudioDeviceID) -> Bool
        var find: (String) -> AudioDeviceID?
        var floor: (AudioDeviceID) -> Double?       // bottom of the device's dB range
        var top: (AudioDeviceID) -> Double = { _ in 0 }   // top of it (a few devices go above 0 dB)
        /// Whether a pid is a running Timbre (after a reboot an old pid can belong to anything).
        var isTimbre: (pid_t) -> Bool = { pid in
            kill(pid, 0) == 0 && NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        static let coreAudio = Backend(get: { CA.volumeDb($0) }, set: { CA.setVolumeDb($0, $1) },
                                       canSet: { CA.canSetVolumeDb($0) }, find: { CA.device(settingsKey: $0) },
                                       floor: { CA.dbVolumeUnreliable($0) ? CA.bluetoothFloorDb : CA.volumeRangeDb($0)?.lowerBound },
                                       top: { CA.dbVolumeUnreliable($0) ? 0 : max(CA.volumeRangeDb($0)?.upperBound ?? 0, 0) })
    }

    /// A raise still on a device: the listener's level, what was set, and which process set it.
    private struct Pending: Codable { var user: Double; var set: Double; var pid: Int32 }

    /// `defaults`: where raises still on a device are remembered until taken back (nil: nowhere).
    init(defaults: UserDefaults?, backend: Backend = .coreAudio, log: @escaping (String) -> Void = { Log.write($0) }) {
        self.defaults = defaults
        io = backend
        self.log = log
    }

    /// Moves toward `target` dB on `dev` (0 goes back). `raw` is the device volume just read.
    func update(device dev: AudioDeviceID, uid: String, raw: Double?, target: Double, muted: Bool) {
        if dev != device || uid != deviceUID, applied != 0 { release("other device") }
        // a raise left from an unplug or a crash (not our own write still on its way: that one is handled below)
        if applied == 0, lateWrite?.uid != uid, takeBack(uid: uid, dev: dev) { return }
        guard let raw else { return }
        if let w = lateWrite, w.uid == uid {
            if abs(raw - w.asked) < 0.3 {
                // the last write landed after its read-back: count it now, or the listener's level would drift up
                lateWrite = nil
                stuck = nil
                // what the device rounding leaves of a give-back is no raise: counted as one, a release every tick
                // put the same level back forever (seen with the volume at the bottom)
                let a = raw - w.user
                applied = a < Self.step / 2 ? 0 : a
                device = dev
                deviceUID = uid
                if applied > 0 { remember(uid, Pending(user: w.user, set: raw, pid: getpid())) } else { forget(uid) }
                return
            }
            if abs(raw - w.from) > 0.01 || Date().timeIntervalSince(w.at) > 1.5 {                   // a key, or never came
                lateWrite = nil
                if applied == 0 { forget(uid) }
            } else { return }                                                                        // still on its way
        }
        let user = raw - applied
        let atFloor = io.floor(dev).map { user <= $0 + 1 } ?? (user <= -60)
        var want = (max(0, min(target, 6)) / Self.step).rounded() * Self.step
        if atFloor { want = 0 }
        if muted { want = applied }
        if want == 0, applied != 0 { release(atFloor ? "volume at the bottom" : "no reserve"); return }
        guard abs(want - applied) >= Self.step - 0.01 else { return }
        if let st = stuck, st.uid == uid, st.want == want { return }
        if refused.contains(uid) { return }
        guard io.canSet(dev) else {
            if want > 0, !unsupportedLogged.contains(uid) {
                unsupportedLogged.insert(uid)
                log("volume make-up: \(Log.anon(uid)) has no settable volume, Timbre stays a little quieter there")
            }
            return
        }
        let next = applied + min(max(want - applied, -Self.step), Self.step)
        let first = applied == 0
        let asked = min(user + next, io.top(dev))
        // remembered before the write: a crash right after it (or a write that shows up late) still gets given back
        if next > 0 { remember(uid, Pending(user: user, set: asked, pid: getpid())) }
        guard io.set(dev, asked) else {
            if applied == 0 { forget(uid) }
            return
        }
        let now = io.get(dev) ?? asked                    // the device may round to its own steps
        if now > asked + 1 {
            // coarse steps rounded up (a Bluetooth volume can jump several dB): put it back and leave this device be
            _ = io.set(dev, raw)
            if applied == 0 { forget(uid) }
            refused.insert(uid)
            log(String(format: "volume make-up: %@ jumped %.1f dB for a %.1f dB step, put back; not raised again", Log.anon(uid), now - raw, next - applied))
            return
        }
        if abs(now - raw) < 0.01 { stuck = (uid, want); lateWrite = (uid, user, raw, asked, Date()); return }
        stuck = nil
        applied = max(0, now - user)
        device = dev
        deviceUID = uid
        if first, applied > 0 { log(String(format: "volume make-up: +%.1f dB on %@ (your volume %.1f dB)", applied, Log.anon(uid), user)) }
        if applied > 0 { remember(uid, Pending(user: user, set: now, pid: getpid())) } else { forget(uid) }
    }

    /// Puts the listener's volume back. Safe to call any time. If the device can't be reached (unplugged), the
    /// raise stays remembered and is taken back when it comes back.
    func release(_ why: String) {
        if let w = lateWrite {
            // a raise may still be on its way: write the listener's level after it, so the last write wins. Only a
            // raise, only within the moment it can still land, and only while the device still shows the level
            // before or after it: a give-back already done or a volume the listener has moved since is left alone.
            lateWrite = nil
            if applied == 0, w.asked > w.user + 0.01, Date().timeIntervalSince(w.at) < 1.5,
               let dev = io.find(w.uid), let now = io.get(dev), abs(now - w.from) < 0.01 || abs(now - w.asked) < 0.3 {
                if io.set(dev, w.user) { forget(w.uid) }
            }
        }
        guard applied != 0, device != kAudioObjectUnknown else { return }
        let uid = deviceUID, add = applied
        applied = 0
        device = AudioDeviceID(kAudioObjectUnknown)
        stuck = nil
        guard let dev = io.find(uid), let raw = io.get(dev) else {
            log(String(format: "volume make-up: %@ is gone with +%.1f dB, will give it back when it returns (%@)", Log.anon(uid), add, why))
            return
        }
        let rec = pending()[uid]
        // untouched since we set it: back to exactly the listener's level (no drift from device rounding)
        let back = rec.map { abs(raw - $0.set) < 0.3 ? $0.user : raw - add } ?? (raw - add)
        guard io.set(dev, back) else {
            // gone between the read and the write (a Bluetooth disconnect): keep the record, give it back later
            remember(uid, Pending(user: raw - add, set: raw, pid: getpid()))
            log(String(format: "volume make-up: could not give back %.1f dB on %@, will when it is seen again (%@)", add, Log.anon(uid), why))
            return
        }
        lateWrite = (uid, back, raw, back, Date())    // a read that still shows the raised level is not the listener's
        forget(uid)
        log(String(format: "volume make-up: released %.1f dB (%@)", add, why))
    }

    /// At launch: give back raises left by a run that didn't end normally, for every device that is here now.
    func recoverAfterCrash() {
        for uid in pending().keys {
            if let dev = io.find(uid) { _ = takeBack(uid: uid, dev: dev) }
        }
    }

    /// Takes back a remembered raise on `uid` left by a run that is no longer alive. True if the volume moved.
    @discardableResult
    private func takeBack(uid: String, dev: AudioDeviceID) -> Bool {
        guard let rec = pending()[uid] else { return false }
        if rec.pid != getpid(), io.isTimbre(rec.pid) { return false }    // another Timbre is alive and owns it
        if rec.pid == getpid(), applied != 0 { return false }
        guard let raw = io.get(dev) else { return false }                  // can't read it now: keep it for later
        guard abs(raw - rec.set) < 1 else { forget(uid); return false }    // moved since: the listener's, leave it
        guard io.set(dev, rec.user) else { return false }
        forget(uid)
        log(String(format: "volume make-up: gave back %.1f dB left on %@", rec.set - rec.user, Log.anon(uid)))
        return true
    }

    private func pending() -> [String: Pending] {
        guard let d = defaults?.data(forKey: Self.pendingKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Pending].self, from: d)) ?? [:]
    }

    private func remember(_ uid: String, _ p: Pending) {
        guard let defaults else { return }
        var all = pending()
        all[uid] = p
        defaults.set(try? JSONEncoder().encode(all), forKey: Self.pendingKey)
    }

    private func forget(_ uid: String) {
        guard let defaults else { return }
        var all = pending()
        guard all.removeValue(forKey: uid) != nil else { return }
        if all.isEmpty { defaults.removeObject(forKey: Self.pendingKey) } else { defaults.set(try? JSONEncoder().encode(all), forKey: Self.pendingKey) }
    }
}

extension CA {
    private static let volumeElements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]

    private static func settable(_ d: AudioDeviceID, _ el: AudioObjectPropertyElement) -> Bool {
        var a = address(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, el)
        guard AudioObjectHasProperty(d, &a) else { return false }
        var s: DarwinBoolean = false
        return AudioObjectIsPropertySettable(d, &a, &s) == noErr && s.boolValue
    }

    /// The device a settings key names, only while it plays through that route: built-in speakers and the headphone
    /// jack share one device, and a raise on the speakers must not be given back on the headphones.
    static func device(settingsKey key: String) -> AudioDeviceID? {
        let parts = key.split(separator: "#", maxSplits: 1).map(String.init)
        guard let first = parts.first, let d = device(uid: first) else { return nil }
        if parts.count == 2, dataSource(d).map(fourCC) != parts[1] { return nil }
        return d
    }

    /// Below this (scalar 0.2) a Bluetooth device is never raised: its steps are coarse down there.
    static let bluetoothFloorDb = 40 * log10(0.2)

    private static func scalarSettable(_ d: AudioDeviceID, _ el: AudioObjectPropertyElement) -> Bool {
        var a = address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el)
        guard AudioObjectHasProperty(d, &a) else { return false }
        var s: DarwinBoolean = false
        return AudioObjectIsPropertySettable(d, &a, &s) == noErr && s.boolValue
    }

    static func canSetVolumeDb(_ d: AudioDeviceID) -> Bool {
        if dbVolumeUnreliable(d) { return volumeElements.contains { scalarSettable(d, $0) } }
        return volumeElements.contains { settable(d, $0) }
    }

    /// The device's output volume range in dB (main element, else channel 1).
    static func volumeRangeDb(_ d: AudioDeviceID) -> ClosedRange<Double>? {
        for el in volumeElements {
            var ra = address(kAudioDevicePropertyVolumeRangeDecibels, kAudioObjectPropertyScopeOutput, el)
            guard AudioObjectHasProperty(d, &ra) else { continue }
            var r = AudioValueRange()
            var size = UInt32(MemoryLayout<AudioValueRange>.size)
            if AudioObjectGetPropertyData(d, &ra, 0, nil, &size, &r) == noErr, r.mMinimum <= r.mMaximum {
                return r.mMinimum...r.mMaximum
            }
        }
        return nil
    }

    /// Sets the output volume in dB: on the main element if it has one, else on each of the first two channels.
    @discardableResult
    static func setVolumeDb(_ d: AudioDeviceID, _ db: Double) -> Bool {
        if dbVolumeUnreliable(d) {
            // its dB volume is not the real one: move the scalar, with the same 40·log10 mapping it is read with
            let main = scalarSettable(d, kAudioObjectPropertyElementMain)
            let els = main ? [kAudioObjectPropertyElementMain] : [1, 2].filter { scalarSettable(d, $0) }
            func asDb(_ s: Float32) -> Double { s <= 0.0001 ? -90 : 40 * log10(Double(s)) }
            let ref: Float32? = main ? nil : value(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 1, initial: Float32(0))
            var ok = false
            for el in els {
                var target = db
                if let ref, let cur: Float32 = value(d, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, initial: Float32(0)) {
                    target = asDb(cur) + (db - asDb(ref))          // same move on every channel: the balance stays
                }
                var v = Float32(min(max(pow(10, target / 40), 0), 1))
                var a = address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el)
                if AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr { ok = true }
            }
            return ok
        }
        let main = settable(d, kAudioObjectPropertyElementMain)
        let els = main ? [kAudioObjectPropertyElementMain] : [1, 2].filter { settable(d, $0) }
        // no main control: the channels may differ (the balance slider sets them apart). `db` is meant for channel 1,
        // the one volumeDb reads; every channel moves by the same amount so the balance stays as the listener set it.
        let ref: Float32? = main ? nil : value(d, kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, 1, initial: Float32(0))
        var ok = false
        for el in els {
            var a = address(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, el)
            var range = AudioValueRange()
            var size = UInt32(MemoryLayout<AudioValueRange>.size)
            var ra = address(kAudioDevicePropertyVolumeRangeDecibels, kAudioObjectPropertyScopeOutput, el)
            var v = Float32(db)
            if let ref, let cur: Float32 = value(d, kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, el, initial: Float32(0)) {
                v = cur + (Float32(db) - ref)
            }
            if AudioObjectGetPropertyData(d, &ra, 0, nil, &size, &range) == noErr {
                v = min(max(v, Float32(range.mMinimum)), Float32(range.mMaximum))
            }
            if AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr { ok = true }
        }
        return ok
    }
}
