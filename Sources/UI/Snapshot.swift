import AppKit
import SwiftUI

/// Offscreen PNGs of the UI (`Timbre --snapshot dir [scene]`). Nothing is ever shown on screen: the app runs with
/// the .prohibited activation policy and the hosting window is never ordered in.
enum SnapshotRunner {
    struct Scene {
        let name: String
        let width: CGFloat
        let height: CGFloat?        // nil: fitting height
        let view: () -> AnyView
    }

    static func run(_ args: [String]) -> Int32 {
        guard let dir = args.first else {
            print("usage: --snapshot dir [name-filter] [--method host|renderer] [--scale 2|3]  (scale: pixels per point, default 2)")
            return 2
        }
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        let options: Set<String> = ["--method", "--scale"]
        let filter = args.indices.dropFirst().first { i in
            !args[i].hasPrefix("--") && !options.contains(args[i - 1])
        }.map { args[$0] }
        let method = option("--method") ?? "host"
        guard let scale = Double(option("--scale") ?? "2"), (1...4).contains(scale) else { print("! --scale takes 1 to 4"); return 2 }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        HRIR.installScene()            // so the composer knows the scene can run and shows its badge
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var count = 0
        for scene in SnapshotScenes.all where filter == nil || scene.name.contains(filter!) {
            for dark in [false, true] {
                let path = (dir as NSString).appendingPathComponent("\(scene.name)-\(dark ? "dark" : "light").png")
                let ok = method == "renderer" ? renderWithImageRenderer(scene, dark: dark, path: path, scale: scale)
                                              : renderWithHostingView(scene, dark: dark, path: path, scale: scale)
                print(ok ? "wrote \(path)" : "FAILED \(path)")
                if ok { count += 1 }
            }
        }
        return count > 0 ? 0 : 1
    }

    private static func renderWithHostingView(_ scene: Scene, dark: Bool, path: String, scale: Double) -> Bool {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let root = scene.view()
            .frame(width: scene.width)
            .frame(height: scene.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.controlActiveState, .key)        // drawn as in a key window: switches in colour, not grey
            .environment(\.snapshotRendering, true)        // AppSwitch draws its on-screen colour
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        let window = SnapshotWindow(contentRect: NSRect(x: -10000, y: -10000, width: scene.width, height: scene.height ?? 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = host
        var size = host.fittingSize
        size.width = scene.width
        if let h = scene.height { size.height = h }
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()
        let b = host.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((b.width * scale).rounded()),
                                         pixelsHigh: Int((b.height * scale).rounded()), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return false }
        rep.size = b.size
        appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }

    private static func renderWithImageRenderer(_ scene: Scene, dark: Bool, path: String, scale: Double) -> Bool {
        var result = false
        MainActor.assumeIsolated {
            let root = scene.view().frame(width: scene.width).frame(height: scene.height)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)
            let r = ImageRenderer(content: root)
            r.scale = scale
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let data = rep.representation(using: .png, properties: [:]) {
                result = (try? data.write(to: URL(fileURLWithPath: path))) != nil
            }
        }
        return result
    }
}

/// Pretends to be the key window so controls draw in their active colours. Never ordered on screen.
private final class SnapshotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}
