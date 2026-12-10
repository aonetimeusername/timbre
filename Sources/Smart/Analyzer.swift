import AVFoundation
import Foundation
import SoundAnalysis

/// Apple's on-device sound classifier (303 classes) reduced to what matters here: music, speech or film.
final class ContentClassifier: NSObject, SNResultsObserving {
    private var analyzer: SNAudioStreamAnalyzer?
    private var format: AVAudioFormat?
    private var position: AVAudioFramePosition = 0
    private let queue = DispatchQueue(label: "timbre.classify", qos: .utility)
    private var music = 0.0, speech = 0.0, effects = 0.0
    private var candidate: ContentKind = .unknown
    private var candidateCount = 0
    private(set) var kind: ContentKind = .unknown
    private(set) var results = 0              // classifications so far (smoke test)
    private(set) var lastError: String?
    var onKind: ((ContentKind) -> Void)?
    private static let musicIDs = ["music", "singing", "rapping", "choir_singing", "humming", "whistling"]
    private static let effectIDs = ["gunshot_gunfire", "explosion", "boom", "artillery_fire", "fireworks", "car_passing_by",
                                    "engine", "siren", "crowd", "applause", "glass_breaking", "thunder"]

    func configure(sampleRate: Double) {
        guard let f = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
        format = f
        position = 0
        let a = SNAudioStreamAnalyzer(format: f)
        do {
            let req = try SNClassifySoundRequest(classifierIdentifier: .version1)
            req.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 1000)
            req.overlapFactor = 0.5
            try a.add(req, withObserver: self)
            analyzer = a
        } catch {
            Log.write("classifier: unavailable: \(error)")
            analyzer = nil
        }
    }

    func feed(_ mono: [Float]) {
        guard let format, let analyzer, !mono.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mono.count)) else { return }
        buf.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: mono.count) }
        let pos = position
        position += AVAudioFramePosition(mono.count)
        queue.async { analyzer.analyze(buf, atAudioFramePosition: pos) }
    }

    /// Nothing is playing: forget the decision after a while.
    func silence() {
        music *= 0.8; speech *= 0.8; effects *= 0.8
        if max(music, speech) < 0.1, kind != .unknown { set(.unknown) }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        results += 1
        func conf(_ ids: [String]) -> Double { ids.map { r.classification(forIdentifier: $0)?.confidence ?? 0 }.max() ?? 0 }
        let k = 0.35
        music += (conf(Self.musicIDs) - music) * k
        speech += (conf(["speech"]) - speech) * k
        effects += (conf(Self.effectIDs) - effects) * k
        var guess: ContentKind
        if music >= 0.5 { guess = .music }
        else if speech >= 0.45 && (effects >= 0.15 || music >= 0.2) { guess = .cinema }
        else if speech >= 0.45 { guess = .speech }
        else if music >= 0.25 { guess = .music }
        else { guess = kind }
        if guess == candidate { candidateCount += 1 } else { candidate = guess; candidateCount = 1 }
        if candidateCount >= 2 && guess != kind { set(guess) }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        lastError = error.localizedDescription
        Log.write("classifier: failed: \(error.localizedDescription)")
    }

    private func set(_ k: ContentKind) {
        kind = k
        Log.write(String(format: "classifier: %@ (music %.2f speech %.2f effects %.2f)", k.rawValue, music, speech, effects))
        DispatchQueue.main.async { self.onKind?(k) }
    }
}

/// Background loop (30 Hz): reads what the engine heard and played, keeps loudness honest, follows the track's
/// balance, classifies the content and prepares the spectrum for the UI.
final class Analyzer {
    struct Snapshot {
        var spectrumIn: [Float] = []
        var spectrumOut: [Float] = []
        var inPeak: Float = 0
        var outPeak: Float = 0
        var limiterDb: Float = 0
        var compDb: Float = 0
        var playing = false
        var outMeanSquare: Double = 0      // processed output power over this tick (noise monitor)
        // the signal-path picture, only while it is on screen and the output is Bluetooth: the output after an
        // estimate of the link's compression, what that changed, and how far below the output the change sits
        var spectrumLink: [Float] = []
        var spectrumLoss: [Float] = []
        var linkLossDb: Float = 0          // 0: not known yet
        var rate = 0.0                     // the engine's sample rate (a Bluetooth headset in its call mode runs at 8 to 24 kHz)
    }
    struct Control: Equatable {
        var trimDb = 0.0
        var boostScale = 1.0
        var adaptive = Curve.flat
        var measuredDiff = 0.0
        var headroomDb = 0.0
    }

    static let displayBands: [Double] = (0..<44).map { 35 * pow(16000.0 / 35.0, Double($0) / 43.0) }

    var onSnapshot: ((Snapshot) -> Void)?
    var onControl: ((Control) -> Void)?
    /// Debug tap on the processed output (interleaved, analyzer queue). Smoke test only.
    var debugPost: ((UnsafePointer<Float>, Int) -> Void)?
    let classifier = ContentClassifier()

    private let queue = DispatchQueue(label: "timbre.analyzer", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private weak var engine: AudioEngine?
    private var rate = 0.0
    private var level: AutoLevel?
    private var balancer: TonalBalancer?
    private let fft = SpectrumAnalyzer(size: 4096)
    private var histIn = [Float](repeating: 0, count: 4096)
    private var histOut = [Float](repeating: 0, count: 4096)
    private var bufIn = [Float](repeating: 0, count: 2 * 16384)
    private var bufOut = [Float](repeating: 0, count: 2 * 16384)
    private var classifyChunk: [Float] = []
    private var dispIn = [Float](repeating: -90, count: displayBands.count)
    private var dispOut = [Float](repeating: -90, count: displayBands.count)
    private var tick = 0
    private var limHold: Float = 0
    private var control = Control()
    private var silentTicks = 0
    private var levelByCentre = false
    private var quietTicks = 0          // ticks without sound: silence that arrives, or no audio at all
    private var controlDue = false      // the trim moved outside the level's own update
    private var trimLogged = 0          // 3 dB steps of a raised trim already in the log
    private var idleTicks = 0
    // The Bluetooth link's estimate for the signal-path picture. Never in the audio path: it reads what was played.
    private var linkWanted = false
    private var link: LinkCodec?
    private var linkRate = 0.0                  // the rate the codec was last asked for (it may have none for it)
    #if LIVE_CAPTURE
    private let capture = LiveCapture()
    #endif
    private var linkTicks = 0
    private var histLink = [Float](repeating: 0, count: 4096)
    private var histLoss = [Float](repeating: 0, count: 4096)
    private var dispLink = [Float](repeating: -90, count: displayBands.count)
    private var dispLoss = [Float](repeating: -90, count: displayBands.count)
    private var linkSignal = 0.0, linkError = 0.0      // running powers of the output and of the change

    // Inputs (set from main, read on the queue)
    private var target = 1.0
    private var headroomCap = 0.0
    private var headroomSeed = 0.0      // room a fresh auto level starts with (Composer.headroomSeed)
    private var headroomBase = 0.0      // room kept ready at all times (Composer.headroomBase)
    private var pendingStart: (trim: Double, headroom: Double)?
    private var content: ContentKind = .unknown
    private var lowHz = 0.0
    private var style: TonalBalancer.Style = .balanced
    private var classify = true

    func start(engine: AudioEngine) {
        self.engine = engine
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 1.0 / 30.0)
        t.setEventHandler { [weak self] in self?.step() }
        t.resume()
        timer = t
    }

    func set(target: Double, headroomCap: Double = 0, headroomSeed: Double = 0, headroomBase: Double = 0, content: ContentKind, speakerLowHz: Double,
             style: TonalBalancer.Style, classify: Bool, levelByCentre: Bool = false) {
        queue.async {
            self.target = target
            self.levelByCentre = levelByCentre
            if self.level?.byCentre != levelByCentre { self.level?.byCentre = levelByCentre }
            self.headroomCap = headroomCap
            self.headroomSeed = headroomSeed
            self.headroomBase = headroomBase
            self.content = content
            if abs(speakerLowHz - self.lowHz) > 0.5 { self.lowHz = speakerLowHz; self.level = nil }
            self.style = style
            self.balancer?.style = style
            self.classify = classify
        }
    }

    func newTrack() { queue.async { self.balancer?.reset() } }

    /// The estimate of the Bluetooth link for the signal-path picture: on only while that picture is on screen.
    func setLink(_ on: Bool) {
        queue.async {
            guard on != self.linkWanted else { return }
            self.linkWanted = on
            self.dropLink()
        }
    }

    private func dropLink() {
        link = nil
        linkRate = 0
        for i in 0..<histLink.count { histLink[i] = 0; histLoss[i] = 0 }
        for i in 0..<dispLink.count { dispLink[i] = -90; dispLoss[i] = -90 }
        linkSignal = 0; linkError = 0
    }

    /// The frames just played, through the link's codec and back, lined up with what went in.
    private func feedLink(_ frames: Int, rate fs: Double) {
        if linkRate != fs {
            dropLink()
            linkRate = fs
            link = LinkCodec(rate: fs)
            if let link {
                Log.write(String(format: "link: the signal-path picture estimates Bluetooth with %@ %d kbps at %.0f Hz (codec delay %d frames)",
                                 link.kind.title, link.kbps, fs, link.delay))
            } else if fs < LinkCodec.lowestRate {
                Log.write(String(format: "link: the output runs at %.0f Hz, a headset in its call mode (its microphone is in use): nothing to estimate", fs))
            } else {
                Log.write(String(format: "link: no AAC encoder at %.0f Hz, the picture goes without it", fs))
            }
        }
        guard let link, frames > 0 else { return }
        let r = bufOut.withUnsafeBufferPointer { link.follow($0.baseAddress!, frames: frames) }
        let m = r.decoded.count / 2
        guard m > 0 else { return }
        pushHistory(&histLink, r.decoded, m)
        pushHistory(&histLoss, r.diff, m)
        let k = min(Double(m) / (3 * fs), 1)                            // about three seconds
        linkSignal += (r.signal / Double(2 * m) - linkSignal) * k
        linkError += (r.error / Double(2 * m) - linkError) * k
    }

    /// Another output: the auto level starts again from that device's own last trim and room (not the previous
    /// device's), so a loud master does not limit for seconds while the trim finds its way.
    func start(trim: Double, headroom: Double) {
        queue.async {
            self.pendingStart = (trim, headroom)
            self.level = nil
        }
    }

    private func step() {
        guard let engine else { return }
        var meters = tb_meters()
        var nIn = 0, nOut = 0
        var fs = 0.0
        let ok: Bool = engine.withEngine { e -> Bool in
            fs = tb_engine_sample_rate(e)
            nIn = Int(tb_read_ring(e, 0, &bufIn, 16384))
            nOut = Int(tb_read_ring(e, 1, &bufOut, 16384))
            tb_get_meters(e, &meters)
            return true
        } ?? false
        guard ok, fs > 0 else { return }
        if fs != rate || level == nil || balancer == nil {
            let rateChanged = fs != rate
            if rateChanged { classifier.configure(sampleRate: fs) }
            rate = fs
            level = AutoLevel(sampleRate: fs, speakerLowHz: lowHz)
            level?.byCentre = levelByCentre
            if balancer == nil || rateChanged { balancer = TonalBalancer(sampleRate: fs) }
            balancer?.style = style
            // a rebuild (device switch, new rate) keeps the room already made, so a loud master doesn't find it
            // again by limiting
            let from = pendingStart ?? (control.trimDb, control.headroomDb)
            pendingStart = nil
            // room kept ready that the state it starts from did not have yet: the trim starts that much lower, or
            // the first second plays without it
            level?.reset(trim: from.trim - max(headroomBase - from.headroom, 0), headroom: max(from.headroom, headroomSeed))
        }
        guard let level, let balancer else { return }
        // No new frames (nothing plays and the device rests, or Timbre is stepping aside): the meters are stale, so
        // the auto level and the tone follow stay as they are, and no FFT runs. The display fades out, then stops.
        if nIn == 0 && nOut == 0 {
            idleTicks += 1
            quietTicks += 1
            if classify, idleTicks % 30 == 29 { classifier.silence() }    // as for silence that does arrive
            guard idleTicks <= 60 else { return }
            for i in 0..<dispIn.count { dispIn[i] += (-90 - dispIn[i]) * 0.12; dispOut[i] += (-90 - dispOut[i]) * 0.12 }
            var snap = Snapshot(spectrumIn: dispIn, spectrumOut: dispOut, inPeak: 0, outPeak: 0,
                                limiterDb: 0, compDb: 0, playing: false, outMeanSquare: 0)
            snap.rate = fs
            DispatchQueue.main.async { self.onSnapshot?(snap) }
            return
        }
        idleTicks = 0
        tick += 1
        limHold = min(limHold, meters.limHoldDb)

        bufIn.withUnsafeBufferPointer { p in
            level.pre.feed(p.baseAddress!, frames: nIn)
            balancer.feed(p.baseAddress!, frames: nIn)
        }
        bufOut.withUnsafeBufferPointer { p in
            level.post.feed(p.baseAddress!, frames: nOut)
            debugPost?(p.baseAddress!, nOut)
        }
        pushHistory(&histIn, bufIn, nIn)
        pushHistory(&histOut, bufOut, nOut)
        if linkWanted { feedLink(nOut, rate: fs) }
        #if LIVE_CAPTURE
        capture.feed(rate: fs, input: bufIn, nIn, output: bufOut, nOut)
        #endif

        let playing = meters.inPeak > 0.0005
        silentTicks = playing ? 0 : silentTicks + 1
        if playing {
            if quietTicks > 60 {
                let dropped = level.resumed()
                if dropped > 0 {
                    controlDue = true
                    Log.write(String(format: "level: sound is back after a break, a raise of %+.1f dB was left over and is dropped", dropped))
                }
            }
            quietTicks = 0
        } else {
            quietTicks += 1
        }
        if classify && nIn > 0 {
            if playing {
                for i in 0..<nIn { classifyChunk.append(0.5 * (bufIn[2 * i] + bufIn[2 * i + 1])) }
                if classifyChunk.count >= Int(fs / 2) { classifier.feed(classifyChunk); classifyChunk.removeAll(keepingCapacity: true) }
            } else if silentTicks % 30 == 29 {
                classifier.silence()
            }
        }

        if tick % 3 == 0 {
            let held = Double(limHold)
            var changed = level.update(target: target, limiterDb: held, wet: Double(meters.wetMix), headroomCap: headroomCap,
                                       headroomBase: headroomBase, programme: Double(meters.progMix))
            limHold = 0
            if controlDue { changed = true; controlDue = false }
            // a raised trim is rare and has crushed a loud master before: the log says what the meters saw each
            // time it passes another 3 dB on the way up
            let steps = max(Int((level.trimDb / 3).rounded(.down)), 0)
            if steps > trimLogged {
                Log.write(String(format: "level: trim raised to %+.1f dB (in %.1f, out %.1f LUFS, target %+.1f, room %.1f dB, limiter %.1f dB, wet %.2f, programme %.2f)",
                                 level.trimDb, level.pre.shortTerm, level.post.shortTerm, target, level.headroomDb, held,
                                 meters.wetMix, meters.progMix))
            }
            trimLogged = steps
            if balancer.update(content: content, dt: 0.1) { changed = true }
            if changed {
                control = Control(trimDb: level.trimDb, boostScale: level.boostScale, adaptive: balancer.curve, measuredDiff: level.measuredDiff,
                                  headroomDb: level.headroomDb)
                let c = control
                DispatchQueue.main.async { self.onControl?(c) }
            }
        }

        // spectrum for the UI: fast rise, slow fall
        let pin = histIn.withUnsafeBufferPointer { fft.power($0.baseAddress!) }
        let pout = histOut.withUnsafeBufferPointer { fft.power($0.baseAddress!) }
        let bi = SpectrumAnalyzer.bands(pin, sampleRate: fs, centers: Self.displayBands, fraction: 1.0 / 4.0)
        let bo = SpectrumAnalyzer.bands(pout, sampleRate: fs, centers: Self.displayBands, fraction: 1.0 / 4.0)
        for i in 0..<dispIn.count {
            let a = Float(bi[i]) + 6, b = Float(bo[i]) + 6
            dispIn[i] = a > dispIn[i] ? dispIn[i] + (a - dispIn[i]) * 0.6 : dispIn[i] + (a - dispIn[i]) * 0.12
            dispOut[i] = b > dispOut[i] ? dispOut[i] + (b - dispOut[i]) * 0.6 : dispOut[i] + (b - dispOut[i]) * 0.12
        }
        var ms = 0.0
        if nOut > 0 { for i in 0..<(2 * nOut) { ms += Double(bufOut[i] * bufOut[i]) }; ms /= Double(2 * nOut) }
        var snap = Snapshot(spectrumIn: dispIn, spectrumOut: dispOut, inPeak: meters.inPeak, outPeak: meters.outPeak,
                            limiterDb: meters.limGainDb, compDb: meters.compGainDb, playing: playing, outMeanSquare: ms)
        snap.rate = fs
        if linkWanted, link != nil {
            let pl = histLink.withUnsafeBufferPointer { fft.power($0.baseAddress!) }
            let pd = histLoss.withUnsafeBufferPointer { fft.power($0.baseAddress!) }
            let bl = SpectrumAnalyzer.bands(pl, sampleRate: fs, centers: Self.displayBands, fraction: 1.0 / 4.0)
            let bd = SpectrumAnalyzer.bands(pd, sampleRate: fs, centers: Self.displayBands, fraction: 1.0 / 4.0)
            for i in 0..<dispLink.count {
                let a = Float(bl[i]) + 6, b = Float(bd[i]) + 6
                dispLink[i] = a > dispLink[i] ? dispLink[i] + (a - dispLink[i]) * 0.6 : dispLink[i] + (a - dispLink[i]) * 0.12
                dispLoss[i] = b > dispLoss[i] ? dispLoss[i] + (b - dispLoss[i]) * 0.6 : dispLoss[i] + (b - dispLoss[i]) * 0.12
            }
            snap.spectrumLink = dispLink
            snap.spectrumLoss = dispLoss
            if linkSignal > 1e-9, linkError > 0 { snap.linkLossDb = Float(10 * log10(linkError / linkSignal)) }
            // every 10 s the log says what the strip shows, so the picture can be checked without seeing it
            linkTicks += 1
            if linkTicks % 300 == 150, snap.linkLossDb != 0 {
                let at = [125.0, 500, 2000, 8000].map { f in Self.displayBands.indices.min { abs(log(Self.displayBands[$0] / f)) < abs(log(Self.displayBands[$1] / f)) }! }
                Log.write(String(format: "link: what the compression changed sits %.1f dB below the played sound; bars at 125 Hz, 500 Hz, 2 kHz, 8 kHz: sound %.0f %.0f %.0f %.0f dB, change %.0f %.0f %.0f %.0f dB",
                                 -snap.linkLossDb, dispLink[at[0]], dispLink[at[1]], dispLink[at[2]], dispLink[at[3]],
                                 dispLoss[at[0]], dispLoss[at[1]], dispLoss[at[2]], dispLoss[at[3]]))
            }
        }
        DispatchQueue.main.async { self.onSnapshot?(snap) }
    }

    private func pushHistory(_ hist: inout [Float], _ src: [Float], _ n: Int) {
        guard n > 0 else { return }
        let size = hist.count
        if n >= size {
            for i in 0..<size { let j = n - size + i; hist[i] = 0.5 * (src[2 * j] + src[2 * j + 1]) }
        } else {
            hist.removeFirst(n)
            for i in 0..<n { hist.append(0.5 * (src[2 * i] + src[2 * i + 1])) }
        }
    }
}
