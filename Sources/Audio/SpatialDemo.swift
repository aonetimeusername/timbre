import AppKit
import AVFoundation
import CoreMedia

/// Listening test for Apple's own spatial audio on Timbre's output: plays a song processed exactly like the live app
/// (headphone preset) through AVSampleBufferAudioRenderer with stereo spatialization allowed, so macOS may place it
/// around the listener with their personal head profile and head tracking (Control Center → the AirPods → Spatial
/// Audio: Off / Fixed / Head Tracked). The live app plays through a process tap and an aggregate device instead,
/// which macOS does not spatialize; this decides whether that path is worth rebuilding.
///
/// The menu-bar Timbre would capture this player's sound through its tap, so it is quit for the test and started
/// again at the end (also on Ctrl-C).
enum SpatialDemo {
    static func run(_ a: [String]) -> Int32 {
        guard let path = a.first(where: { !$0.hasPrefix("--") && !isOptionValue($0, in: a) }) else {
            print("usage: Timbre --spatial-demo song.mp3 [--start 45] [--seconds 60] [--original] [--check]")
            return 2
        }
        let start = CLI.number(a, "--start") ?? 0
        let seconds = CLI.number(a, "--seconds") ?? 0
        let original = a.contains("--original")
        let check = a.contains("--check")          // everything except the sound: load, process, set up, then stop
        // self-checks of the playback path without sound: zeros, another device, the menu-bar Timbre left running
        let silent = a.contains("--silent"), keep = a.contains("--keep")

        guard let devID = CLI.value(a, "--device").flatMap(CA.device(uid:)) ?? CA.defaultOutput(), let dev = OutputDevice(devID)
        else { print("no output device"); return 1 }
        let (x, rate): ([Float], Double)
        do { (x, rate) = try OfflineRender.load(URL(fileURLWithPath: path), start: start, seconds: seconds) } catch {
            print("cannot read \(path): \(error)"); return 1
        }
        var y = x
        if !original {
            var r = OfflineRender(settings: DeviceSettings.defaults(for: .headphones))
            r.adaptive = true
            r.volumeDb = CA.volumeDb(devID)
            let (out, rep) = r.process(x, rate: rate)
            // the processed output lags by the limiter look-ahead: drop it so the song starts on time
            let lat = 2 * rep.latencyFrames
            y = Array(out[min(lat, out.count)...]) + [Float](repeating: 0, count: min(lat, out.count))
        }
        let samples = silent ? [Float](repeating: 0, count: y.count) : y
        let frames = samples.count / 2
        print(String(format: "%@: %.0f s, %@, on %@ (%@)", (path as NSString).lastPathComponent, Double(frames) / rate,
                     original ? "original" : "Timbre headphone sound", dev.name, dev.uid))

        // a stereo float stream the system may spatialize
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr, let fmt
        else { print("cannot describe the stream"); return 1 }

        let renderer = AVSampleBufferAudioRenderer()
        renderer.allowedAudioSpatializationFormats = .monoAndStereo
        renderer.audioOutputDeviceUniqueID = dev.uid
        let sync = AVSampleBufferRenderSynchronizer()
        sync.addRenderer(renderer)

        if check {
            print("check: renderer ready, spatialization allowed \(renderer.allowedAudioSpatializationFormats == .monoAndStereo), status \(renderer.status.rawValue)")
            return 0
        }

        // quit the menu-bar Timbre (its tap would take this sound away from the system's spatial audio)
        let me = getpid()
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let others = keep ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { $0.processIdentifier != me }
        let appURL = others.first?.bundleURL
        for app in others { app.terminate() }
        let deadline = Date().addingTimeInterval(8)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        if others.contains(where: { !$0.isTerminated }) { print("Timbre did not quit; turn it off and try again"); return 1 }
        func relaunch() {
            guard let url = appURL else { return }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            print("Timbre started again")
        }
        if appURL != nil { print("Timbre quit for the test, it starts again at the end (or on Ctrl-C)") }

        var stop = false
        signal(SIGINT, SIG_IGN)
        let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigSrc.setEventHandler { stop = true }
        sigSrc.resume()

        let queue = DispatchQueue(label: "spatial-demo")
        let chunk = 4096
        var pos = 0
        var failed: String?
        renderer.requestMediaDataWhenReady(on: queue) {
            while renderer.isReadyForMoreMediaData && pos < frames {
                let n = min(chunk, frames - pos)
                let bytes = n * 8
                var block: CMBlockBuffer?
                guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                         customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                         flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
                      let block else { failed = "block buffer"; renderer.stopRequestingMediaData(); return }
                _ = samples.withUnsafeBytes { raw in
                    CMBlockBufferReplaceDataBytes(with: raw.baseAddress! + pos * 8, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
                }
                var sb: CMSampleBuffer?
                guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fmt,
                                                                          sampleCount: n, presentationTimeStamp: CMTime(value: CMTimeValue(pos), timescale: CMTimeScale(rate)),
                                                                          packetDescriptions: nil, sampleBufferOut: &sb) == noErr,
                      let sb else { failed = "sample buffer"; renderer.stopRequestingMediaData(); return }
                renderer.enqueue(sb)
                pos += n
            }
            if pos >= frames { renderer.stopRequestingMediaData() }
        }
        sync.setRate(1, time: .zero)
        print("""
        playing. Now: Control Center (or the AirPods icon in the menu bar) → Spatial Audio → try Fixed and Head Tracked.
        If Timbre is listed there with those options, Apple's spatial audio works on Timbre's sound. Ctrl-C stops.
        """)
        let total = Double(frames) / rate
        var lastShown = -1
        while !stop {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            if renderer.status == .failed { failed = renderer.error.map { "\($0)" } ?? "renderer failed"; break }
            let t = CMTimeGetSeconds(sync.currentTime())
            if Int(t) / 15 != lastShown { lastShown = Int(t) / 15; print(String(format: "  %.0f / %.0f s", t, total)) }
            if t >= total + 0.3 { break }
        }
        sync.setRate(0, time: sync.currentTime())
        renderer.flush()
        relaunch()
        if let failed { print("playback failed: \(failed)"); return 1 }
        return 0
    }

    private static func isOptionValue(_ s: String, in a: [String]) -> Bool {
        guard let i = a.firstIndex(of: s), i > 0 else { return false }
        return ["--start", "--seconds", "--device"].contains(a[i - 1])
    }
}
