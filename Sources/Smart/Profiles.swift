import Foundation

/// What the sound comes out of. Decides which tricks help and which hurt.
enum DeviceKind: String, Codable, CaseIterable, Identifiable {
    case laptop       // the Mac's own speakers
    case headphones   // any headphones / earbuds
    case speaker      // Bluetooth / AirPlay speaker
    case external     // wired monitors, TV, USB DAC

    var id: String { rawValue }
    var title: String {
        switch self {
        case .laptop: return tr("Mac speakers", "Динамики Mac")
        case .headphones: return tr("Headphones", "Наушники")
        case .speaker: return tr("Wireless speaker", "Беспроводная колонка")
        case .external: return tr("Wired speakers / TV", "Проводные колонки / ТВ")
        }
    }
    var symbol: String {
        switch self {
        case .laptop: return "laptopcomputer"
        case .headphones: return "headphones"
        case .speaker: return "hifispeaker.fill"
        case .external: return "tv.and.hifispeaker.fill"
        }
    }
}

/// How big a wireless speaker is: where its bass ends and where harmonics have to take over.
enum SpeakerSize: String, Codable, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String {
        switch self {
        case .small: return tr("Small", "Маленькая")
        case .medium: return tr("Medium", "Средняя")
        case .large: return tr("Large", "Большая")
        }
    }
    /// Approximate lowest frequency it plays cleanly.
    var lowLimitHz: Double {
        switch self {
        case .small: return 120
        case .medium: return 80
        case .large: return 50
        }
    }
}

enum SoundMode: String, Codable, CaseIterable, Identifiable {
    case auto, music, movie, voice, game, night, pure
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return tr("Auto", "Авто")
        case .music: return tr("Music", "Музыка")
        case .movie: return tr("Movies", "Кино")
        case .voice: return tr("Voice", "Голос")
        case .game: return tr("Games", "Игры")
        case .night: return tr("Night", "Ночь")
        case .pure: return tr("Pure", "Чистый")
        }
    }
    var symbol: String {
        switch self {
        case .auto: return "sparkles"
        case .music: return "music.note"
        case .movie: return "film"
        case .voice: return "person.wave.2"
        case .game: return "gamecontroller"
        case .night: return "moon"
        case .pure: return "waveform.path"
        }
    }
    var hint: String {
        switch self {
        case .auto: return tr("Listens to what is playing and picks the mode itself",
                              "Слушает, что играет, и сам выбирает режим")
        case .music: return tr("Full, rich, wide", "Плотно, сочно, широко")
        case .movie: return tr("Clear dialogue, big effects", "Чёткие диалоги, крупные эффекты")
        case .voice: return tr("Podcasts, calls, talking videos", "Подкасты, созвоны, разговорные видео")
        case .game: return tr("Footsteps and positions", "Шаги и направление")
        case .night: return tr("Quiet parts up, loud parts down", "Тихое громче, громкое тише")
        case .pure: return tr("Only your hearing and room corrections", "Только поправки под слух и комнату")
        }
    }
}

/// What the playing content is, as the classifier and the app list see it.
enum ContentKind: String, Codable {
    case music, speech, cinema, game, unknown
    var mode: SoundMode {
        switch self {
        case .music, .unknown: return .music
        case .speech: return .voice
        case .cinema: return .movie
        case .game: return .game
        }
    }
    var title: String {
        switch self {
        case .music: return tr("music", "музыка")
        case .speech: return tr("speech", "речь")
        case .cinema: return tr("film", "кино")
        case .game: return tr("game", "игра")
        case .unknown: return tr("silence", "тишина")
        }
    }
}

/// The four big knobs a person actually touches.
struct Macros: Codable, Equatable {
    var bass = 0.0      // -1 ... 1
    var clarity = 0.0   // -1 ... 1
    var space = 0.3     // 0 ... 1
    var energy = 0.25   // 0 ... 1

    static func + (a: Macros, b: Macros) -> Macros {
        Macros(bass: a.bass + b.bass, clarity: a.clarity + b.clarity, space: a.space + b.space, energy: a.energy + b.energy)
    }
    func clamped() -> Macros {
        Macros(bass: min(max(bass, -1), 1), clarity: min(max(clarity, -1), 1),
               space: min(max(space, 0), 1), energy: min(max(energy, 0), 1))
    }
}

/// Ten-band manual equalizer (on top of everything else).
enum ManualEQ {
    static let freqs: [Double] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static var labels: [String] { ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"] }

    static func curve(_ gains: [Double]) -> Curve {
        var c = Curve.flat
        for (i, g) in gains.enumerated() where i < freqs.count && g != 0 {
            c += Curve.bell(freqs[i], octaves: 1.1, g)
        }
        return c
    }
}

/// What the room calibration found for one output (stored per device).
struct RoomCorrection: Codable, Equatable {
    var date: Date
    var bells: [Bell]             // narrow cuts below ~400 Hz (room modes)
    var tilt: [Double]            // broad correction control points, dB at tiltFreqs
    var lowLimitHz: Double        // where the speaker's bass ends (-10 dB)
    var measured: Curve           // smoothed response, dB relative to the 300 Hz – 3 kHz average
    var quality: Double           // 0...1, how consistent the sweeps were

    static let tiltFreqs: [Double] = [500, 1000, 2000, 4000, 8000]
    var tiltCurve: Curve { Curve.points(zip(Self.tiltFreqs, tilt).map { ($0, $1) }).smoothed(6) }
}

/// Hearing thresholds per ear (dBFS at the test volume) and the derived compensation.
struct HearingProfile: Codable, Equatable {
    var date: Date
    var freqs: [Double]
    var left: [Double]            // threshold, dBFS (lower = better hearing)
    var right: [Double]
    var deviceName: String
    var strength = 1.0            // 0...1 how much of the compensation is applied

    /// Free-field hearing threshold (ISO 389-7), relative to 1 kHz. Normal ears give ~0 after subtracting this.
    static func reference(_ f: Double) -> Double {
        let table: [(Double, Double)] = [(125, 19.7), (250, 9.0), (500, 2.0), (1000, 0), (1500, -0.9), (2000, -3.7),
                                         (3000, -8.2), (4000, -7.8), (6000, 1.9), (8000, 10.2), (10000, 11.5),
                                         (12500, 9.9), (16000, 30.0)]
        if f <= table.first!.0 { return table.first!.1 }
        if f >= table.last!.0 { return table.last!.1 }
        for k in 1..<table.count where f <= table[k].0 {
            let (f0, d0) = table[k - 1], (f1, d1) = table[k]
            let t = (log2(f) - log2(f0)) / (log2(f1) - log2(f0))
            return d0 + (d1 - d0) * t
        }
        return 0
    }

    /// Hearing loss relative to a normal ear, dB (positive = hears worse), per ear, normalised so that the
    /// better ear's 1–2 kHz average is 0. Keeps the left/right difference.
    func relativeLoss() -> (left: [Double], right: [Double]) {
        func corrected(_ t: [Double]) -> [Double] { zip(freqs, t).map { $1 - Self.reference($0) } }
        let l = corrected(left), r = corrected(right)
        func midAvg(_ v: [Double]) -> Double {
            let mids = zip(freqs, v).filter { $0.0 >= 1000 && $0.0 <= 2000 }.map { $0.1 }
            return mids.isEmpty ? 0 : mids.reduce(0, +) / Double(mids.count)
        }
        let base = min(midAvg(l), midAvg(r))
        return (l.map { $0 - base }, r.map { $0 - base })
    }

    /// Half-gain rule, capped at +9 dB, barely touching the bass (room noise masks it anyway).
    func compensation() -> (left: Curve, right: Curve) {
        let loss = relativeLoss()
        func curve(_ v: [Double]) -> Curve {
            let pts: [(Double, Double)] = zip(freqs, v).map { f, d in
                let lowWeight = f < 500 ? 0.3 : 1.0
                let g = d > 0 ? 0.5 * d : 0.15 * d
                return (f, min(max(g * lowWeight * strength, -3), 9))
            }
            return Curve.points(pts).smoothed(3)
        }
        return (curve(loss.left), curve(loss.right))
    }
}

/// How headphones sit on the listener. The sound for earbuds assumes a leaky fit and small drivers; closed over-ear
/// ones play the whole bass themselves (see Composer.OverEar).
enum HeadphoneFit: String, Codable, CaseIterable, Identifiable {
    case inEar, overEar

    var id: String { rawValue }
    var title: String { self == .inEar ? tr("Earbuds", "Вкладыши") : tr("Over-ear", "Накладные") }
}

/// Everything remembered about one output device.
struct DeviceSettings: Codable, Equatable {
    var kind: DeviceKind
    /// Headphones only: earbuds unless the name says otherwise or the listener does (Settings → Sound).
    var fit: HeadphoneFit = .inEar
    var size: SpeakerSize = .medium
    var mode: SoundMode = .auto
    var macros = Macros()
    var manualEQ: [Double] = [Double](repeating: 0, count: ManualEQ.freqs.count)
    var room: RoomCorrection?
    var useRoom = true
    var useHearing = true
    var loudnessComp = true
    var adaptive = true
    /// The four knobs and the equalizer set by hand (Settings → Sound). Off: the preset for the kind of output, and
    /// the automatic layers (mode, track balance, loudness, noise) do the rest.
    var manual = false
    /// The listener's own width (Settings → Sound → Space) while `manual` is off; nil uses the preset's.
    var spaceChoice: Double?
    /// The manual knobs were filled once; later switches keep what the listener set.
    var manualSeeded = false

    static func defaults(for kind: DeviceKind) -> DeviceSettings {
        var s = DeviceSettings(kind: kind)
        s.macros = preset(for: kind)
        return s
    }

    /// The knobs in effect. Automatic: the preset, with the listener's width if chosen. Manual: the artist's own
    /// knobs if saved, else the device's.
    func effectiveMacros(artist: Macros? = nil) -> Macros {
        guard manual else {
            var m = Self.preset(for: kind)
            if let s = spaceChoice { m.space = s }
            return m
        }
        return artist ?? macros
    }

    /// Manual tuning on for the first time starts from what plays now, so the sound doesn't jump; after that the
    /// listener's own knobs are kept through any number of switches.
    mutating func setManual(_ on: Bool) {
        if on && !manual && !manualSeeded {
            macros = effectiveMacros()
            manualSeeded = true
        }
        manual = on
    }

    /// The knob positions used while `manual` is off.
    static func preset(for kind: DeviceKind) -> Macros {
        switch kind {
        case .laptop where Composer.laptopSpeakers == .large: return Macros(bass: 0.3, clarity: 0.25, space: 0.8, energy: 0.25)
        case .laptop: return Macros(bass: 0.4, clarity: 0.25, space: 0.7, energy: 0.25)
        case .headphones: return Macros(bass: 0.15, clarity: 0.1, space: 0.3, energy: 0.15)
        case .speaker: return Macros(bass: 0.3, clarity: 0.2, space: 0.2, energy: 0.3)
        case .external: return Macros(bass: 0.1, clarity: 0.1, space: 0.25, energy: 0.15)
        }
    }
}

// Tolerant decoding (kept in this file: the synthesized CodingKeys are only visible here).
extension DeviceSettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decodeIfPresent(DeviceKind.self, forKey: .kind) ?? .external
        self = DeviceSettings.defaults(for: kind)
        size = try c.decodeIfPresent(SpeakerSize.self, forKey: .size) ?? size
        mode = try c.decodeIfPresent(SoundMode.self, forKey: .mode) ?? mode
        macros = try c.decodeIfPresent(Macros.self, forKey: .macros) ?? macros
        manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
        spaceChoice = try c.decodeIfPresent(Double.self, forKey: .spaceChoice).map { min(max($0, 0), 1) }
        manualSeeded = try c.decodeIfPresent(Bool.self, forKey: .manualSeeded) ?? false
        manualEQ = try c.decodeIfPresent([Double].self, forKey: .manualEQ) ?? manualEQ
        if manualEQ.count != ManualEQ.freqs.count { manualEQ = [Double](repeating: 0, count: ManualEQ.freqs.count) }
        room = try? c.decodeIfPresent(RoomCorrection.self, forKey: .room)
        useRoom = try c.decodeIfPresent(Bool.self, forKey: .useRoom) ?? useRoom
        useHearing = try c.decodeIfPresent(Bool.self, forKey: .useHearing) ?? useHearing
        loudnessComp = try c.decodeIfPresent(Bool.self, forKey: .loudnessComp) ?? loudnessComp
        adaptive = try c.decodeIfPresent(Bool.self, forKey: .adaptive) ?? adaptive
        fit = (try? c.decodeIfPresent(HeadphoneFit.self, forKey: .fit)) ?? .inEar
    }
}
