import AVFoundation
import Accelerate

/// A stand-in for the Bluetooth link to headphones: Apple's AAC encoder, the family the Mac uses towards them, and
/// its decoder, fed block by block. For measuring and for the picture only: the sound the app plays never passes
/// through it. Which codec and bitrate the Mac really agreed with a headset is not visible to an app, so this is
/// an estimate of the link, not a reading of it.
final class LinkCodec {
    enum Kind: String {
        case lc, eld
        var title: String { self == .lc ? "AAC-LC" : "AAC-ELD" }
    }

    let rate: Double
    let kbps: Int
    let kind: Kind
    /// Frames by which the round trip delays the signal (found once, with noise).
    private(set) var delay = 0
    private let pcm: AVAudioFormat
    private let aac: AVAudioFormat
    private let encoder: AVAudioConverter
    private let decoder: AVAudioConverter
    private var cookieSet = false
    private var pending: [Float] = []      // frames given to follow() that its output has not reached yet
    private var skip = 0                   // decoded frames still to drop: the codec's own delay

    /// The lowest rate a music link runs at. Below it a Bluetooth headset is in its call mode (8 to 24 kHz while
    /// an app uses its microphone), which is not this codec at all.
    static let lowestRate = 32000.0
    private let maxPacket: Int             // the encoder's largest packet, bytes

    /// nil when there is no such link to model: a rate below `lowestRate`, or an encoder that does not take the
    /// rate and bitrate. Everything the converters could refuse is checked here: they answer a bad argument with
    /// an Objective-C exception, which would end the app.
    init?(rate: Double, kbps: Int = 256, kind: Kind = .lc, findDelay: Bool = true) {
        guard rate >= Self.lowestRate, kbps > 0,
              let pcm = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let wanted = AVAudioFormat(settings: [AVFormatIDKey: kind == .eld ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC,
                                                    AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]),
              let enc = AVAudioConverter(from: pcm, to: wanted)
        else { return nil }
        enc.bitRateStrategy = AVAudioBitRateStrategy_VariableConstrained
        enc.bitRate = kbps * 1000
        // a bitrate the encoder does not take at this rate leaves it at 0 with no packet size (256 kbps at 24 kHz)
        guard enc.bitRate == kbps * 1000, enc.maximumOutputPacketSize > 0,
              let dec = AVAudioConverter(from: enc.outputFormat, to: pcm) else { return nil }
        maxPacket = enc.maximumOutputPacketSize
        self.rate = rate; self.kbps = kbps; self.kind = kind
        self.pcm = pcm; aac = enc.outputFormat; encoder = enc; decoder = dec
        if findDelay, let probe = LinkCodec(rate: rate, kbps: kbps, kind: kind, findDelay: false) {
            // half a second of noise through a second copy, so this one starts clean
            let n = Int(rate / 2)
            var x = [Float](repeating: 0, count: 2 * n)
            var seed: UInt32 = 7
            for i in 0..<(2 * n) { seed = seed &* 1664525 &+ 1013904223; x[i] = (Float(seed >> 8) / 8388608 - 1) * 0.2 }
            var y: [Float] = []
            var pos = 0
            while pos < n {
                let take = min(2048, n - pos)
                y += x.withUnsafeBufferPointer { probe.process($0.baseAddress! + 2 * pos, frames: take) }
                pos += take
            }
            delay = Self.lag(of: y, behind: x)
            skip = delay
        }
    }

    /// The next block of a running signal through the link: the decoded frames that are ready, their difference
    /// from the frames they came from, and the summed squares of both (source, difference) over those frames.
    func follow(_ x: UnsafePointer<Float>, frames: Int) -> (decoded: [Float], diff: [Float], signal: Double, error: Double) {
        var decoded = process(x, frames: frames)
        pending.append(contentsOf: UnsafeBufferPointer(start: x, count: 2 * max(frames, 0)))
        if skip > 0 {
            let drop = min(skip, decoded.count / 2)
            decoded.removeFirst(2 * drop)
            skip -= drop
        }
        let m = min(decoded.count, pending.count) / 2
        guard m > 0 else {
            if pending.count > 2 * 65536 { pending.removeAll() }       // the codec stopped answering: start over
            return ([], [], 0, 0)
        }
        if decoded.count > 2 * m { decoded.removeLast(decoded.count - 2 * m) }
        var diff = [Float](repeating: 0, count: 2 * m)
        var signal: Float = 0, error: Float = 0
        pending.withUnsafeBufferPointer { p in
            vDSP_vsub(p.baseAddress!, 1, decoded, 1, &diff, 1, vDSP_Length(2 * m))
            vDSP_svesq(p.baseAddress!, 1, &signal, vDSP_Length(2 * m))
        }
        vDSP_svesq(diff, 1, &error, vDSP_Length(2 * m))
        pending.removeFirst(2 * m)
        return (decoded, diff, Double(signal), Double(error))
    }

    /// Interleaved stereo in, interleaved stereo out: what the codec has ready (it keeps a few frames to itself).
    func process(_ x: UnsafePointer<Float>, frames: Int) -> [Float] {
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)),
              let ch = input.floatChannelData else { return [] }
        input.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { ch[0][i] = x[2 * i]; ch[1][i] = x[2 * i + 1] }
        var out: [Float] = []
        var given = false
        for _ in 0..<64 {
            let packets = AVAudioCompressedBuffer(format: aac, packetCapacity: 16, maximumPacketSize: maxPacket)
            var err: NSError?
            let status = encoder.convert(to: packets, error: &err) { _, state in
                if given { state.pointee = .noDataNow; return nil }
                given = true
                state.pointee = .haveData
                return input
            }
            if packets.packetCount > 0 { out += decode(packets) }
            if status != .haveData || packets.packetCount == 0 { break }      // the block is in; the rest waits for more
        }
        return out
    }

    private func decode(_ packets: AVAudioCompressedBuffer) -> [Float] {
        if !cookieSet, let cookie = encoder.magicCookie { decoder.magicCookie = cookie; cookieSet = true }
        guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(Int(packets.packetCount) * 1024 + 4096))
        else { return [] }
        var given = false
        var err: NSError?
        _ = decoder.convert(to: output, error: &err) { _, state in
            if given { state.pointee = .noDataNow; return nil }
            given = true
            state.pointee = .haveData
            return packets
        }
        let n = Int(output.frameLength)
        guard n > 0, let ch = output.floatChannelData else { return [] }
        var out = [Float](repeating: 0, count: 2 * n)
        for i in 0..<n { out[2 * i] = ch[0][i]; out[2 * i + 1] = ch[1][i] }
        return out
    }

    /// How many frames `y` runs behind `x` (both interleaved stereo): the lag where their mids agree best.
    static func lag(of y: [Float], behind x: [Float], upTo maxLag: Int = 6000) -> Int {
        let n = min(x.count, y.count) / 2
        let window = min(16384, n - maxLag - 1)
        guard window > 256 else { return 0 }            // too short to tell
        var mx = [Float](repeating: 0, count: window), my = [Float](repeating: 0, count: window + maxLag)
        for i in 0..<window { mx[i] = x[2 * i] + x[2 * i + 1] }
        for i in 0..<(window + maxLag) { my[i] = y[2 * i] + y[2 * i + 1] }
        var best = 0
        var bestValue = -Float.infinity
        my.withUnsafeBufferPointer { yp in
            for lag in 0...maxLag {
                var dot: Float = 0
                vDSP_dotpr(mx, 1, yp.baseAddress! + lag, 1, &dot, vDSP_Length(window))
                if dot > bestValue { bestValue = dot; best = lag }
            }
        }
        return best
    }

    struct Report {
        var delay = 0
        var frames = 0
        var kept: [Double] = []          // decoded minus source, level per band, dB (mid)
        var keptSide: [Double] = []      // the same for the side: a link that narrowed the stereo would show here
        var widthIn = 0.0, widthOut = 0.0        // side over mid of the whole signal, dB, before and after
        var shownMusic: [Double] = []    // as the signal-path picture draws them (quarter-octave bars, its dB scale):
        var shownChange: [Double] = []   // the played sound and what the link changed, averaged over the file
        var noiseMid: [Double] = []      // what the codec added or lost, relative to the signal in the band, dB
        var noiseSide: [Double] = []
        var totalMid = 0.0, totalSide = 0.0
        // Peaks, dBFS. A lossy codec gives back peaks higher than it was given; a headset that decodes in fixed
        // point clips whatever stands above full scale, at any listening volume (the volume is set after it).
        var peakIn = 0.0, truePeakIn = 0.0, peakOut = 0.0, truePeakOut = 0.0
        var oversIn = 0, overs = 0       // samples above full scale: in the source, in the decoded signal
        var overWindows = 0.0            // share of the decoded signal's 10 ms windows holding at least one
    }
    /// Samples of an interleaved stereo signal above full scale, and the share of 10 ms windows holding one.
    static func overs(_ v: [Float], rate: Double) -> (count: Int, windows: Double) {
        let hop = max(2 * Int(rate / 100), 2)
        var count = 0, hit = 0, windows = 0, i = 0
        while i < v.count {
            let end = min(i + hop, v.count)
            var here = 0
            for j in i..<end where abs(v[j]) > 1 { here += 1 }
            count += here
            if here > 0 { hit += 1 }
            windows += 1
            i = end
        }
        return (count, windows > 0 ? Double(hit) / Double(windows) : 0)
    }
    static let reportBands: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 12500, 16000, 20000]
    static let reportLabels = ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "12k", "16k", "20k"]
    static let shownBands: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000]
    static let shownLabels = ["63", "125", "250", "500", "1k", "2k", "4k", "8k"]

    /// A whole interleaved stereo signal through the link and back, lined up with the source: the decoded signal
    /// and what differs.
    static func roundTrip(_ x: [Float], rate: Double, kbps: Int, kind: Kind) -> (decoded: [Float], report: Report)? {
        guard let codec = LinkCodec(rate: rate, kbps: kbps, kind: kind, findDelay: false) else { return nil }
        let n = x.count / 2
        var y: [Float] = []
        y.reserveCapacity(x.count)
        var pos = 0
        while pos < n {
            let take = min(4096, n - pos)
            y += x.withUnsafeBufferPointer { codec.process($0.baseAddress! + 2 * pos, frames: take) }
            pos += take
        }
        let lag = lag(of: y, behind: x)
        let m = min(n, y.count / 2 - lag)
        guard m > 8192 else { return nil }
        let source = Array(x[0..<(2 * m)]), decoded = Array(y[(2 * lag)..<(2 * (lag + m))])
        var diff = [Float](repeating: 0, count: 2 * m)
        vDSP_vsub(source, 1, decoded, 1, &diff, 1, vDSP_Length(2 * m))
        func bands(_ v: [Float]) -> [Double] {
            SpectrumAnalyzer.bands(LTAS.of(v, sampleRate: rate), sampleRate: rate, centers: reportBands, fraction: 1.0 / 3.0)
        }
        func power(_ v: [Float]) -> Double {
            var s: Float = 0
            vDSP_svesq(v, 1, &s, vDSP_Length(v.count))
            return Double(max(s, 1e-20))
        }
        let s = Measure.midSide(source), d = Measure.midSide(decoded), e = Measure.midSide(diff)
        var rep = Report(delay: lag, frames: m)
        let sm = bands(s.mid), ss = bands(s.side)
        rep.kept = zip(bands(d.mid), sm).map { $0 - $1 }
        rep.keptSide = zip(bands(d.side), ss).map { $0 - $1 }
        rep.widthIn = Measure.sideToMidDb(source); rep.widthOut = Measure.sideToMidDb(decoded)
        func shown(_ v: [Float]) -> [Double] {
            SpectrumAnalyzer.bands(LTAS.of(v, sampleRate: rate), sampleRate: rate, centers: shownBands, fraction: 1.0 / 4.0).map { $0 + 6 }
        }
        rep.shownMusic = shown(source); rep.shownChange = shown(diff)
        rep.noiseMid = zip(bands(e.mid), sm).map { $0 - $1 }
        rep.noiseSide = zip(bands(e.side), ss).map { $0 - $1 }
        rep.totalMid = 10 * log10(power(e.mid) / power(s.mid))
        rep.totalSide = 10 * log10(power(e.side) / power(s.side))
        func peak(_ v: [Float]) -> Double {
            var p: Float = 0
            vDSP_maxmgv(v, 1, &p, vDSP_Length(v.count))
            return Measure.db(p)
        }
        rep.peakIn = peak(source); rep.peakOut = peak(decoded)
        rep.truePeakIn = Measure.db(Measure.truePeak(source)); rep.truePeakOut = Measure.db(Measure.truePeak(decoded))
        rep.oversIn = overs(source, rate: rate).count
        (rep.overs, rep.overWindows) = overs(decoded, rate: rate)
        return (decoded, rep)
    }
}
