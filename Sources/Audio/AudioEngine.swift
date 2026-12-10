import AudioToolbox
import CoreAudio
import Foundation

/// "System Audio Recording" permission through the private TCC framework: check without a prompt, or ask.
enum AudioCapturePermission {
    enum Status: String { case authorized, denied, unknown }
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    static var status: Status {
        guard let h = handle, let sym = dlsym(h, "TCCAccessPreflight") else { return .unknown }
        let f = unsafeBitCast(sym, to: Preflight.self)
        switch f("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the system prompt if the user hasn't answered yet. `.unknown` when the private call is unavailable:
    /// then just start the engine, macOS asks by itself on the first capture.
    static func request(_ done: @escaping (Status) -> Void) {
        guard let h = handle, let sym = dlsym(h, "TCCAccessRequest") else { done(.unknown); return }
        let f = unsafeBitCast(sym, to: Request.self)
        f("kTCCServiceAudioCapture" as CFString, nil) { granted in DispatchQueue.main.async { done(granted ? .authorized : .denied) } }
    }
}

/// The live path: a process tap of everything the Mac plays (minus ourselves) plus the real speaker, joined in a
/// private aggregate device; one C IOProc reads the tap, processes and writes the speaker.
///
/// Safety rules:
///  - the tap starts *unmuted* and only listens; the Mac's own sound is muted only after real samples arrive,
///    so a missing permission or a broken tap can never leave the Mac silent;
///  - our own process must be excluded from the tap, otherwise we would hear (and mute) ourselves: no exclusion,
///    no muting;
///  - while another app uses a physical microphone (a call), we step aside: their echo cancellation expects the
///    original sound;
///  - quitting or crashing destroys the tap and the Mac plays normally again.
final class AudioEngine {
    enum State: Equatable {
        case off
        case waiting              // running and listening; the Mac still plays its own sound
        case active               // processing everything
        case pausedForCall(String)
        case unsupported(String)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .waiting, .active, .pausedForCall: return true
            default: return false
            }
        }
    }

    private(set) var state: State = .off {
        didSet {
            guard state != oldValue else { return }
            if state != .active { makeup.release("\(state)") }
            Log.write("engine: \(state)")
            onState?(state)
        }
    }

    /// Raises the device volume by the level the auto level keeps in reserve (see VolumeMakeup).
    let makeup = VolumeMakeup(defaults: ProcessInfo.processInfo.environment["TIMBRE_FRESH"] == "1" ? nil : .standard)
    /// dB the auto level plays below the original; followed while `makeupAllowed`.
    var makeupTarget = 0.0
    var makeupAllowed = false {
        didSet { if !makeupAllowed && oldValue { makeup.release("not processing") } }
    }
    var onState: ((State) -> Void)?
    /// Called on the main queue after the output device changed and the engine was rebuilt for it.
    var onDevice: ((OutputDevice?) -> Void)?

    private(set) var device: OutputDevice?
    private(set) var sampleRate: Double = 48000
    private(set) var latencyMs: Double = 0
    /// The listener's own volume (dB): the device volume minus Timbre's make-up.
    private(set) var volumeDb: Double?
    /// What the device actually plays at, make-up included (for acoustic estimates such as room noise).
    var deviceVolumeDb: Double? { volumeDb.map { $0 + makeup.applied } }
    private(set) var playingApps: [PlayingApp] = []

    /// Tests: route to this device instead of the default output, and/or skip the tap (generator only).
    var outputOverrideUID: String?
    var useTap = true
    var pauseForCalls = true

    private var engine: OpaquePointer?
    private var host: OpaquePointer?
    private let lock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tapDesc: CATapDescription?
    private var muted = false
    private var excludedSelf = false
    private var signalConfirmed = false        // real samples seen at least once in this session
    private var params: tb_params = { var p = tb_params(); tb_params_default(&p); return p }()
    private var timer: Timer?
    private var tick = 0
    private var lastCallbacks: UInt64 = 0
    private var stalledTicks = 0
    private var idleLogged = false
    private var callQuietTicks = 0
    private var listening = false
    private var rebuildPending = false
    private var watchedDevice = AudioObjectID(kAudioObjectUnknown)
    private var lastPermission = AudioCapturePermission.Status.unknown
    private var silentWhilePlayingTicks = 0
    /// Processes that already had audio output open when the tap was built (chat apps and system services keep it
    /// open while silent).
    private var outputAtBuild: Set<pid_t> = []
    private var silentRetries = 0
    private var silentActiveTicks = 0
    private var selfMissingLogged = false
    /// Playing / paused as the player itself last said (lowercased bundle id), from its now-playing notifications.
    /// Unknown until the player changes state: Spotify keeps its output open while paused.
    var playerPlaying: [String: Bool] = [:]

    struct PlayingApp: Equatable {
        let bundleID: String?
        let path: String?
        let pid: pid_t
    }

    // MARK: lifecycle

    func start() {
        guard !state.isRunning else { return }
        makeup.recoverAfterCrash()
        installSystemListeners()
        build()
        if timer == nil {
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        makeup.release("off")      // before the tap goes: the original never plays at the raised volume
        teardown()
        state = .off
    }

    func setParams(_ p: tb_params) {
        params = p
        lock.lock()
        if let e = engine { var copy = p; tb_set_params(e, &copy) }
        lock.unlock()
    }

    /// Non-real-time access to the running engine (analysis rings, meters, generator). Nil when stopped.
    @discardableResult
    func withEngine<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let e = engine else { return nil }
        return body(e)
    }

    func hostStats() -> tb_host_stats? {
        lock.lock()
        defer { lock.unlock() }
        guard let h = host else { return nil }
        var s = tb_host_stats()
        tb_host_get_stats(h, &s)
        return s
    }

    func setTestInput(_ on: Bool) {
        lock.lock()
        if let h = host { tb_host_set_test_input(h, on ? 1 : 0) }
        lock.unlock()
    }

    // MARK: build / teardown

    private func fail(_ step: String, _ err: OSStatus) -> NSError {
        NSError(domain: "Timbre", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "\(step): OSStatus \(err) '\(CA.fourCC(UInt32(bitPattern: err)))'"])
    }

    private func build() {
        makeup.release("rebuild")
        teardown()
        let devID = outputOverrideUID.flatMap(CA.device(uid:)) ?? CA.defaultOutput()
        guard let id = devID, let dev = OutputDevice(id) else {
            device = nil
            state = .failed(tr("No sound output", "Нет устройства вывода"))
            onDevice?(nil)
            return
        }
        device = dev
        watchDevice(dev.id)
        volumeDb = CA.volumeDb(dev.id)
        if outputOverrideUID == nil, let pair = CA.stereoPair(dev.id), pair != [1, 2] {
            // Timbre writes stereo to channels 1 and 2: on an interface whose speakers sit on other outputs that
            // would be silence, so leave it alone
            state = .unsupported(tr("\(dev.name) plays stereo on outputs \(pair[0]) and \(pair[1])",
                                    "\(dev.name) играет стерео на выходах \(pair[0]) и \(pair[1])"))
            onDevice?(dev)
            return
        }
        if outputOverrideUID == nil, let reason = dev.unsupportedReason {
            state = .unsupported(reason)
            onDevice?(dev)
            return
        }
        do {
            var exclude: [AudioObjectID] = []
            if let me = CA.processObject(pid: getpid()) { exclude = [me] }
            excludedSelf = !exclude.isEmpty
            let startMuted = useTap && signalConfirmed && excludedSelf
            if useTap {
                let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
                desc.uuid = UUID()
                desc.name = "Timbre"
                desc.isPrivate = true
                desc.muteBehavior = startMuted ? .mutedWhenTapped : .unmuted
                var tap = AudioObjectID(kAudioObjectUnknown)
                let err = AudioHardwareCreateProcessTap(desc, &tap)
                guard err == noErr else { throw fail("AudioHardwareCreateProcessTap", err) }
                tapID = tap
                tapDesc = desc
            }
            var dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Timbre",
                kAudioAggregateDeviceUIDKey: "studio.nazaroff.timbre.aggregate." + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: dev.uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: dev.uid]],
            ]
            if let desc = tapDesc {
                dict[kAudioAggregateDeviceTapAutoStartKey] = true
                dict[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapDriftCompensationKey: true,
                                                          kAudioSubTapUIDKey: desc.uuid.uuidString]]
            }
            var agg = AudioObjectID(kAudioObjectUnknown)
            let aerr = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
            guard aerr == noErr else { throw fail("AudioHardwareCreateAggregateDevice", aerr) }
            aggregateID = agg

            var frames: UInt32 = 256
            var a = CA.address(kAudioDevicePropertyBufferFrameSize)
            _ = AudioObjectSetPropertyData(agg, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
            let rate = CA.nominalRate(agg)
            sampleRate = rate > 0 ? rate : (CA.nominalRate(dev.id) > 0 ? CA.nominalRate(dev.id) : 48000)

            let devInputs = CA.streamChannels(dev.id, kAudioObjectPropertyScopeInput)
            let aggInputs = CA.streamChannels(agg, kAudioObjectPropertyScopeInput)
            let aggOutputs = CA.streamChannels(agg, kAudioObjectPropertyScopeOutput)
            Log.write("engine: \(Log.anon(dev.settingsKey)) \(Int(sampleRate)) Hz, device inputs \(devInputs), aggregate in \(aggInputs) out \(aggOutputs), tap \(useTap), self excluded \(excludedSelf)")
            if dev.isBluetooth, sampleRate < LinkCodec.lowestRate {
                // a Bluetooth headset whose microphone is in use: the Mac talks to it in phone quality
                let holders = micHolders()
                Log.write("engine: the headset runs in its call mode (\(Int(sampleRate)) Hz); microphone in use by \(holders.isEmpty ? "nobody seen" : holders.joined(separator: ", "))")
            }
            if useTap && aggInputs.count <= devInputs.count {
                // nothing to process: running would only mute the Mac. Fail, so the Mac plays by itself; retried in 2 s
                throw fail("the tap stream is missing from the aggregate device", -1)
            }

            HRIR.installScene()
            guard let e = tb_engine_create(sampleRate) else { throw fail("tb_engine_create", -1) }
            guard let h = tb_host_create(e, Int32(devInputs.count), useTap ? 0 : 1) else {
                tb_engine_destroy(e)
                throw fail("tb_host_create", -1)
            }
            lock.lock()
            engine = e
            host = h
            var p = params
            tb_set_params(e, &p)
            tb_host_set_listen_only(h, startMuted || !useTap ? 0 : 1)
            lock.unlock()

            var proc: AudioDeviceIOProcID?
            let perr = AudioDeviceCreateIOProcID(agg, tb_host_ioproc, UnsafeMutableRawPointer(h), &proc)
            guard perr == noErr, let procID = proc else { throw fail("AudioDeviceCreateIOProcID", perr) }
            self.procID = procID
            setStreamUsage(agg, proc: procID, inputs: aggInputs.count, deviceInputs: devInputs.count)

            let serr = AudioDeviceStart(agg, procID)
            guard serr == noErr else { throw fail("AudioDeviceStart", serr) }
            muted = startMuted
            lastCallbacks = 0
            stalledTicks = 0
            silentWhilePlayingTicks = 0
            silentActiveTicks = 0
            refreshPlayingApps()
            outputAtBuild = Set(playingApps.map(\.pid))
            lastPermission = AudioCapturePermission.status
            let lat = 2 * Int(frames) + Int(tb_engine_latency(e))   // our IO buffer, the tap hop, the limiter look-ahead
            latencyMs = Double(lat) / sampleRate * 1000
            Log.write(String(format: "engine: running, ~%.1f ms added path latency, muted %@", latencyMs, muted ? "yes" : "no"))
            state = useTap ? (muted ? .active : .waiting) : .active
            onDevice?(dev)
        } catch {
            Log.write("engine: build failed: \(error.localizedDescription)")
            teardown()
            state = .failed(error.localizedDescription)
            onDevice?(dev)
        }
    }

    /// The speaker's own input streams (microphones of headsets, loopbacks) stay off: starting them would, for
    /// example, switch AirPods to their low-quality call profile.
    private func setStreamUsage(_ agg: AudioObjectID, proc: AudioDeviceIOProcID, inputs: Int, deviceInputs: Int) {
        guard inputs > 0, deviceInputs > 0 else { return }
        let size = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size * (inputs + 1)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size + 16, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        let countOffset = MemoryLayout<UnsafeMutableRawPointer>.size
        raw.storeBytes(of: UInt32(inputs), toByteOffset: countOffset, as: UInt32.self)
        for i in 0..<inputs {
            raw.storeBytes(of: UInt32(i < deviceInputs ? 0 : 1), toByteOffset: countOffset + 4 + 4 * i, as: UInt32.self)
        }
        var a = CA.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let err = AudioObjectSetPropertyData(agg, &a, 0, nil, UInt32(size), raw)
        Log.write("engine: device input streams off (\(deviceInputs) of \(inputs)): \(err == noErr ? "ok" : "OSStatus \(err)")")
    }

    private func teardown() {
        if let p = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapDesc = nil
        muted = false
        lock.lock()
        if let h = host { tb_host_destroy(h) }
        if let e = engine { tb_engine_destroy(e) }
        host = nil
        engine = nil
        lock.unlock()
    }

    // MARK: mute switching

    private func setMuted(_ on: Bool) -> Bool {
        guard let desc = tapDesc, tapID != kAudioObjectUnknown else { return false }
        desc.muteBehavior = on ? .mutedWhenTapped : .unmuted
        var a = CA.address(kAudioTapPropertyDescription)
        var ref: CATapDescription = desc
        let err = withUnsafeMutablePointer(to: &ref) { ptr in
            AudioObjectSetPropertyData(tapID, &a, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), ptr)
        }
        if err != noErr { Log.write("engine: changing tap mute failed: \(err)") }
        return err == noErr
    }

    private func engage() {
        guard excludedSelf else {
            if !selfMissingLogged {
                selfMissingLogged = true
                Log.write("engine: own process is not known to Core Audio, staying in listen-only mode")
            }
            return
        }
        lock.lock()
        if let h = host { tb_host_set_listen_only(h, 0) }
        lock.unlock()
        if setMuted(true) {
            muted = true
            signalConfirmed = true
            state = .active
        } else {
            signalConfirmed = true
            scheduleRebuild("mute switch failed, rebuilding muted")
        }
    }

    private func stepAside(_ why: String) {
        if muted, !setMuted(false) {
            // the original stays muted while we go quiet: remove the tap instead (that unmutes it), rebuild after
            Log.write("engine: could not unmute for the call, removing the tap")
            teardown()
            state = .pausedForCall(why)
            return
        }
        muted = false
        lock.lock()
        if let h = host { tb_host_set_listen_only(h, 1) }
        lock.unlock()
        state = .pausedForCall(why)
    }

    // MARK: polling (main thread, 20 Hz)

    private var catchUpSince: (tick: Int, gap: Double)?   // the volume make-up started catching up: when, how far
    private var catchUpGaveUp: Double?      // the target (in steps) it could not reach fast: slow pace for it

    private func poll() {
        tick += 1
        guard state.isRunning, let stats = hostStats() else {
            if tick % 40 == 0, case .failed = state { build() }      // retry every 2 s
            if tick % 20 == 0, case .pausedForCall = state { checkCalls() }   // the tap was removed for the call
            return
        }
        // IO stalled? (device vanished, sleep, Bluetooth hiccup)
        if stats.callbacks == lastCallbacks { stalledTicks += 1 } else { stalledTicks = 0; idleLogged = false }
        lastCallbacks = stats.callbacks
        if stalledTicks == 60 {
            // With the tap auto-starting, the aggregate device rests while no other app has its output running:
            // silence, not a stall. A real stall (device gone, sleep) shows up as soon as something plays.
            refreshPlayingApps()
            if useTap && playingApps.isEmpty {
                stalledTicks = 0
                if !idleLogged { Log.write("engine: idle, nothing is playing"); idleLogged = true }
            } else {
                scheduleRebuild("no IO for 3 s")
            }
        }

        // The volume make-up follows twice a second, but while it is still catching up (just switched on: the
        // processed sound is already the reserve quieter) every 0.1 s, in the same 0.5 dB steps: 4 dB in under a
        // second instead of four, so switching on is not a dip in level.
        // A device that cannot follow (stuck, refused, no volume) falls back to the slow pace after 5 s.
        let want = state == .active && makeupAllowed ? makeupTarget : 0
        let gap = min(want, 6) - makeup.applied
        let wantStep = (want / VolumeMakeup.step).rounded()
        let fast = gap >= VolumeMakeup.step - 0.01 && wantStep != catchUpGaveUp
        if fast && catchUpSince == nil { catchUpSince = (tick, gap) }
        if tick % (fast ? 2 : 10) == 0, let dev = device {
            let raw = CA.volumeDb(dev.id)
            let user = raw.map { $0 - makeup.applied }
            makeup.update(device: dev.id, uid: dev.settingsKey, raw: raw, target: want, muted: CA.isMuted(dev.id))
            volumeDb = user
            if let c = catchUpSince {
                let done = min(want, 6) - makeup.applied < VolumeMakeup.step - 0.01
                if done || tick - c.tick > 100 {
                    if c.gap >= 1.5 {          // switching on, not the reserve's everyday half-dB moves
                        Log.write(String(format: "volume make-up: %@ +%.1f dB after %.1f s", done ? "caught up to" : "stopped at",
                                         makeup.applied, Double(tick - c.tick) * 0.05))
                    }
                    if !done { catchUpGaveUp = wantStep }
                    catchUpSince = nil
                }
            }
        }
        if tick % 20 == 0 { checkCalls() }
        if tick % 40 == 0 { refreshPlayingApps() }

        // Active and muted, but this build's tap has brought nothing at all while some app has its output open (a
        // rebuilt tap that delivers zeros after a device switch or wake): give the Mac its own sound back within 2 s
        // and listen again. Costs nothing if that app was silent anyway. A tap that has delivered and then goes quiet
        // is a pause in the music, not this.
        if state == .active, useTap, muted {
            if !playingApps.isEmpty, stats.signalFrames == 0 { silentActiveTicks += 1 } else { silentActiveTicks = 0 }
            if silentActiveTicks >= 40 {
                silentActiveTicks = 0
                Log.write("engine: processing but the tap is silent while apps play, giving the Mac its sound back")
                if setMuted(false) {
                    muted = false
                    lock.lock()
                    if let h = host { tb_host_set_listen_only(h, 1) }
                    lock.unlock()
                    signalConfirmed = false              // the next build starts unmuted too
                    state = .waiting
                } else {
                    signalConfirmed = false
                    teardown()                           // no tap, no mute: the Mac plays by itself
                    state = .failed(tr("The audio route stopped responding", "Звуковой путь перестал отвечать"))
                }
                return
            }
        }

        if state == .waiting, useTap, stats.signalFrames > 0, stats.lastSignalCallback + 3 >= stats.callbacks {
            Log.write("engine: tap delivers sound, taking over")
            silentRetries = 0
            engage()
        } else if state == .waiting, useTap, !signalConfirmed {
            // A tap made before the permission was granted may keep delivering silence: rebuild once it flips,
            // and a few times if other apps play but nothing arrives.
            if tick % 20 == 0 {
                let p = AudioCapturePermission.status
                if p == .authorized, lastPermission != .authorized {
                    lastPermission = p
                    scheduleRebuild("permission granted")
                    return
                }
                lastPermission = p
            }
            // Sure (new output, or a player that says it plays): retry after 10 s, up to 3 times. Maybe (a player
            // whose output was already open and whose state is unknown, likely paused): once, after 60 s.
            let a = playingApps.map(audibility).max() ?? .no
            if a != .no, stats.signalFrames == 0 { silentWhilePlayingTicks += 1 } else { silentWhilePlayingTicks = 0 }
            if silentWhilePlayingTicks >= (a == .sure ? 200 : 1200), silentRetries < (a == .sure ? 3 : 1) {
                silentRetries += 1
                silentWhilePlayingTicks = 0
                scheduleRebuild("apps are playing but the tap is silent (retry \(silentRetries))")
            }
        }
    }

    private func checkCalls() {
        guard useTap, pauseForCalls else { return }
        let caller = micUser()
        if let caller = caller {
            callQuietTicks = 0
            if case .pausedForCall = state { return }
            Log.write("engine: microphone in use by \(caller), stepping aside")
            stepAside(caller)
        } else if case .pausedForCall = state {
            callQuietTicks += 1
            if callQuietTicks >= 2 {
                Log.write("engine: microphone free again")
                if hostStats() == nil { build(); return }       // the tap was removed for the call
                state = .waiting
                // the next real samples switch processing back on
            }
        }
    }

    /// Apple processes that carry real calls. Every other com.apple.* microphone user is a system service
    /// (Siri and "Hey Siri" listening in corespeechd, dictation, accessibility) and is not a call.
    private static let appleCallers = ["com.apple.facetime", "com.apple.avconference", "com.apple.telephonyutilities",
                                       "com.apple.mobilephone", "com.apple.webkit", "com.apple.safari"]

    /// Whether a process that records from a physical microphone should count as a call. Case-insensitive:
    /// Core Audio reports e.g. "com.apple.CoreSpeech".
    static func countsAsCall(bundleID: String) -> Bool {
        let b = bundleID.lowercased()
        if b.hasPrefix("com.apple.") { return appleCallers.contains { b.hasPrefix($0) } }
        return true
    }

    /// Every other process recording from a physical microphone right now, a call or not (for the log).
    func micHolders() -> [String] {
        let me = getpid()
        var names: [String] = []
        for p in CA.processes() where CA.isRunningInput(p) {
            let pid = CA.pid(ofProcess: p)
            guard pid != me, CA.inputDevices(ofProcess: p).contains(where: { CA.isPhysical($0) }) else { continue }
            let bundle = CA.bundleID(ofProcess: p) ?? ""
            names.append(!bundle.isEmpty ? bundle : CA.executablePath(pid: pid).map { ($0 as NSString).lastPathComponent } ?? "pid \(pid)")
        }
        return names
    }

    /// Name of another app that records from a physical microphone right now (a call), or nil.
    func micUser() -> String? {
        let me = getpid()
        for p in CA.processes() where CA.isRunningInput(p) {
            let pid = CA.pid(ofProcess: p)
            guard pid != me else { continue }
            let bundle = CA.bundleID(ofProcess: p) ?? ""
            if !Self.countsAsCall(bundleID: bundle) { continue }
            let devices = CA.inputDevices(ofProcess: p)
            guard devices.contains(where: { CA.isPhysical($0) }) else { continue }
            if !bundle.isEmpty { return bundle }
            return CA.executablePath(pid: pid).map { ($0 as NSString).lastPathComponent } ?? "pid \(pid)"
        }
        return nil
    }

    enum Audibility: Int, Comparable {
        case no, maybe, sure
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// Whether an app with open audio output is probably making sound. System services (Siri listening,
    /// notifications) never count; a player that said it paused doesn't; one that opened its output after the tap
    /// was built, or says it plays, surely does; a known player whose output was already open may.
    func audibility(_ app: PlayingApp) -> Audibility {
        let hint = AppHint.of(bundleID: app.bundleID, path: app.path)
        let b = (app.bundleID ?? "").lowercased()
        if b.hasPrefix("com.apple."), hint == .none, !b.hasPrefix("com.apple.webkit"), !b.hasPrefix("com.apple.safari") { return .no }
        if let said = playerPlaying[b] { return said ? .sure : .no }
        if !outputAtBuild.contains(app.pid) { return .sure }
        return hint != .none ? .maybe : .no
    }

    private func refreshPlayingApps() {
        let me = getpid()
        var apps: [PlayingApp] = []
        for p in CA.processes() where CA.isRunningOutput(p) {
            let pid = CA.pid(ofProcess: p)
            guard pid != me else { continue }
            apps.append(PlayingApp(bundleID: CA.bundleID(ofProcess: p), path: CA.executablePath(pid: pid), pid: pid))
        }
        if apps != playingApps { playingApps = apps }
    }

    // MARK: device changes

    private func scheduleRebuild(_ why: String) {
        guard !rebuildPending else { return }
        rebuildPending = true
        Log.write("engine: rebuild (\(why))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.rebuildPending = false
            if self.state != .off { self.build() }
        }
    }

    private func installSystemListeners() {
        guard !listening else { return }
        listening = true
        var a = CA.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(CA.system, &a, DispatchQueue.main) { [weak self] _, _ in
            guard let self, self.outputOverrideUID == nil else { return }
            self.scheduleRebuild("default output changed")
        }
    }

    private func watchDevice(_ id: AudioDeviceID) {
        guard id != watchedDevice else { return }
        watchedDevice = id
        for (sel, scope) in [(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput),
                             (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                             (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)] {
            var a = CA.address(sel, scope)
            guard AudioObjectHasProperty(id, &a) else { continue }
            AudioObjectAddPropertyListenerBlock(id, &a, DispatchQueue.main) { [weak self] _, _ in
                guard let self, self.watchedDevice == id else { return }
                self.scheduleRebuild("device \(CA.fourCC(sel)) changed")
            }
        }
    }
}
