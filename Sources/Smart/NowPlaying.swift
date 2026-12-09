import AppKit
import Foundation

/// What Spotify / Apple Music are playing, from the notifications they broadcast to every app.
/// No permission and no account needed. Genre: Apple Music tells it; for Spotify an opt-in lookup in the
/// public iTunes Search API (only the artist name is sent).
final class NowPlaying {
    struct Track: Equatable {
        var title: String
        var artist: String
        var album: String
        var app: String          // "Spotify", "Music"
        var genre: String?
        var playing: Bool
        var id: String { "\(app)|\(artist)|\(title)" }
    }

    private(set) var track: Track?

    /// Lowercased bundle id of the player behind `Track.app`.
    static func bundleID(of app: String) -> String? {
        switch app {
        case "Spotify": return "com.spotify.client"
        case "Music": return "com.apple.music"
        default: return nil
        }
    }
    var onChange: ((Track?, _ newTrack: Bool) -> Void)?
    var genreLookup = false
    var genreCache: [String: String] = [:]
    var onGenreCacheChange: (([String: String]) -> Void)?
    private var loggedKeys = Set<String>()
    private var lookups = Set<String>()

    /// The players only broadcast on a change (track, play, pause), so after Timbre starts mid-song it would not
    /// know Spotify is playing until the next track, and auto mode would go by what the classifier hears (an intro
    /// once read as "film" for 36 s). The last state is kept, and taken back at start while that song can still be
    /// playing and its player runs.
    struct Saved: Codable, Equatable {
        var title, artist, album, app: String
        var playing: Bool
        var remaining: Double        // seconds left in the song when it was saved (0: unknown)
        var at: Date
    }
    private static let savedKey = "nowPlayingLast"

    /// A saved state worth taking back: it was playing, its player runs, and the song cannot have ended yet
    /// (unknown length: within 5 minutes).
    static func restorable(_ s: Saved, now: Date, playerRunning: Bool) -> Bool {
        let left = s.remaining > 0 ? s.remaining + 5 : 300
        return s.playing && playerRunning && now.timeIntervalSince(s.at) >= 0 && now.timeIntervalSince(s.at) < left
    }

    func start() {
        if let d = UserDefaults.standard.data(forKey: Self.savedKey), let s = try? JSONDecoder().decode(Saved.self, from: d),
           let b = Self.bundleID(of: s.app),
           Self.restorable(s, now: Date(), playerRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: b).isEmpty) {
            track = Track(title: s.title, artist: s.artist, album: s.album, app: s.app,
                          genre: genreCache[s.artist.lowercased()], playing: true)
            Log.write("now playing: \(s.app) was playing when Timbre started (kept from \(Int(Date().timeIntervalSince(s.at))) s ago)")
            onChange?(track, true)
        }
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: Notification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
            self?.handle(n.userInfo, app: "Spotify")
        }
        center.addObserver(forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] n in
            self?.handle(n.userInfo, app: "Music")
        }
    }

    private func handle(_ info: [AnyHashable: Any]?, app: String) {
        guard let info else { return }
        if !loggedKeys.contains(app) {
            loggedKeys.insert(app)
            Log.write("now playing: first \(app) notification, keys \(info.keys.map { "\($0)" }.sorted())")
        }
        let state = (info["Player State"] as? String) ?? ""
        let title = (info["Name"] as? String) ?? ""
        let artist = (info["Artist"] as? String) ?? ((info["Album Artist"] as? String) ?? "")
        let album = (info["Album"] as? String) ?? ""
        if state == "Stopped" || (title.isEmpty && artist.isEmpty) {
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
            if track?.app == app { track = nil; onChange?(nil, false) }
            return
        }
        // Spotify: "Duration" in ms and "Playback Position" in s; Apple Music: "Total Time" in ms
        let durationMs = (info["Duration"] as? Double) ?? (info["Total Time"] as? Double) ?? 0
        let position = (info["Playback Position"] as? Double) ?? 0
        let saved = Saved(title: title, artist: artist, album: album, app: app, playing: state == "Playing",
                          remaining: durationMs > 0 ? max(durationMs / 1000 - position, 0) : 0, at: Date())
        if let d = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
        var new = Track(title: title, artist: artist, album: album, app: app,
                        genre: (info["Genre"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? genreCache[artist.lowercased()],
                        playing: state == "Playing")
        if new.genre == nil, let old = track, old.artist == artist { new.genre = old.genre }
        let isNew = new.id != track?.id
        track = new
        onChange?(new, isNew)
        if new.genre == nil, genreLookup, !artist.isEmpty { lookupGenre(artist) }
    }

    /// iTunes Search API: public, no key. Sends only the artist name.
    private func lookupGenre(_ artist: String) {
        let key = artist.lowercased()
        guard !lookups.contains(key) else { return }
        lookups.insert(key)
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [URLQueryItem(name: "term", value: artist), URLQueryItem(name: "entity", value: "musicArtist"),
                            URLQueryItem(name: "limit", value: "1")]
        guard let url = comps.url else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]], let genre = results.first?["primaryGenreName"] as? String
            else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.genreCache[key] = genre
                self.onGenreCacheChange?(self.genreCache)
                if var t = self.track, t.artist.lowercased() == key, t.genre == nil {
                    t.genre = genre
                    self.track = t
                    self.onChange?(t, false)
                }
            }
        }.resume()
    }

    /// How a genre wants to be balanced.
    static func style(forGenre genre: String?) -> TonalBalancer.Style {
        guard let g = genre?.lowercased() else { return .balanced }
        let bassy = ["hip", "rap", "trap", "drill", "electronic", "dance", "edm", "house", "techno", "dubstep", "drum", "bass",
                     "reggaeton", "phonk", "grime", "r&b", "hyperpop"]
        let acoustic = ["classical", "jazz", "acoustic", "folk", "soundtrack", "score", "ambient", "singer", "country", "blues",
                        "opera", "piano", "instrumental", "world"]
        if bassy.contains(where: { g.contains($0) }) { return .bassHeavy }
        if acoustic.contains(where: { g.contains($0) }) { return .acoustic }
        return .balanced
    }
}

/// Which kind of app is making the sound (bundle id or executable path).
enum AppHint {
    case music, call, game, video, none

    static func of(bundleID: String?, path: String?) -> AppHint {
        let b = (bundleID ?? "").lowercased(), p = (path ?? "").lowercased()
        let music = ["com.spotify.client", "com.apple.music", "ru.yandex.music", "com.yandex.music", "com.deezer", "com.tidal",
                     "com.soundcloud", "com.vk.music", "com.apple.podcasts"]
        let calls = ["us.zoom.xos", "com.apple.facetime", "ru.keepcoder.telegram", "org.telegram", "com.hnc.discord",
                     "com.microsoft.teams", "com.tinyspeck.slackmacgap", "net.whatsapp.whatsapp", "com.skype"]
        // launchers (Steam, Epic) sit idle with their audio open: only the games themselves count
        let games = ["com.roblox", "com.mojang", "net.minecraft", "com.blizzard",
                     "com.riotgames", "com.isaacmarovitz.whisky", "com.codeweavers.crossover", "uncork", "com.nvidia.gfnpc"]
        let video = ["com.colliderli.iina", "org.videolan.vlc", "com.apple.quicktimeplayerx", "com.apple.tv", "com.firecore.infuse",
                     "com.netflix", "tv.plex"]
        if music.contains(where: { b.hasPrefix($0) }) { return .music }
        if calls.contains(where: { b.hasPrefix($0) }) { return .call }
        // Uncork / Wine / CrossOver games have no bundle id: recognise them by path
        if games.contains(where: { b.hasPrefix($0) }) || p.hasSuffix(".exe") || p.contains("/wine") || p.contains("uncork")
            || p.contains("crossover") || p.contains("steamapps") || p.contains("java") && p.contains("minecraft") { return .game }
        if video.contains(where: { b.hasPrefix($0) }) { return .video }
        return .none
    }
}
