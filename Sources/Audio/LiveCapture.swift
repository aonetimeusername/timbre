import Foundation

#if LIVE_CAPTURE

/// A one-shot recording of what the engine heard and what it played, so the live sound can be measured on the
/// bench exactly as it was (tools/capture.py). It is asked for with a file in the log folder holding the number
/// of seconds; without that file nothing is ever recorded. The two recordings stay in the same folder.
/// Compiled in only on request (TIMBRE_CAPTURE=1 tools/build.sh); the released app has none of this code, and
/// tools/release.sh refuses a binary that does.
final class LiveCapture {
    static let folder = Log.url.deletingLastPathComponent()
    static let request = folder.appendingPathComponent("capture.request")
    static let inputFile = folder.appendingPathComponent("capture-in.wav")
    static let outputFile = folder.appendingPathComponent("capture-out.wav")
    static let longest = 60.0

    private var left = 0                 // frames still to take; 0: not recording
    private var rate = 0.0
    private var input: [Float] = [], output: [Float] = []
    private var ticks = 0
    private var deadline = Date.distantPast      // a recording still unfinished by then is dropped
    private var pieces = 0, sounding = 0     // pieces recorded, and those of them that carried sound

    /// Called with every piece the analyzer reads (interleaved stereo, `nIn` and `nOut` frames).
    func feed(rate fs: Double, input bi: [Float], _ nIn: Int, output bo: [Float], _ nOut: Int) {
        if left == 0 {
            ticks += 1
            // starts on a piece that carries sound: a request made in silence waits for the music
            guard ticks % 15 == 0, nIn > 0, bi[0..<(2 * nIn)].contains(where: { abs($0) > 0.001 }),
                  let text = try? String(contentsOf: Self.request, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(at: Self.request)
            let seconds = min(max(Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 20, 1), Self.longest)
            left = Int(seconds * fs)
            rate = fs
            deadline = Date().addingTimeInterval(seconds + 15)
            input.removeAll(keepingCapacity: true); output.removeAll(keepingCapacity: true)
            pieces = 0; sounding = 0
            Log.write(String(format: "capture: recording %.0f s of what is heard and played at %.0f Hz", seconds, fs))
            return
        }
        // The sound stopped on the way (whoever asked has given up by now) or the rate changed: nothing is
        // written, and what was taken is dropped, so a recording never turns up later with other audio in it.
        guard fs == rate, Date() < deadline else {
            Log.write(fs == rate ? "capture: the sound stopped on the way, nothing written" : "capture: the sample rate changed, nothing written")
            left = 0
            input.removeAll(); output.removeAll()
            return
        }
        input += bi[0..<(2 * nIn)]
        output += bo[0..<(2 * nOut)]
        pieces += 1
        if bi[0..<(2 * nIn)].contains(where: { abs($0) > 0.001 }) { sounding += 1 }
        left -= nOut
        guard left <= 0 else { return }
        left = 0
        func peak(_ v: [Float]) -> Double { Measure.db(v.reduce(0) { max($0, abs($1)) }) }
        let share = 100 * Double(sounding) / Double(max(pieces, 1))
        do {
            // written under other names first: whoever waits for the files never reads half of one
            for (samples, url) in [(input, Self.inputFile), (output, Self.outputFile)] {
                let part = url.appendingPathExtension("part")
                try OfflineRender.write(part, samples: samples, rate: fs, float: true)
                try? FileManager.default.removeItem(at: url)
                try FileManager.default.moveItem(at: part, to: url)
            }
            // a short system sound can start a recording that is silence from then on: the line says so
            Log.write(String(format: "capture: wrote %.1f s to capture-in.wav and capture-out.wav, sound in %.0f %% of it, peaks %.1f dBFS heard, %.1f dBFS played",
                             Double(output.count / 2) / fs, share, peak(input), peak(output)))
        } catch {
            Log.write("capture: could not write, \(error.localizedDescription)")
        }
        input.removeAll(); output.removeAll()
    }
}
#endif
