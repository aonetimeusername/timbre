import Foundation

/// App-wide preferences.
struct Prefs: Codable, Equatable {
    var pauseForCalls = true
    var noiseAdaptation = false          // microphone, opt-in
    var genreLookup = false              // sends the artist name to the iTunes Search API, opt-in
    var artistMemory = true
    var showInDock = false
    var keepVolume = true                // raise the Mac's volume by the reserve the auto level keeps
    var scene = true                     // headphones: the scene (no UI yet; off: "prefs": {"scene": false})
    var checkUpdates = true              // once a day, asks GitHub for the latest release (About → off)
    /// Numbers of the large built-in speakers' sound that differ from the defaults (no UI; see Composer.Voicing):
    /// "prefs": {"voicing": {"body": 3}}; absent = the defaults.
    var voicing: [String: Double]?
    /// The same for closed over-ear headphones (see Composer.OverEar): "prefs": {"overEar": {"width": 0.5}}.
    var overEar: [String: Double]?
}

/// Everything persisted, in one JSON file: ~/Library/Application Support/Timbre/state.json
struct StoredState: Codable {
    var enabled = true
    var welcomed = false
    var devices: [String: DeviceSettings] = [:]
    var deviceNames: [String: String] = [:]
    var hearing: HearingProfile?
    var prefs = Prefs()
    var artistMacros: [String: Macros] = [:]
    var genreCache: [String: String] = [:]
}

final class Store {
    static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Timbre")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private(set) var state: StoredState
    private var saveWork: DispatchWorkItem?
    private let persist: Bool

    /// In-memory only (snapshots, tests): never reads or writes state.json.
    init(memory: StoredState) {
        state = memory
        persist = false
    }

    init() {
        persist = ProcessInfo.processInfo.environment["TIMBRE_FRESH"] != "1"
        if ProcessInfo.processInfo.environment["TIMBRE_FRESH"] == "1" {
            state = StoredState()
        } else if let data = try? Data(contentsOf: Self.url), let s = try? Self.decoder.decode(StoredState.self, from: data) {
            state = s
        } else {
            if FileManager.default.fileExists(atPath: Self.url.path) {
                // unreadable (older format?): keep a copy instead of silently losing it
                let backup = Self.url.deletingPathExtension().appendingPathExtension("unreadable.json")
                try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.copyItem(at: Self.url, to: backup)
                Log.write("store: state.json unreadable, backed up and starting fresh")
            }
            state = StoredState()
        }
    }

    func update(_ body: (inout StoredState) -> Void) {
        body(&state)
        scheduleSave()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func saveNow() {
        saveWork?.cancel()
        guard persist else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(state) else { return }
        try? data.write(to: Self.url, options: .atomic)
    }
}

// Tolerant decoding: a field added in a later version must never wipe someone's saved settings.
extension Prefs {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Prefs()
        pauseForCalls = try c.decodeIfPresent(Bool.self, forKey: .pauseForCalls) ?? d.pauseForCalls
        noiseAdaptation = try c.decodeIfPresent(Bool.self, forKey: .noiseAdaptation) ?? d.noiseAdaptation
        genreLookup = try c.decodeIfPresent(Bool.self, forKey: .genreLookup) ?? d.genreLookup
        artistMemory = try c.decodeIfPresent(Bool.self, forKey: .artistMemory) ?? d.artistMemory
        showInDock = try c.decodeIfPresent(Bool.self, forKey: .showInDock) ?? d.showInDock
        keepVolume = try c.decodeIfPresent(Bool.self, forKey: .keepVolume) ?? d.keepVolume
        checkUpdates = try c.decodeIfPresent(Bool.self, forKey: .checkUpdates) ?? d.checkUpdates
        scene = try c.decodeIfPresent(Bool.self, forKey: .scene) ?? d.scene
        voicing = try c.decodeIfPresent([String: Double].self, forKey: .voicing)
        overEar = try c.decodeIfPresent([String: Double].self, forKey: .overEar)
    }
}

extension StoredState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        welcomed = try c.decodeIfPresent(Bool.self, forKey: .welcomed) ?? false
        devices = (try? c.decodeIfPresent([String: DeviceSettings].self, forKey: .devices)) ?? [:]
        deviceNames = try c.decodeIfPresent([String: String].self, forKey: .deviceNames) ?? [:]
        hearing = try? c.decodeIfPresent(HearingProfile.self, forKey: .hearing)
        prefs = (try? c.decodeIfPresent(Prefs.self, forKey: .prefs)) ?? Prefs()
        artistMacros = (try? c.decodeIfPresent([String: Macros].self, forKey: .artistMacros)) ?? [:]
        genreCache = try c.decodeIfPresent([String: String].self, forKey: .genreCache) ?? [:]
    }
}
