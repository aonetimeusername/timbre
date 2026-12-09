import Foundation

/// Everything the composer needs to decide the sound right now.
struct TuningContext {
    var enabled = true
    var settings: DeviceSettings
    var mode: SoundMode = .music            // already resolved (never .auto)
    var hearing: HearingProfile?
    var adaptive: Curve = .flat             // tonal balance suggestion from the analyzer
    var volumeDb: Double?                   // device volume, dB below full scale (<= 0), nil if unknown
    var noise: Double = 0                   // 0...1 ambient noise factor from the microphone
    var levelTrimDb: Double = 0             // auto level controller output
    var boostScale: Double = 1              // 0...1, fades the enhancement when the music has no headroom left
    var dryGainDb: Double = 0               // while bypassed for "Hold: original": play the original at this level
    var scene = true                        // the listener's switch for the headphone scene
}

/// A resolved tuning: the C parameters plus what the UI shows about it.
struct Tuning {
    var params: tb_params
    var curveL: Curve
    var curveR: Curve
    var levelTargetDb: Double               // processed minus original loudness the auto level aims for
    var loudnessCompDb: Double              // bass lift from the volume-dependent loudness compensation
    var badges: [String]
    var dose = 1.0                          // how much of Timbre's own sound plays (see Composer.dose)
}

enum Composer {
    /// Volume at or above this needs no loudness compensation (dB below full scale).
    static let referenceVolumeDb = -16.0

    /// Loudness comparisons ("is it louder?") are made as heard on this device: small speakers ignore deep bass.
    static func meterLowHz(_ s: DeviceSettings) -> Double {
        s.kind == .laptop || s.kind == .speaker ? lowLimit(s) : 0
    }

    /// How much quieter than its level target the processed sound may play to make room for the enhancement:
    /// up to 4 dB while the device volume is at least 6 dB below full (the listener has room to turn up), none
    /// near full volume or when the volume is unknown. Headphones always get 2 dB: at any volume they have plenty
    /// of level, and without it a loud master fades their whole enhancement away.
    static func headroomCap(volumeDb: Double?, kind: DeviceKind? = nil) -> Double {
        let floor = kind == .headphones ? 2.0 : 0
        guard let v = volumeDb else { return floor }
        return max(min(max(-6 - v, 0), 4), floor)
    }

    /// The room a fresh auto level starts with (dB) on a device it knows nothing about: headphones always have 2 dB
    /// (above). A known device starts from its own last trim and room instead (AppModel.levelMemory): the first
    /// seconds of a loud master limit while the trim is still wrong, not for lack of room.
    static func headroomSeed(kind: DeviceKind) -> Double { kind == .headphones ? 2 : 0 }

    /// Headphone width from the space knob: opens fast up to the default (0.3 → 1.6), then a little more (1 → 1.8).
    static func headphoneWidth(space: Double) -> Double {
        let sp = min(max(space, 0), 1)
        return sp <= 0.3 ? 1 + 2 * sp : 1.6 + 0.2 * (sp - 0.3) / 0.7
    }

    /// Widener geometry for the built-in speakers (see MacModel); --set spreadus / spreadg override for listening tests.
    static var spreadDelayUs = MacModel.crosstalkDelayUs
    static var spreadGain = 0.5

    /// Built-in speaker class of this Mac; tests set it explicitly.
    static var laptopSpeakers = MacModel.laptopSpeakers

    /// Upper-bass boosts on small speakers never add up past this (bass knob, loudness, track balance together):
    /// the drivers run out of travel there and the bass turns to mud.
    static let smallSpeakerBassCapDb = 4.0

    /// How much of Timbre's own sound plays, as a multiple of the preset. Chosen here, not by the listener: as much
    /// as was shown not to break anything. Headphones playing music get 1.5: at 1 the result was hard to tell from
    /// the original on earbuds, and at 1.5 fourteen tracks of several genres kept the limiter, the level and each ear
    /// within bounds (measured with tools/survey.py). Everything else stays at 1 until it is measured the same
    /// way; hand tuning is the listener's own amount. The auto level still fades all of it when a master has no
    /// headroom, and per-track corrections are never multiplied (see compose).
    ///
    /// The part above 1 is paid for by playing quieter and raising the device volume (headroomCap), so it comes in
    /// with the room the volume leaves: none at -8 dB and louder (or an unknown volume), all of it from -10 dB down.
    /// Without that room a loud master gave the whole dose back and ended with less than 1 (at -6 dB: x0.12 of the
    /// preset instead of x0.68, limiter busy).
    static func dose(kind: DeviceKind, mode: SoundMode, manual: Bool, volumeDb: Double?) -> Double {
        guard kind == .headphones, mode == .music || mode == .auto, !manual else { return 1 }
        let room = min(max((headroomCap(volumeDb: volumeDb, kind: kind) - 2) / 2, 0), 1)
        return 1 + 0.5 * room
    }

    /// Bench only (render --strength): a fixed dose instead of the chosen one.
    static var doseOverride: Double?

    static func lowLimit(_ s: DeviceSettings) -> Double {
        switch s.kind {
        case .laptop: return laptopSpeakers == .large ? 75 : 100
        case .speaker: return (s.useRoom ? s.room?.lowLimitHz : nil) ?? s.size.lowLimitHz
        case .headphones: return 20
        case .external: return 40
        }
    }

    static func compose(_ ctx: TuningContext, sampleRate fs: Double) -> Tuning {
        let s = ctx.settings
        let m = s.macros.clamped()
        let kind = s.kind
        let pure = ctx.mode == .pure
        let low = lowLimit(s)
        var badges: [String] = []

        var curve = Curve.flat
        var hpf = 0.0, vb = 0.0, vbHz = 100.0, ex = 0.0, exHz = 4500.0
        var width = 1.0, spatial = 0.0, amb = 0.0, comp = 0.0, spread = 0.0
        var levelTarget = kind == .headphones ? 0 : 0.5    // headphones have level to spare: no extra loudness
        var ceiling = -0.2          // the output stays float to the device: no need to give away more
        // Parts that never fade with the headroom (only with the dose): they cost no peaks worth
        // fading, and without them a loud master on headphones sounds exactly like the original.
        var fixedCurve = Curve.flat
        var fixedWidth = 0.0        // added to the width
        var scene = 0.0             // headphones: reflections and side-to-110° speakers (direct sound unfiltered)

        // 1. The device itself
        switch kind {
        case .laptop where laptopSpeakers == .large:
            // real woofers: their own bass stays untouched, harmonics only suggest the deepest notes
            vbHz = low
        case .laptop:
            hpf = 60; vbHz = low; vb = 0.25; ex = 0.05
            curve += Curve.bell(170, octaves: 1.2, 0.8) + Curve.bell(430, octaves: 1.3, -0.8)
        case .speaker:
            // harmonics only of what the box cannot play (the generator's band starts at vbHz). The box protects its
            // own drivers: our high-pass only where a room measurement found its real limit. A steep one on a
            // guessed limit cut real bass and raised the peaks of loud masters (limiter busy on every 808).
            let measured = s.useRoom && s.room?.lowLimitHz != nil
            hpf = measured ? low * 0.6 : 0
            // without our high-pass the box keeps its real bass, so fewer harmonics on top (else the bass doubles)
            vbHz = min(max(low, 40), 200); vb = measured ? 0.35 : 0.15; ceiling = -1.5
        case .headphones:
            // Weight where earbuds can deliver it (kick and 808 body around 120 Hz; open-fit ones lose the deep sub
            // anyway, a sub shelf would only keep the limiter busy). It costs peaks, so it fades with the headroom.
            // A touch less low-mid boom and more air never fade: they cost nothing and keep it open.
            curve += Curve.bell(120, octaves: 1.4, 2.5)
            fixedCurve += Curve.bell(300, octaves: 1.2, -0.5) + Curve.highShelf(10000, 2.0)
        case .external:
            vbHz = 70
        }

        // 2. The four knobs
        if kind == .laptop || kind == .speaker {
            curve += Curve.lowShelf(low * 1.6, 3.0 * m.bass).noBoostBelow(low * 0.9)
            vb += (kind == .laptop && laptopSpeakers == .large ? 0.25 : 0.45) * m.bass
        } else {
            curve += Curve.lowShelf(120, 6.0 * m.bass) + Curve.bell(55, octaves: 1.0, 1.5 * m.bass)
            if kind == .external { vb += 0.15 * max(0, m.bass) }
        }
        curve += Curve.bell(3200, octaves: 1.6, 3.2 * m.clarity) + Curve.highShelf(9500, 2.0 * m.clarity)
        if m.clarity > 0 { curve += Curve.bell(320, octaves: 1.0, -1.2 * m.clarity) }
        ex += 0.5 * max(0, m.clarity - 0.3)        // generated "air" only when asked for: the shelf above is clean
        switch kind {
        case .laptop:
            // two speakers a hand apart: the widener (crosstalk cancellation on the side signal) does most of it
            width = 1 + 0.3 * m.space; spread = m.space
            amb = 0.2 * max(0, m.space - 0.5)              // reverb on speakers mostly smears
        case .headphones:
            // Space = a wider image (side signal above ~150 Hz), no crossfeed: crossfeed pulls the sound together,
            // the opposite of what "more space" means to listeners. Room reverb only near the top of the knob.
            fixedWidth = headphoneWidth(space: m.space) - 1
            // and the scene: the wide parts out of the head, what is played never filtered (full from the default 0.3)
            scene = ctx.scene ? min(m.space / 0.3, 1) : 0
            amb = 0.3 * max(0, m.space - 0.6) / 0.4
        case .speaker: width = 1                            // usually one box: widening and reverb only smear it
        case .external: width = 1 + 0.45 * m.space; amb = 0.12 * m.space
        }
        // mastered music is already compressed: in music the knob adds level and edge, compression only near the top
        let musical = ctx.mode == .music || ctx.mode == .auto
        comp += musical ? max(0, m.energy - 0.5) : 0.5 * m.energy
        levelTarget += 2.5 * m.energy
        curve += Curve.lowShelf(90, 1.0 * m.energy).noBoostBelow(low) + Curve.highShelf(10000, 1.0 * m.energy)

        // 3. The mode
        switch ctx.mode {
        case .auto, .music:
            break
        case .movie:
            curve += Curve.bell(2000, octaves: 1.5, 2.0)
            width += 0.15; comp += 0.15; amb += 0.05
            if kind != .headphones { vb += 0.1 }          // earbuds play the real bass: harmonics only blur it
            if spread > 0 { spread = min(1, spread + 0.2) }
        case .voice:
            hpf = max(hpf, 90)
            curve += Curve.bell(3000, octaves: 1.5, 3.0) + Curve.bell(200, octaves: 1.0, -2.0)
            vb = 0; width = min(width, 1.0); fixedWidth = 0; scene = 0; spatial *= 0.5; amb = 0; comp += 0.3; ex *= 0.5; spread = 0
        case .game:
            curve += Curve.bell(3500, octaves: 1.3, 3.0) + Curve.lowShelf(120, -1.5)
            width += 0.25; comp += 0.3
            if spread > 0 { spread = min(1, spread + 0.2) }
            if kind == .headphones { spatial = max(spatial, 0.6); fixedWidth = 0; scene = 0 }
        case .night:
            comp = max(comp, 0.8)
            curve += Curve.lowShelf(120, -2.0) + Curve.bell(2500, octaves: 1.5, 1.5)
            vb *= 0.5; levelTarget = -1; amb = 0
        case .pure:
            curve = .flat
            hpf = 0; vb = 0; ex = 0; width = 1; spatial = 0; amb = 0; comp = 0; levelTarget = 0; spread = 0
            fixedCurve = .flat; fixedWidth = 0; scene = 0
            ceiling = 0             // untouched music must never meet the limiter
        }

        // 4. Live adaptation (part of the enhancement, scaled by the headroom budget below)
        let dose = pure ? 1 : max(doseOverride ?? Self.dose(kind: kind, mode: ctx.mode, manual: s.manual, volumeDb: ctx.volumeDb), 0)
        // Above 1 the corrections (track balance, loudness, noise) are kept out of the dose and added after it.
        let apart = dose > 1
        var loudDb = 0.0
        var tuned = Curve.flat, corrections = Curve.flat
        if !pure {
            if s.manual { curve += ManualEQ.curve(s.manualEQ) }
            if s.adaptive {
                var a = ctx.adaptive.noBoostBelow(low)
                // earbuds lose the low end anyway: a bass-heavy master is not thinned further there
                if kind == .headphones { a = Curve(db: zip(a.db, Grid.freqs).map { $1 < 150 ? max($0, 0) : $0 }) }
                if apart { tuned = a } else { curve += a }
                if a.db.contains(where: { abs($0) > 0.3 }) { badges.append(tr("Tuned to track", "Под трек")) }
            }
            if s.loudnessComp, let vol = ctx.volumeDb {
                let dl = min(max(referenceVolumeDb - vol, 0), 30)
                if dl > 0.5 {
                    loudDb = min(0.35 * dl, kind == .laptop || kind == .speaker ? 4 : 7)
                    let lc = Curve.lowShelf(150, loudDb, octaves: 2.0).noBoostBelow(low * 0.9)
                        + Curve.highShelf(9000, min(0.1 * dl, 2.5))
                    if apart { corrections += lc } else { curve += lc }
                    if kind == .laptop || kind == .speaker { vb += (kind == .laptop && laptopSpeakers == .large ? 0.005 : 0.012) * dl }
                    badges.append(tr("Loudness +\(Int(loudDb.rounded())) dB", "Тонкомпенсация +\(Int(loudDb.rounded())) дБ"))
                }
            }
            if ctx.noise > 0.02 {
                let n = min(ctx.noise, 1)
                let nc = Curve.bell(2500, octaves: 2.0, 3 * n)
                if apart { corrections += nc } else { curve += nc }
                comp += 0.4 * n; levelTarget += 3 * n
                badges.append(tr("Noise", "Шум вокруг"))
            }
        }
        if kind == .laptop || kind == .speaker {
            // what the box cannot play is never boosted: it would only trip its own limiter
            curve = curve.noBoostBelow(low * 0.9).capBoost(smallSpeakerBassCapDb, below: 300)
        }
        // Loud masters have no headroom: rather than limit the enhancement, the auto level fades all of it toward
        // the original (at 0 the music passes as it came; personal corrections below stay). The dose scales the
        // same things.
        let room = min(max(ctx.boostScale, 0), 1)
        let scale = room * dose
        if abs(scale - 1) > 0.001 {
            curve = curve * scale
            vb *= scale
            ex *= scale
            amb *= scale
            spatial *= scale                                 // the crossfeed follows the dose like the rest
            comp *= scale
            width = 1 + (width - 1) * scale                  // a wider image raises the peaks of each channel
            spread *= scale
            levelTarget *= scale
            if scale > 1, kind == .laptop || kind == .speaker {
                curve = curve.noBoostBelow(low * 0.9).capBoost(smallSpeakerBassCapDb, below: 300)
            }
        }
        if fixedCurve != .flat || fixedWidth != 0 {
            curve += fixedCurve * dose
            width += fixedWidth * dose
        }
        if apart {
            // The track balance fades with the headroom but is never multiplied by the dose, and it may cut but not
            // lift the bass or the treble past the peak Timbre's own sound already reaches there (at 1.5 it took an
            // old jazz record to +6 dB at 125 Hz and 16 kHz). Loudness and noise corrections follow the headroom only.
            func peak(_ r: ClosedRange<Double>) -> Double {
                max(zip(Grid.freqs, curve.db).filter { r.contains($0.0) }.map { $0.1 }.max() ?? 0, 0)
            }
            let bassPeak = peak(0...250), treblePeak = peak(3000...30000)
            curve += tuned * room
            curve = Curve(db: zip(curve.db, Grid.freqs).map { v, f in
                f <= 250 ? min(v, bassPeak) : f >= 3000 ? min(v, treblePeak) : v })
            curve += corrections * room
            if kind == .laptop || kind == .speaker {
                curve = curve.noBoostBelow(low * 0.9).capBoost(smallSpeakerBassCapDb, below: 300)
            }
        }
        scene = min(scene * dose, 1)                     // 1 is the whole scene as designed
        if scene > 0.05 && !pure && tb_scene_available(fs) != 0 { badges.append(tr("Scene", "Сцена")) }   // 44.1/48 kHz only
        if vb > 0.05 && !pure { badges.insert(tr("Deep bass", "Глубокий бас"), at: 0) }
        if spread > 0.05 && !pure { badges.append(tr("Wide stage", "Объём")) }
        if ctx.boostScale < 0.7 && !pure { badges.append(tr("No headroom: lighter touch", "Нет запаса: мягче")) }

        // 5. Personal corrections (never scaled down)
        var bells: [Bell] = []
        if s.useRoom, let room = s.room {
            bells = room.bells
            curve += room.tiltCurve
            badges.append(tr("Room", "Комната"))
        }
        var curveL = curve, curveR = curve
        if kind == .headphones, s.useHearing, let hearing = ctx.hearing {
            let c = hearing.compensation()
            curveL += c.left
            curveR += c.right
            badges.append(tr("Hearing", "Слух"))
        }

        // 6. Into the C parameters
        var p = tb_params()
        tb_params_default(&p)
        p.enabled = ctx.enabled ? 1 : 0
        let boost = max(curveL.maxBoost, curveR.maxBoost) + 2.0 * min(max(vb, 0), 1)
        let pre = -min(9, max(0, boost)) * 0.5
        p.preGainDb = Float(pre)
        p.outGainDb = Float(-pre + ctx.levelTrimDb)
        p.ceilingDb = Float(ceiling)
        p.hpfHz = Float(hpf)
        p.vbassAmount = Float(min(max(vb, 0), 1))
        p.vbassHz = Float(vbHz)
        p.exciterAmount = Float(min(max(ex, 0), 1))
        p.exciterHz = Float(exHz)
        p.stereoMode = kind == .headphones ? Int32(TB_STEREO_HEADPHONES.rawValue) : Int32(TB_STEREO_SPEAKERS.rawValue)
        p.width = Float(min(max(width, 0), 1.8))
        p.spatialAmount = Float(min(max(spatial, 0), 1))
        p.ambience = Float(min(max(amb, 0), 1))
        p.compAmount = Float(min(max(comp, 0), 1))
        p.balance = 0
        p.dryGainDb = ctx.enabled ? 0 : Float(min(max(ctx.dryGainDb, -12), 3))
        p.spreadAmount = Float(min(max(spread, 0), 1))
        p.spreadDelayUs = Float(spreadDelayUs)
        p.spreadGain = Float(spreadGain)
        p.sceneAmount = Float(min(max(scene, 0), 1))

        let gl = EQBank.fit(curveL, sampleRate: fs)
        let gr = curveL == curveR ? gl : EQBank.fit(curveR, sampleRate: fs)
        var bands: [(hz: Double, q: Double, l: Double, r: Double)] = []
        for (j, c) in EQBank.centers.enumerated() { bands.append((c, EQBank.q, gl[j], gr[j])) }
        for b in bells.prefix(Int(TB_MAX_BANDS) - EQBank.centers.count) { bands.append((b.hz, b.q, b.db, b.db)) }
        setBands(&p, bands)

        let bellCurve = EQBank.response(bells: bells, sampleRate: fs)
        return Tuning(params: p, curveL: curveL + bellCurve, curveR: curveR + bellCurve,
                      levelTargetDb: levelTarget, loudnessCompDb: loudDb, badges: badges, dose: dose)
    }

    static func setBands(_ p: inout tb_params, _ bands: [(hz: Double, q: Double, l: Double, r: Double)]) {
        let n = min(bands.count, Int(TB_MAX_BANDS))
        p.bandCount = Int32(n)
        withUnsafeMutableBytes(of: &p.bandHz) { raw in
            let f = raw.bindMemory(to: Float.self)
            for i in 0..<n { f[i] = Float(bands[i].hz) }
        }
        withUnsafeMutableBytes(of: &p.bandQ) { raw in
            let f = raw.bindMemory(to: Float.self)
            for i in 0..<n { f[i] = Float(bands[i].q) }
        }
        withUnsafeMutableBytes(of: &p.bandGainL) { raw in
            let f = raw.bindMemory(to: Float.self)
            for i in 0..<n { f[i] = Float(bands[i].l) }
        }
        withUnsafeMutableBytes(of: &p.bandGainR) { raw in
            let f = raw.bindMemory(to: Float.self)
            for i in 0..<n { f[i] = Float(bands[i].r) }
        }
    }
}
