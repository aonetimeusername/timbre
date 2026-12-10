import CoreAudio
import SwiftUI

/// Demo states for `--snapshot`. Each builds its own in-memory model: no tap, no microphone, no state.json.
enum SnapshotScenes {
    static var all: [SnapshotRunner.Scene] {
        [
            .init(name: "panel-laptop", width: 340, height: nil) { AnyView(panel(laptop())) },
            .init(name: "panel-headphones", width: 340, height: nil) { AnyView(panel(headphones())) },
            .init(name: "panel-newspeaker", width: 340, height: nil) { AnyView(panel(newSpeaker())) },
            .init(name: "panel-waiting", width: 340, height: nil) { AnyView(panel(state(.waiting, permission: .unknown))) },
            .init(name: "panel-denied", width: 340, height: nil) { AnyView(panel(state(.waiting, permission: .denied))) },
            .init(name: "panel-call", width: 340, height: nil) { AnyView(panel(state(.pausedForCall("us.zoom.xos")))) },
            .init(name: "panel-off", width: 340, height: nil) { AnyView(panel(off())) },
            .init(name: "panel-first", width: 340, height: nil) { AnyView(panel(first())) },
            .init(name: "welcome", width: 420, height: nil) { AnyView(WelcomeWindowView(model: first())) },
            .init(name: "settings-sound", width: 760, height: 1120) { AnyView(settings(laptop(), .sound)) },
            .init(name: "settings-manual", width: 760, height: 1250) { AnyView(settings(laptop(eq: true), .sound)) },
            .init(name: "panel-manual", width: 340, height: nil) { AnyView(panel(laptop(eq: true))) },
            .init(name: "settings-speaker", width: 760, height: 900) { AnyView(settings(speakerWithRoom(), .sound)) },
            .init(name: "settings-headphones", width: 760, height: 1260) { AnyView(settings(headphones(), .sound)) },
            .init(name: "settings-callmode", width: 760, height: 1260) { AnyView(settings(headphonesInCall(), .sound)) },
            .init(name: "settings-hearing", width: 760, height: 640) { AnyView(settings(headphones(), .hearing)) },
            .init(name: "settings-hearingtest", width: 760, height: 560) { AnyView(hearingTest()) },
            .init(name: "settings-room", width: 760, height: 640) { AnyView(settings(speakerWithRoom(), .room)) },
            .init(name: "settings-smart", width: 760, height: 820) { AnyView(settings(headphones(), .smart)) },
            .init(name: "settings-about", width: 760, height: 560) { AnyView(settings(laptop(), .about)) },
            .init(name: "controls-test", width: 320, height: nil) { AnyView(ControlsTest()) },
            .init(name: "hero", width: 1280, height: 680) { AnyView(HeroView(model: laptop())) },
            .init(name: "dmg-background", width: 600, height: 400) { AnyView(DMGBackgroundView()) },
        ]
    }

    // MARK: building blocks

    private static func panel(_ m: AppModel) -> some View { PanelView(model: m) }
    private static func settings(_ m: AppModel, _ s: SettingsSection) -> some View { SettingsView(model: m, section: .constant(s)) }

    private static let macSpeakers = OutputDevice(demoName: tr("MacBook Pro Speakers", "Динамики MacBook Pro"), uid: "BuiltInSpeakerDevice", transport: kAudioDeviceTransportTypeBuiltIn)
    private static let airpods = OutputDevice(demoName: "AirPods", uid: "AA-BB-CC:output", transport: kAudioDeviceTransportTypeBluetooth)
    private static let jbl = OutputDevice(demoName: tr("Kitchen Speaker", "Колонка на кухне"), uid: "11-22-33:output", transport: kAudioDeviceTransportTypeBluetooth)

    private static func track(_ playing: Bool = true) -> NowPlaying.Track {
        NowPlaying.Track(title: "Night Drive", artist: "Nova Lights", album: "Night Drive", app: "Spotify", genre: "Synthpop", playing: playing)
    }

    /// Plausible live spectrum: pink-ish music in, the same plus the correction out.
    private static func spectrum(_ model: AppModel) -> Analyzer.Snapshot {
        let curve = model.tuning.map { ($0.curveL + $0.curveR) * 0.5 } ?? .flat
        let bands = Analyzer.displayBands
        let input: [Float] = bands.enumerated().map { i, f in
            let base = -24 - 4.2 * log2(f / 60) + (f < 60 ? -6 * log2(60 / f) : 0)
            return Float(base + 3 * sin(Double(i) * 1.3) + 2 * cos(Double(i) * 0.47))
        }
        let output: [Float] = bands.enumerated().map { i, f in input[i] + Float(curve.value(at: f)) + (f < 120 && model.settings.kind == .laptop ? 3 : 0) }
        var snap = Analyzer.Snapshot(spectrumIn: input, spectrumOut: output, inPeak: 0.6, outPeak: 0.8, limiterDb: 0, compDb: -1.5, playing: true)
        if model.device?.isBluetooth ?? false {
            // the link's estimate as the app showed it live in a loud passage (its own log, 256 kbps): the level
            // kept, the change some 38 dB under the bars at 125 Hz, 30 dB at 500 Hz, 22 dB at 2 kHz, 14 dB at 8 kHz
            snap.spectrumLink = output
            snap.spectrumLoss = bands.enumerated().map { i, f in output[i] - 42 + Float(4.0 * log2(max(f, 60) / 60)) + Float(1.5 * sin(Double(i) * 0.9)) }
            snap.linkLossDb = -30
        }
        return snap
    }

    private static func hearingProfile() -> HearingProfile {
        let fs = HearingPlan.freqs.sorted()
        let lossL: [Double: Double] = [4000: 6, 6000: 14, 8000: 18], lossR: [Double: Double] = [4000: 3, 6000: 8, 8000: 12]
        return HearingProfile(date: Date(timeIntervalSince1970: 1_796_000_000), freqs: fs,
                              left: fs.map { -82 + HearingProfile.reference($0) + (lossL[$0] ?? 0) },
                              right: fs.map { -84 + HearingProfile.reference($0) + (lossR[$0] ?? 0) },
                              deviceName: "AirPods")
    }

    private static func room() -> RoomCorrection {
        let rate = 48000.0
        let caps = (0..<3).map { _ in RoomMath.syntheticCapture(rate: rate, noiseOnly: false, rollOffHz: 70) }
        let m = try? RoomMath.measure(captures: caps, noise: RoomMath.syntheticCapture(rate: rate, noiseOnly: true), rate: rate)
        var r = m.map { RoomMath.correction($0) } ?? RoomCorrection(date: Date(), bells: [], tilt: [0, 0, 0, 0, 0], lowLimitHz: 70, measured: .flat, quality: 1)
        r.date = Date(timeIntervalSince1970: 1_796_100_000)
        return r
    }

    private static func baseState() -> StoredState {
        var s = StoredState()
        s.welcomed = true
        s.enabled = true
        return s
    }

    // MARK: scenes

    static func laptop(eq: Bool = false) -> AppModel {
        var st = baseState()
        var set = DeviceSettings.defaults(for: .laptop)
        if eq { set.manual = true; set.manualEQ = [0, 0, 1.5, 0, -1, 0, 0.5, 1, 0, 0] }
        st.devices[macSpeakers.settingsKey] = set
        st.deviceNames[macSpeakers.settingsKey] = macSpeakers.name
        st.devices[airpods.settingsKey] = .defaults(for: .headphones)
        st.deviceNames[airpods.settingsKey] = airpods.name
        let m = AppModel(demoState: st)
        m.setDemo(device: macSpeakers, settings: set, engine: .active, mode: .music, reason: "Spotify", track: track())
        m.meters.snapshot = spectrum(m)
        return m
    }

    /// Headphones while an app uses their microphone: the link runs at 24 kHz and carries nothing above 12 kHz.
    static func headphonesInCall() -> AppModel {
        let m = headphones()
        var snap = m.meters.snapshot
        snap.rate = 24000
        for (i, f) in Analyzer.displayBands.enumerated() where f > 12000 { snap.spectrumIn[i] = -90; snap.spectrumOut[i] = -90 }
        snap.spectrumLink = []; snap.spectrumLoss = []; snap.linkLossDb = 0
        m.meters.snapshot = snap
        return m
    }

    static func headphones() -> AppModel {
        var st = baseState()
        st.hearing = hearingProfile()
        let set = DeviceSettings.defaults(for: .headphones)
        st.devices[airpods.settingsKey] = set
        st.deviceNames[airpods.settingsKey] = airpods.name
        st.artistMacros["nova lights|headphones"] = Macros(bass: 0.4, clarity: 0.1, space: 0.5, energy: 0.2)
        st.prefs.noiseAdaptation = true
        let m = AppModel(demoState: st)
        m.setDemo(device: airpods, settings: set, engine: .active, mode: .music, reason: "Spotify", track: track(),
                  noise: 0.35, control: Analyzer.Control(trimDb: 0, boostScale: 1, adaptive: Curve.bell(2500, octaves: 1.5, 1.2) + Curve.bell(90, octaves: 1, -1), measuredDiff: 1))
        m.meters.snapshot = spectrum(m)
        return m
    }

    static func newSpeaker() -> AppModel {
        let m = AppModel(demoState: baseState())
        m.setDemo(device: jbl, settings: .defaults(for: .speaker), engine: .active, mode: .movie, reason: "IINA", content: .cinema, isNew: true)
        m.meters.snapshot = spectrum(m)
        return m
    }

    static func speakerWithRoom() -> AppModel {
        var st = baseState()
        var set = DeviceSettings.defaults(for: .speaker)
        set.size = .small
        set.room = room()
        st.devices[jbl.settingsKey] = set
        st.deviceNames[jbl.settingsKey] = jbl.name
        st.devices[macSpeakers.settingsKey] = .defaults(for: .laptop)
        st.deviceNames[macSpeakers.settingsKey] = macSpeakers.name
        let m = AppModel(demoState: st)
        m.setDemo(device: jbl, settings: set, engine: .active, mode: .music, reason: "Spotify", track: track())
        return m
    }

    static func state(_ s: AudioEngine.State, permission: AudioCapturePermission.Status = .authorized) -> AppModel {
        let m = AppModel(demoState: baseState())
        m.setDemo(device: macSpeakers, settings: .defaults(for: .laptop), engine: s, mode: .music, reason: "", permission: permission)
        return m
    }

    static func off() -> AppModel {
        var st = baseState()
        st.enabled = false
        let m = AppModel(demoState: st)
        m.setDemo(device: macSpeakers, settings: .defaults(for: .laptop), engine: .off, mode: .music, reason: "")
        return m
    }

    static func first() -> AppModel {
        var st = StoredState()
        st.welcomed = false
        let m = AppModel(demoState: st)
        m.setDemo(device: macSpeakers, settings: .defaults(for: .laptop), engine: .off, mode: .music, reason: "")
        return m
    }

    static func hearingTest() -> some View {
        let m = headphones()
        let r = HearingTestRunner(model: m)
        r.demoRunning(step: 10, pressed: true)
        return SettingsViewWithHearing(model: m, runner: r)
    }
}

/// The settings window showing a hearing test in progress (snapshot only).
private struct SettingsViewWithHearing: View {
    let model: AppModel
    let runner: HearingTestRunner
    var body: some View {
        HStack(spacing: 0) {
            Color.secondary.opacity(0.06).frame(width: 190)
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                Text(SettingsSection.hearing.title).font(.system(size: 20, weight: .bold))
                HearingSettings(model: model, runner: runner)
                Spacer()
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ControlsTest: View {
    @State var v = 0.4
    @State var on = true
    @State var pick = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Timbre controls test").font(.headline)
            Slider(value: $v)
            Toggle("Toggle", isOn: $on)
            Picker("Picker", selection: $pick) { Text("One").tag(0); Text("Two").tag(1) }.pickerStyle(.segmented)
            Button("Button") {}
        }
        .padding()
    }
}
