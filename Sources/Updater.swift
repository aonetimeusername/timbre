import Foundation

/// Asks GitHub once a day whether a newer release exists. Sends nothing but the request itself;
/// installing stays manual (download the new DMG).
final class Updater: ObservableObject {
    static let repository = "aonetimeusername/timbre"
    static let releasesPage = URL(string: "https://github.com/\(repository)/releases/latest")!

    struct Release: Equatable {
        let version: String
        let page: URL
    }

    @Published private(set) var available: Release?
    @Published private(set) var lastResult = ""

    private let lastCheckKey = "lastUpdateCheck"
    private var checking = false

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        guard Date().timeIntervalSince1970 - last > 24 * 3600 else { return }
        check()
    }

    func check(manual: Bool = false) {
        guard !checking else { return }
        checking = true
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Timbre/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            var found: Release?
            var note = ""
            if let data, (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = json["tag_name"] as? String {
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                let page = (json["html_url"] as? String).flatMap(URL.init(string:))
                    .flatMap { $0.scheme == "https" && $0.host == "github.com" ? $0 : nil } ?? Self.releasesPage
                if Self.isNewer(version, than: Self.currentVersion) {
                    found = Release(version: version, page: page)
                } else {
                    note = tr("You have the latest version", "У вас последняя версия")
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: self.lastCheckKey)
            } else {
                note = tr("Couldn't reach GitHub", "GitHub не ответил")
                Log.write("update check failed: \(error?.localizedDescription ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")")
            }
            DispatchQueue.main.async {
                self.checking = false
                self.available = found
                self.lastResult = manual ? note : ""
            }
        }.resume()
    }

    /// "1.10" is newer than "1.9"; missing parts count as 0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}
