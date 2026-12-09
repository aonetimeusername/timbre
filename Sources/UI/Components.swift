import SwiftUI

// Small building blocks shared by the menu bar panel and the window.

extension Color {
    /// The app's colour: between the two ends of the icon gradient. Reads on light and dark.
    static let brand = Color(red: 0.93, green: 0.33, blue: 0.42)
}

struct Card<Content: View>: View {
    var padding: CGFloat = 12
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.6)))
    }
}

struct AppGlyph: View {
    var size: CGFloat = 28
    var dimmed = false
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: dimmed ? [.gray.opacity(0.7), .gray.opacity(0.5)] : [Color(red: 0.98, green: 0.45, blue: 0.32), Color(red: 0.86, green: 0.22, blue: 0.50)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "waveform")
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

struct Pill: View {
    let text: String
    var symbol: String?
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.brand.opacity(0.14)))
        .foregroundStyle(Color.brand)
    }
}

/// Wraps children onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > width { x = 0; y += row + spacing; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
        }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}

/// A row with an icon, a label, a slider and its value. `bipolar` sliders go -1...1 around a centre mark.
struct MacroRow: View {
    let symbol: String
    let title: String
    @Binding var value: Double
    var bipolar = false
    /// Overrides the 0…1 (or −1…1 when bipolar) range.
    var range: ClosedRange<Double>?
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 12))
                .frame(width: 78, alignment: .leading)
            Slider(value: $value, in: range ?? (bipolar ? -1...1 : 0...1))
                .controlSize(.small)
            Text(label)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
    private var label: String {
        let p = Int((value * 100).rounded())
        if bipolar { return p > 0 ? "+\(p)" : "\(p)" }
        return "\(p)"
    }
}

/// Press-and-hold control (the hearing test, compare). Reports press state continuously.
struct HoldButton<Label: View>: View {
    @Binding var pressed: Bool
    var prominent = false
    @ViewBuilder var label: Label
    var body: some View {
        label
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(pressed ? Color.brand : (prominent ? Color.brand.opacity(0.18) : Color.secondary.opacity(0.14)))
            )
            .foregroundStyle(pressed ? Color.white : Color.primary)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressed { pressed = true } }
                .onEnded { _ in pressed = false })
    }
}

/// Vertical slider (manual EQ), drawn in SwiftUI.
struct VerticalSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -12...12
    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let t = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let zero = (0 - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.secondary.opacity(0.18)).frame(width: 4)
                Rectangle()
                    .fill(Color.brand)
                    .frame(width: 4, height: abs(t - zero) * h)
                    .offset(y: -min(t, zero) * h)
                Circle()
                    .fill(Color(nsColor: .controlColor))
                    .overlay(Circle().stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .frame(width: 14, height: 14)
                    .offset(y: -t * h + 7)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let y = min(max(g.location.y, 0), h)
                let v = range.upperBound - Double(y / h) * (range.upperBound - range.lowerBound)
                value = (v * 2).rounded() / 2
            })
            .onTapGesture(count: 2) { value = 0 }
        }
    }
}

extension View {
    /// Section header used in the window.
    func sectionTitle() -> some View { self.font(.system(size: 13, weight: .semibold)) }
}

/// Reports whether the hosting window is actually on screen (menu bar panels don't always send onAppear /
/// onDisappear on every open and close).
struct WindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> NSView { Probe(changed: changed) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        let changed: (Bool) -> Void
        private var tokens: [NSObjectProtocol] = []
        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let w = window else { changed(false); return }
            let report = { [weak self, weak w] in
                guard let self, let w else { return }
                self.changed(w.isVisible && w.occlusionState.contains(.visible))
            }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { _ in report() })
            }
            report()
        }

        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}

// MARK: switches in snapshots

private struct SnapshotRenderingKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while a view is drawn off screen for a picture (`--snapshot`).
    var snapshotRendering: Bool {
        get { self[SnapshotRenderingKey.self] }
        set { self[SnapshotRenderingKey.self] = newValue }
    }
}

/// The app's switch: the native one. Off screen macOS draws native switches as in an inactive app (grey), so for
/// pictures the same switch is laid out invisibly and drawn over in the colour it has on screen.
struct AppSwitch: ToggleStyle {
    @Environment(\.snapshotRendering) private var snapshot

    func makeBody(configuration: Configuration) -> some View {
        if snapshot {
            HStack(spacing: 8) {
                configuration.label
                Toggle("", isOn: configuration.$isOn)
                    .toggleStyle(.switch).labelsHidden()
                    .opacity(0)
                    .overlay { Drawn(isOn: configuration.isOn) }
            }
        } else {
            Toggle(configuration).toggleStyle(.switch)
        }
    }

    private struct Drawn: View {
        let isOn: Bool
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            GeometryReader { g in
                let h = g.size.height, inset = max(1.5, h * 0.09)
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? Color.brand : Color.primary.opacity(scheme == .dark ? 0.22 : 0.12))
                    Circle().fill(.white)
                        .shadow(color: .black.opacity(0.25), radius: 0.8, y: 0.5)
                        .padding(inset)
                        .frame(width: h, height: h)
                }
            }
        }
    }
}
