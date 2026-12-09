import Foundation
import IOKit

/// Which Mac this is, for the character of its built-in speakers.
enum MacModel {
    /// Marketing name on Apple silicon ("MacBook Pro (14-inch, Nov 2023)"), the model identifier otherwise.
    static let name: String = productName() ?? sysctlModel() ?? "Mac"

    enum LaptopSpeakers: String {
        case large   // woofers that play real bass: 14- and 16-inch MacBook Pro, 15-inch MacBook Air
        case small   // everything else: their bass has to be suggested with harmonics
    }

    static let laptopSpeakers: LaptopSpeakers = classify(name)

    /// Rough distance between the built-in speakers, metres (from the screen size in the name).
    static func speakerSpacing(_ name: String) -> Double {
        let n = name.lowercased()
        if n.contains("16-inch") { return 0.31 }
        if n.contains("15-inch") { return 0.29 }
        if n.contains("13-inch") || n.contains("macbook air") { return 0.25 }
        return 0.27
    }

    /// How much longer the path from a speaker to the far ear is than to the near one, microseconds, for a listener
    /// half a metre in front of the screen (ears 17.5 cm apart). The widener cancels crosstalk with this delay.
    static func crosstalkDelayUs(spacing: Double, distance: Double = 0.5) -> Double {
        let half = spacing / 2, ear = 0.0875
        let far = (distance * distance + (half + ear) * (half + ear)).squareRoot()
        let near = (distance * distance + (half - ear) * (half - ear)).squareRoot()
        return (far - near) / 343 * 1e6
    }

    static let crosstalkDelayUs = crosstalkDelayUs(spacing: speakerSpacing(name))

    static func classify(_ name: String) -> LaptopSpeakers {
        let n = name.lowercased()
        if n.contains("macbook pro") && (n.contains("14-inch") || n.contains("16-inch")) { return .large }
        if n.contains("macbook air") && n.contains("15-inch") { return .large }
        return .small
    }

    private static func productName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let cf = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue(), let data = cf as? Data else { return nil }
        let s = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return s.isEmpty ? nil : s
    }

    private static func sysctlModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
}
