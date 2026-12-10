import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// The 30 Hz meters live apart from the model so only the spectrum view redraws at that rate.
final class MeterModel: ObservableObject {
    @Published var snapshot = Analyzer.Snapshot()
}

/// The hub: settings per output device, the engine, the analyzer, Spotify / Music, the microphone.
/// Everything the UI shows comes from here; everything the UI changes goes through here.
final class AppModel: ObservableObject {
    static var shared: AppModel!

    let demo: Bool
    let store: Store
    let engine = AudioEngine()
    let analyzer = Analyzer()
    let nowPlaying = NowPlaying()
    let meters = MeterModel()
    let noise = NoiseMonitor()
    let updater = Updater()
    private var updateTimer: Timer?

    @Published private(set) var enabled: Bool
    @Published private(set) var welcomed: Bool
    @Published private(set) var engineState: AudioEngine.State = .off
    @Published private(set) var device: OutputDevice?
    @Published private(set) var deviceKey = ""
    @Published private(set) var settings = DeviceSettings.defaults(for: .laptop)
    @Published private(set) var isNewDevice = false
    @Published private(set) var mode: SoundMode = .music          // resolved, never .auto
    @Published private(set) var modeReason = ""
    @Published private(set) var content: ContentKind = .unknown
    @Published private(set) var track: NowPlaying.Track?
    @Published private(set) var tuning: Tuning?
    @Published private(set) var permission: AudioCapturePermission.Status = .unknown
    @Published private(set) var micPermissionDenied = false
    @Published private(set) var noiseFactor = 0.0
    @Published private(set) var micProblem: String?
    /// How much quieter than the original Timbre plays to keep loud masters clean (dB, ≥ 0), for the window.
    @Published private(set) var headroomShown = 0.0
    @Published private(set) var testRunning = false                // hearing test / room calibration owns the output
    @Published var comparing = false { didSet { if comparing != oldValue { scheduleCompose() } } }

    var panelVisible = false
    /// The signal-path picture in Settings is on screen: the meters flow, and on Bluetooth so does the link estimate.
    var pathVisible = false { didSet { if pathVisible != oldValue { syncLink() } } }
    var hearing: HearingProfile? { store.state.hearing }
    var prefs: Prefs { store.state.prefs }

    private var control = Analyzer.Control()
    private var playingApps: [AudioEngine.PlayingApp] = []
    private var pendingMode: SoundMode?
    private var pendingSince = Date.distantPast
    private var composeQueued = false
    private var lastParams: tb_params?
    private var timer: Timer?
    private var lastVolume: Double?
    private var ticks = 0
    /// Counters for `--smoke`: did the live loop actually run?
    private(set) var stats = (controls: 0, composes: 0, pushes: 0)
    var lastControl: Analyzer.Control { control }

    init() {
        demo = false
        store = Store()
        enabled = store.state.enabled
        welcomed = store.state.welcomed
    }

    /// Snapshots and previews: no tap, no microphone, no observers, no state.json.
    init(demoState: StoredState) {
        demo = true
        store = Store(memory: demoState)
        enabled = demoState.enabled
        welcomed = demoState.welcomed
    }

    // MARK: start

    func start() {
        guard !demo else { return }
        Composer.voicing = Composer.Voicing(overrides: prefs.voicing ?? [:])
        Composer.overEar = Composer.OverEar(overrides: prefs.overEar ?? [:])
        // a new version is only announced (panel line, About); installing stays the listener's choice
        if prefs.checkUpdates && welcomed { updater.checkIfDue() }      // not before the welcome is answered
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            guard let self, self.prefs.checkUpdates, self.welcomed, !self.demo else { return }
            self.updater.checkIfDue()
        }
        nowPlaying.genreLookup = prefs.genreLookup
        nowPlaying.genreCache = store.state.genreCache
        nowPlaying.onGenreCacheChange = { [weak self] c in self?.store.update { $0.genreCache = c } }
        nowPlaying.onChange = { [weak self] t, isNew in self?.trackChanged(t, isNew) }
        nowPlaying.start()

        analyzer.onSnapshot = { [weak self] s in
            guard let self else { return }
            if self.panelVisible || self.pathVisible { self.meters.snapshot = s }
            self.noise.output(meanSquare: s.outMeanSquare, volumeDb: self.engine.deviceVolumeDb)
        }
        analyzer.onControl = { [weak self] c in
            self?.stats.controls += 1
            self?.control = c
            self?.rememberLevel(c)
            self?.engine.makeupTarget = c.headroomDb
            if let self, abs(c.headroomDb - self.headroomShown) >= 0.2 || (c.headroomDb < 0.05 && self.headroomShown > 0) {
                self.headroomShown = c.headroomDb < 0.05 ? 0 : c.headroomDb
            }
            self?.scheduleCompose()
        }
        analyzer.classifier.onKind = { [weak self] k in
            self?.content = k
            self?.resolveMode()
        }
        engine.pauseForCalls = prefs.pauseForCalls
        engine.onState = { [weak self] s in self?.engineState = s }
        engine.onDevice = { [weak self] d in self?.deviceChanged(d) }

        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        permission = AudioCapturePermission.status
        // Before the engine exists, show the default output's settings
        if let id = CA.defaultOutput(), let d = OutputDevice(id) { deviceChanged(d) }
        if !demo { engine.makeup.recoverAfterCrash() }   // a raise a crashed run left, even if Timbre stays off now
        if welcomed && enabled { startEngine() }
        if prefs.noiseAdaptation && enabled && welcomed { startNoise() }
        let own = (prefs.voicing ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let over = (prefs.overEar ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        Log.write("app: started on \(MacModel.name) (\(MacModel.laptopSpeakers.rawValue) built-in speakers, their sound: \(own.isEmpty ? "default" : own); over-ear headphones: \(over.isEmpty ? "default" : over)), welcomed \(welcomed), enabled \(enabled), permission \(permission.rawValue)")
    }

    func startEngine() {
        guard !demo, welcomed, enabled, !engine.state.isRunning else { return }
        compose()
        let begin = { [weak self] in
            guard let self, self.enabled, !self.engine.state.isRunning else { return }
            self.engine.start()
            self.analyzer.start(engine: self.engine)
        }
        if AudioCapturePermission.status == .authorized {
            permission = .authorized
            begin()
            return
        }
        // Ask first; whatever the answer, start: the tap only listens until real sound arrives, and if the
        // permission comes later (System Settings) the engine notices and rebuilds by itself.
        AudioCapturePermission.request { [weak self] st in
            Log.write("app: audio capture permission answer: \(st.rawValue)")
            self?.permission = st
            begin()
        }
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        store.update { $0.enabled = on }
        if demo { return }
        if on {
            startEngine()
            if prefs.noiseAdaptation { startNoise() }
        } else {
            engine.stop()
            engineState = .off
            noise.stop()          // no orange microphone dot while Timbre is off
            noiseFactor = 0
        }
    }

    func finishWelcome(noiseAdaptation: Bool) {
        welcomed = true
        enabled = true
        store.update { $0.welcomed = true; $0.enabled = true }
        if noiseAdaptation { setNoiseAdaptation(true) }
        startEngine()
    }

    // MARK: periodic

    private func tick() {
        ticks += 1
        if let v = engine.volumeDb, abs(v - (lastVolume ?? -999)) > 0.25 {
            lastVolume = v
            scheduleCompose()
        }
        if engine.playingApps != playingApps {
            playingApps = engine.playingApps
            resolveMode()
        } else if pendingMode != nil {
            resolveMode()
        }
        if ticks % 8 == 0, !engine.state.isRunning || engineState == .waiting {
            let p = AudioCapturePermission.status
            if p != permission { permission = p }
        }
        if noise.running {
            noise.paused = testRunning
            let f = noise.tick()
            if abs(f - noiseFactor) > 0.04 || (f < 0.02 && noiseFactor >= 0.02) {
                noiseFactor = f
                scheduleCompose()
            }
        }
    }

    // MARK: device

    /// Each output's last auto-level trim and room [trim, room], kept across launches: a device starts from its
    /// own, not from the one before it (a laptop's trim on earbuds made a loud master limit for seconds).
    private var levelMemory = (UserDefaults.standard.dictionary(forKey: "levelByDevice") as? [String: [Double]]) ?? [:]
    private var levelSaved = Date.distantPast

    private func rememberLevel(_ c: Analyzer.Control) {
        let key = deviceKey
        guard !key.isEmpty, enabled else { return }
        levelMemory[key] = [c.trimDb, c.headroomDb]
        if Date().timeIntervalSince(levelSaved) > 10 {
            levelSaved = Date()
            UserDefaults.standard.set(levelMemory, forKey: "levelByDevice")
        }
    }

    /// The link estimate runs only for a Bluetooth output and only while its picture is looked at.
    private func syncLink() { analyzer.setLink(pathVisible && (device?.isBluetooth ?? false)) }

    private func deviceChanged(_ d: OutputDevice?) {
        device = d
        syncLink()
        guard let d else { return }
        let key = d.settingsKey
        let known = store.state.devices[key]
        let changed = key != deviceKey
        deviceKey = key
        settings = known ?? Self.guessed(d)
        isNewDevice = known == nil && d.unsupportedReason == nil
        if store.state.deviceNames[key] != d.name { store.update { $0.deviceNames[key] = d.name } }
        if changed {
            Log.write("app: output \(Log.anon(key)) as \(settings.kind.rawValue)\(known == nil ? " (new, guessed)" : "")")
            analyzer.newTrack()
            let m = levelMemory[key]
            // never from a remembered raise: a quiet clip can leave the trim at +12 dB, and a loud master starting
            // there met 11-15 dB of limiting for its first seconds
            analyzer.start(trim: min(m?.first ?? 0, 0), headroom: m?.last ?? 0)
        }
        resolveMode(immediate: true)
        scheduleCompose()
        // A headset's microphone can appear a moment after its output: look once more before the guess plays for long.
        if known == nil, d.isBluetooth, settings.kind == .speaker {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.guessAgain(key) }
        }
    }

    private static func guessed(_ d: OutputDevice) -> DeviceSettings {
        var s = DeviceSettings.defaults(for: d.guessedKind)
        s.fit = d.guessedFit
        return s
    }

    private func guessAgain(_ key: String) {
        guard isNewDevice, key == deviceKey, let id = device?.id, let fresh = OutputDevice(id),
              fresh.guessedKind != settings.kind else { return }
        device = fresh
        settings = Self.guessed(fresh)
        Log.write("app: output \(Log.anon(key)) as \(settings.kind.rawValue) (new, guessed again)")
        resolveMode(immediate: true)
        scheduleCompose()
    }

    /// The popover's "what is this?" card for a device seen for the first time.
    func confirmKind(_ kind: DeviceKind) {
        if kind != settings.kind || isNewDevice {
            Log.write("app: output \(Log.anon(deviceKey)) is \(kind.rawValue), the listener says\(isNewDevice ? "" : " (was \(settings.kind.rawValue))")")
        }
        var s = DeviceSettings.defaults(for: kind)
        s.mode = settings.mode
        s.room = settings.room
        s.fit = settings.fit
        settings = s
        isNewDevice = false
        saveSettings()
    }

    func updateSettings(_ body: (inout DeviceSettings) -> Void) {
        var s = settings
        body(&s)
        guard s != settings || isNewDevice else { return }
        if s.fit != settings.fit { Log.write("app: output \(Log.anon(deviceKey)) headphones are \(s.fit.rawValue), the listener says") }
        settings = s
        isNewDevice = false
        saveSettings()
    }

    /// Settings of another remembered device (Sound section of the window).
    func updateSettings(forKey key: String, _ body: (inout DeviceSettings) -> Void) {
        if key == deviceKey { updateSettings(body); return }
        guard var s = store.state.devices[key] else { return }
        body(&s)
        store.update { $0.devices[key] = s }
        objectWillChange.send()
    }

    func forgetDevice(_ key: String) {
        store.update { $0.devices[key] = nil; $0.deviceNames[key] = nil }
        if key == deviceKey, let d = device { deviceChanged(d) }
        objectWillChange.send()
    }

    private func saveSettings() {
        guard !deviceKey.isEmpty else { return }
        let s = settings, key = deviceKey
        store.update { $0.devices[key] = s }
        resolveMode(immediate: true)
        scheduleCompose()
    }

    var rememberedDevices: [(key: String, name: String, settings: DeviceSettings)] {
        store.state.devices.map { (key: $0.key, name: store.state.deviceNames[$0.key] ?? $0.key, settings: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: macros and artist memory

    /// Per artist and per kind of device: a bass-heavy artist on a laptop wants other knobs than on headphones.
    var artistKey: String? {
        guard settings.manual, prefs.artistMemory, let t = track, t.playing, !t.artist.isEmpty, mode == .music else { return nil }
        return t.artist.lowercased() + "|" + settings.kind.rawValue
    }

    var artistOverride: Bool { artistKey.flatMap { store.state.artistMacros[$0] } != nil }

    /// The knobs in effect: the device preset unless the sound is set by hand.
    var macros: Macros {
        settings.effectiveMacros(artist: artistKey.flatMap { store.state.artistMacros[$0] })
    }

    func setManual(_ on: Bool) {
        updateSettings { $0.setManual(on) }
    }

    /// How much of the enhancement plays; nil = as tuned (100 %).
    /// Width chosen without manual tuning; nil goes back to the preset.
    func setSpaceChoice(_ v: Double?) {
        updateSettings { $0.spaceChoice = v.map { min(max($0, 0), 1) } }
    }

    func setMacros(_ m: Macros) {
        let m = m.clamped()
        if let k = artistKey, store.state.artistMacros[k] != nil {
            store.update { $0.artistMacros[k] = m }
            objectWillChange.send()
            scheduleCompose()
        } else {
            updateSettings { $0.macros = m }
        }
    }

    func setArtistOverride(_ on: Bool) {
        guard let k = artistKey else { return }
        let current = macros
        store.update { $0.artistMacros[k] = on ? current : nil }
        objectWillChange.send()
        scheduleCompose()
    }

    var artistEntries: [(key: String, artist: String, kind: DeviceKind)] {
        store.state.artistMacros.keys.sorted().compactMap { k in
            let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let kind = DeviceKind(rawValue: parts[1]) else { return nil }
            return (k, parts[0], kind)
        }
    }

    func forgetArtist(_ key: String) {
        store.update { $0.artistMacros[key] = nil }
        objectWillChange.send()
        scheduleCompose()
    }

    // MARK: modes

    func setMode(_ m: SoundMode) { updateSettings { $0.mode = m } }

    private func trackChanged(_ t: NowPlaying.Track?, _ isNew: Bool) {
        if let app = t?.app ?? track?.app, let bundle = NowPlaying.bundleID(of: app) {
            engine.playerPlaying[bundle] = t?.playing ?? false
        }
        track = t
        if isNew, t?.playing == true {
            analyzer.newTrack()
            Log.write("app: track changed [\(t?.genre ?? "no genre")]")
            // once the auto level has settled: what the listener actually got (for "I hear no difference" reports)
            let id = t?.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.track?.id == id, self.track?.playing == true else { return }
                self.logSoundState()
            }
        }
        resolveMode()
        scheduleCompose()
    }

    private func logSoundState() {
        let s = settings, t = tuning
        func db(_ v: Double?) -> String { v.map { String(format: "%.1f dB", $0) } ?? "?" }
        var line = "app: sound at 20 s: \(engine.device.map { Log.anon($0.settingsKey) } ?? "?") as \(s.kind.rawValue)\(s.kind == .headphones && s.fit == .overEar ? " (over-ear)" : ""), \(enabled ? mode.rawValue : "off")"
        line += ", volume \(db(engine.volumeDb)) (device \(db(engine.deviceVolumeDb)))"
        line += String(format: ", dose %.2f, space %@, %@", tuning?.dose ?? 1,
                       s.spaceChoice.map { String(format: "%.2f", $0) } ?? "default", s.manual ? "manual" : "auto")
        line += String(format: ", boosts x%.2f, reserve %.1f dB, trim %+.1f dB", control.boostScale, control.headroomDb, control.trimDb)
        if let t {
            line += String(format: ", loudness comp %.1f dB, spatial %.2f, width %.2f, spread %.2f, scene %.2f, vbass %.2f", t.loudnessCompDb,
                           t.params.spatialAmount, t.params.width, t.params.spreadAmount, t.params.sceneAmount, t.params.vbassAmount)
            line += ", badges: " + t.badges.joined(separator: ", ")
        }
        Log.write(line)
    }

    private func appName(_ a: AudioEngine.PlayingApp) -> String {
        if let b = a.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        if let p = a.path { return ((p as NSString).lastPathComponent as NSString).deletingPathExtension }
        return a.bundleID ?? "?"
    }

    /// Auto mode: what is playing (games and calls first), then what the classifier hears. A new decision has
    /// to hold for 3 s before the sound changes, so it never jumps around inside a song.
    private func resolveMode(immediate: Bool = false) {
        var m = mode, why = modeReason
        if settings.mode != .auto {
            m = settings.mode
            why = ""
        } else {
            // Core Audio reports apps as "playing" while they merely keep their audio open (an idle messenger
            // does), so app hints are weak: a playing track and what the classifier hears come first,
            // except for games, whose music would otherwise read as "music".
            let hinted = playingApps.map { ($0, AppHint.of(bundleID: $0.bundleID, path: $0.path)) }
            if track?.playing == true, let t = track {
                m = .music; why = t.app == "Music" ? "Apple Music" : t.app
            } else if let g = hinted.first(where: { $0.1 == .game }) {
                m = .game; why = appName(g.0)
            } else if content != .unknown {
                m = content.mode; why = tr("sounds like \(content.title)", "похоже на: \(content.title)")
            } else if let a = hinted.first(where: { $0.1 == .music }) {
                m = .music; why = appName(a.0)
            } else if let v = hinted.first(where: { $0.1 == .video }) {
                m = .movie; why = appName(v.0)
            } else if let c = hinted.first(where: { $0.1 == .call }) {
                m = .voice; why = appName(c.0)
            }
        }
        if m == mode {
            pendingMode = nil
            if why != modeReason { modeReason = why }
            return
        }
        let now = Date()
        if immediate || settings.mode != .auto || tuning == nil {
            apply(m, why)
        } else if pendingMode != m {
            pendingMode = m
            pendingSince = now
        } else if now.timeIntervalSince(pendingSince) >= 3 {
            apply(m, why)
        }
    }

    private func apply(_ m: SoundMode, _ why: String) {
        if settings.mode == .auto { Log.write("app: auto mode -> \(m.rawValue) (\(why))") }
        mode = m
        modeReason = why
        pendingMode = nil
        scheduleCompose()
    }

    // MARK: compose

    private func scheduleCompose() {
        guard !composeQueued else { return }
        composeQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.composeQueued = false
            self?.compose()
        }
    }

    private var style: TonalBalancer.Style { NowPlaying.style(forGenre: track?.playing == true ? track?.genre : nil) }

    func compose() {
        engine.makeupAllowed = !demo && prefs.keepVolume && enabled && !testRunning && engine.outputOverrideUID == nil
        var s = settings
        s.macros = macros
        var ctx = TuningContext(settings: s)
        ctx.enabled = enabled && !comparing && !testRunning
        ctx.mode = mode
        ctx.hearing = hearing
        ctx.adaptive = control.adaptive
        ctx.volumeDb = engine.volumeDb
        ctx.noise = prefs.noiseAdaptation ? noiseFactor : 0
        ctx.scene = prefs.scene
        ctx.levelTrimDb = control.trimDb
        ctx.boostScale = control.boostScale
        // "Hold: original" plays the original at the processed loudness, so the comparison is about sound, not level
        if comparing && enabled && !testRunning { ctx.dryGainDb = min(max(control.measuredDiff, -12), 3) }
        let t = Composer.compose(ctx, sampleRate: engine.sampleRate)
        tuning = t
        stats.composes += 1
        var p = t.params
        let same = lastParams.map { old -> Bool in
            var o = old
            return withUnsafeBytes(of: &o) { a in withUnsafeBytes(of: &p) { b in a.elementsEqual(b) } }
        } ?? false
        if !same {
            lastParams = p
            if !demo { engine.setParams(p); stats.pushes += 1 }
        }
        if !demo {
            let base = Composer.headroomBase(volumeDb: engine.volumeDb, kind: s.kind, mode: ctx.mode)
            analyzer.set(target: t.levelTargetDb, headroomCap: Composer.headroomCap(volumeDb: engine.volumeDb, kind: s.kind, mode: ctx.mode),
                         headroomSeed: max(Composer.headroomSeed(kind: s.kind), base), headroomBase: base,
                         content: content, speakerLowHz: Composer.meterLowHz(s), style: style,
                         classify: settings.mode == .auto || s.adaptive, levelByCentre: Composer.levelByCentre(s))
        }
    }

    // MARK: preferences

    func updatePrefs(_ body: (inout Prefs) -> Void) {
        var p = prefs
        body(&p)
        store.update { $0.prefs = p }
        engine.pauseForCalls = p.pauseForCalls
        nowPlaying.genreLookup = p.genreLookup
        NSApp?.setActivationPolicy(p.showInDock ? .regular : .accessory)
        objectWillChange.send()
        scheduleCompose()
    }

    func setNoiseAdaptation(_ on: Bool) {
        if !on {
            updatePrefs { $0.noiseAdaptation = false }
            noise.stop()
            noiseFactor = 0
            micProblem = nil
            return
        }
        guard !demo else { updatePrefs { $0.noiseAdaptation = true }; return }
        MicCapture.requestPermission { [weak self] ok in
            guard let self else { return }
            self.micPermissionDenied = !ok
            if ok {
                self.updatePrefs { $0.noiseAdaptation = true }
                if self.enabled { self.startNoise() }
            } else {
                self.updatePrefs { $0.noiseAdaptation = false }
            }
        }
    }

    private func startNoise() {
        guard MicCapture.permission == .authorized else {
            micPermissionDenied = MicCapture.permission == .denied || MicCapture.permission == .restricted
            if prefs.noiseAdaptation { updatePrefs { $0.noiseAdaptation = false } }
            return
        }
        do {
            try noise.start()
            micProblem = nil
        } catch {
            micProblem = error.localizedDescription
        }
    }

    func setHearing(_ h: HearingProfile?) {
        store.update { $0.hearing = h }
        objectWillChange.send()
        scheduleCompose()
    }

    func setRoom(_ r: RoomCorrection?) { updateSettings { $0.room = r; $0.useRoom = r != nil } }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Log.write("app: launch at login: \(error.localizedDescription)")
            }
            objectWillChange.send()
        }
    }

    // MARK: test signals (hearing test, room calibration)

    /// True when the engine can play test signals right now.
    var canPlayTests: Bool {
        switch engineState {
        case .active, .waiting: return true
        default: return false
        }
    }

    /// Music off, processing off: test tones and sweeps play alone and unprocessed.
    func beginTest() {
        testRunning = true
        engine.withEngine { tb_set_program_mute($0, 1) }
        compose()
    }

    func endTest() {
        var off = tb_tone()
        engine.withEngine { tb_set_tone($0, &off); tb_set_program_mute($0, 0) }
        testRunning = false
        compose()
    }

    func setTone(freq: Double, levelDb: Double, ears: Int32, on: Bool) {
        var t = tb_tone(active: on ? 1 : 0, freqHz: Float(freq), levelDb: Float(levelDb), channelMask: ears, pulsed: 1)
        engine.withEngine { tb_set_tone($0, &t) }
    }

    /// Interleaved stereo; returns how many frames were accepted.
    @discardableResult
    func queueSamples(_ interleaved: [Float]) -> Int {
        engine.withEngine { e in interleaved.withUnsafeBufferPointer { Int(tb_queue_samples(e, $0.baseAddress!, Int32($0.count / 2))) } } ?? 0
    }

    var queuePending: Int { engine.withEngine { Int(tb_queue_pending($0)) } ?? 0 }

    // MARK: status for the UI

    enum Banner: Equatable {
        case welcome, waitingForSound, permissionDenied, call(String), unsupported(String), failed(String), off
    }

    var banner: Banner? {
        if !welcomed { return .welcome }
        if !enabled { return .off }
        switch engineState {
        case .waiting:
            return permission == .denied ? .permissionDenied : .waitingForSound
        case .pausedForCall(let who): return .call(who)
        case .unsupported(let why): return .unsupported(why)
        case .failed(let why): return permission == .denied ? .permissionDenied : .failed(why)
        default: return nil
        }
    }

    func openPrivacySettings() {
        let urls = ["x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                    "x-apple.systempreferences:com.apple.preference.security?Privacy"]
        for s in urls { if let u = URL(string: s), NSWorkspace.shared.open(u) { break } }
    }

    func openMicrophoneSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(u) }
    }

    /// App name for a microphone user. Helper processes ("com.google.Chrome.helper", "com.apple.WebKit.GPU")
    /// are named after the app they belong to.
    func callName(_ bundleOrName: String) -> String {
        if bundleOrName.lowercased().hasPrefix("com.apple.webkit") { return "Safari" }
        var parts = bundleOrName.split(separator: ".").map(String.init)
        while parts.count >= 2 {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: parts.joined(separator: ".")) {
                return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            guard parts.count > 3 else { break }
            parts.removeLast()
        }
        return bundleOrName
    }
}

// MARK: demo states for snapshots

extension AppModel {
    /// Fills the published state by hand; used only with init(demoState:).
    func setDemo(device: OutputDevice, settings: DeviceSettings, engine state: AudioEngine.State, mode: SoundMode, reason: String,
                 content: ContentKind = .music, track: NowPlaying.Track? = nil, permission: AudioCapturePermission.Status = .authorized,
                 isNew: Bool = false, snapshot: Analyzer.Snapshot? = nil, noise: Double = 0, control: Analyzer.Control = .init()) {
        precondition(demo)
        self.device = device
        deviceKey = device.settingsKey
        self.settings = settings
        engineState = state
        self.mode = mode
        modeReason = reason
        self.content = content
        self.track = track
        self.permission = permission
        isNewDevice = isNew
        noiseFactor = noise
        self.control = control
        if let snapshot { meters.snapshot = snapshot }
        compose()
    }
}
