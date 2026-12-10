import Foundation

/// Plain text log in ~/Library/Logs/Timbre/timbre.log (rotated at 2 MB). Thread safe, never blocks audio.
/// It holds no track titles, device names or hearing results: devices appear as `Log.anon` tags.
enum Log {
    private static let queue = DispatchQueue(label: "timbre.log")
    private static var handle: FileHandle?
    private static var written = 0

    /// A short stable tag for a device UID or name (FNV-1a), so the log can tell devices apart without naming them.
    static func anon(_ s: String) -> String {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return String(format: "dev-%06x", h & 0xFFFFFF)
    }
    /// Command-line runs (self-test, renders, probes) set this before their first line and write to
    /// timbre-tools.log: in the app's own log their lines read as if the app had played or classified something.
    static var tools = false
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Timbre")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(tools ? "timbre-tools.log" : "timbre.log")
    }()
    static var echo = ProcessInfo.processInfo.environment["TIMBRE_LOG_STDERR"] == "1"
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(stamp.string(from: Date())) \(message)\n"
        if echo { FileHandle.standardError.write(line.data(using: .utf8)!) }
        queue.async {
            if handle != nil, written > 2_000_000 { try? handle?.close(); handle = nil }   // rotate a long session too
            if handle == nil {
                written = 0
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? Int, size > 2_000_000 {
                    let old = url.deletingPathExtension().appendingPathExtension("old.log")
                    try? FileManager.default.removeItem(at: old)
                    try? FileManager.default.moveItem(at: url, to: old)
                }
                // O_APPEND: every write lands at the current end, so two copies writing at once (the old one
                // quitting while the new one starts) don't overwrite each other's lines
                let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
                handle = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
            }
            let data = line.data(using: .utf8)!
            handle?.write(data)
            written += data.count
        }
    }

    static func flush() { queue.sync { try? handle?.synchronize() } }
}
