import Foundation

/// English for everyone, Russian when the Mac's first preferred language is Russian.
/// Both texts sit side by side at the call site. TIMBRE_LANG=en|ru forces one (screenshots, tests).
enum L10n {
    static let isRussian: Bool = {
        if let forced = ProcessInfo.processInfo.environment["TIMBRE_LANG"] { return forced == "ru" }
        return (Locale.preferredLanguages.first ?? "en").hasPrefix("ru")
    }()
}

@inline(__always)
func tr(_ en: String, _ ru: String) -> String { L10n.isRussian ? ru : en }

extension L10n {
    /// Dates in the app's language (the system region may differ from it).
    static let locale = Locale(identifier: isRussian ? "ru_RU" : (Locale.current.language.languageCode?.identifier == "en" ? Locale.current.identifier : "en_US"))

    static func date(_ d: Date, time: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.dateStyle = .medium
        f.timeStyle = time ? .short : .none
        return f.string(from: d)
    }
}
