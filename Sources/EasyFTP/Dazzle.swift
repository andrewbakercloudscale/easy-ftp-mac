import AppKit
import EasyFTPCore
import SwiftUI

// "Be Dazzled": a dark theme with a moving aurora behind the window, neon gradient buttons,
// rainbow progress bars and a sparkle burst when a batch finishes. Text keeps full contrast:
// every surface that carries text sits on a dark glass layer, never on the bright colours.
// Reduce Motion freezes the aurora and turns the sparkles off.

enum Dazzle {
    static let palette: [Color] = [
        Color(red: 1.00, green: 0.22, blue: 0.62),   // hot pink
        Color(red: 0.62, green: 0.30, blue: 1.00),   // violet
        Color(red: 0.20, green: 0.55, blue: 1.00),   // electric blue
        Color(red: 0.10, green: 0.90, blue: 0.85),   // cyan
        Color(red: 0.55, green: 1.00, blue: 0.35),   // lime
        Color(red: 1.00, green: 0.80, blue: 0.20),   // gold
    ]
    static let accent = Color(red: 1.00, green: 0.30, blue: 0.70)
    static var rainbow: [Color] { palette + [palette[0]] }
    /// The dark glass that text sits on.
    static let glass = Color(red: 0.05, green: 0.04, blue: 0.10).opacity(0.72)
}

private struct DazzledKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var dazzled: Bool {
        get { self[DazzledKey.self] }
        set { self[DazzledKey.self] = newValue }
    }
}

/// Applies the chosen appearance to every window (main, Settings, Log, About), not just one view.
@MainActor
enum AppearanceSync {
    static func apply() {
        let mode = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: Pref.appearance) ?? "") ?? .system
        switch mode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark, .dazzle: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Whether decorative motion should run: only while the app is frontmost and one of its windows
/// is on screen. A drifting aurora behind a window nobody is looking at is pure wasted CPU.
@MainActor @Observable
final class MotionGate {
    static let shared = MotionGate()
    private(set) var live = true
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                                          NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                                          NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                                          NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification]
        for n in names {
            observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MotionGate.shared.update() }
            })
        }
        update()
    }

    func update() {
        let visible = NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
        let now = NSApp.isActive && !NSApp.isHidden && visible
        if now != live { live = now }
    }
}

/// Soft colour blobs drifting over near-black.
struct AuroraBackground: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(Pref.dazzleAlwaysAnimate) private var alwaysAnimate = false
    private var reduceMotion: Bool { systemReduceMotion && !alwaysAnimate }
    private var gate = MotionGate.shared

    var body: some View {
        // The blobs drift a few points a second, so 12 frames a second looks the same as 60.
        TimelineView(.animation(minimumInterval: 1.0 / 12, paused: reduceMotion || !gate.live)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            Canvas(opaque: true, rendersAsynchronously: true) { g, size in
                g.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.03, green: 0.02, blue: 0.07)))
                let blobs = Dazzle.palette.count
                for i in 0..<blobs {
                    let phase = Double(i) * 1.7
                    let x = size.width * (0.5 + 0.42 * sin(t * 0.07 + phase))
                    let y = size.height * (0.5 + 0.40 * cos(t * 0.05 + phase * 1.3))
                    let r = max(size.width, size.height) * (0.32 + 0.08 * sin(t * 0.11 + phase))
                    let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                    g.fill(Path(ellipseIn: rect),
                           with: .radialGradient(Gradient(colors: [Dazzle.palette[i].opacity(0.5), .clear]),
                                                 center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A slowly turning rainbow outline.
struct RainbowStroke: View {
    var cornerRadius: CGFloat = 8
    var lineWidth: CGFloat = 1.5
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(Pref.dazzleAlwaysAnimate) private var alwaysAnimate = false
    private var reduceMotion: Bool { systemReduceMotion && !alwaysAnimate }

    private var gate = MotionGate.shared

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: reduceMotion || !gate.live)) { ctx in
            let angle = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate * 40
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(AngularGradient(colors: Dazzle.rainbow, center: .center, angle: .degrees(angle)), lineWidth: lineWidth)
        }
        .allowsHitTesting(false)
    }
}

/// A rainbow bar with a travelling shine.
struct DazzleProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        DazzleBar(fraction: configuration.fractionCompleted)
    }

    private struct DazzleBar: View {
        let fraction: Double?
        @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(Pref.dazzleAlwaysAnimate) private var alwaysAnimate = false
    private var reduceMotion: Bool { systemReduceMotion && !alwaysAnimate }
        private var gate = MotionGate.shared

        var body: some View {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || !gate.live)) { ctx in
                let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
                GeometryReader { geo in
                    let w = geo.size.width
                    let f = fraction ?? 0.3
                    let x0 = fraction == nil ? (t.truncatingRemainder(dividingBy: 1.4) / 1.4) * (w * 1.3) - w * 0.3 : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(LinearGradient(colors: Dazzle.palette, startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(6, w * f))
                            .offset(x: x0)
                            .shadow(color: Dazzle.accent.opacity(0.7), radius: 4)
                            .overlay(alignment: .leading) {
                                // the shine
                                let s = (t.truncatingRemainder(dividingBy: 1.6) / 1.6) * w * f
                                Capsule().fill(Color.white.opacity(0.55)).frame(width: 18).blur(radius: 3).offset(x: x0 + s - 9)
                                    .opacity(reduceMotion ? 0 : 1)
                            }
                            .clipShape(Capsule())
                    }
                }
            }
            .frame(height: 6)
            .accessibilityElement()
            .accessibilityValue(fraction.map { "\(Int($0 * 100)) percent" } ?? "In progress")
        }
    }
}

/// Uses the rainbow bar when dazzled, the system bar otherwise.
struct HouseProgress: View {
    let fraction: Double?
    @Environment(\.dazzled) private var dazzled

    var body: some View {
        if dazzled {
            if let fraction { ProgressView(value: fraction).progressViewStyle(DazzleProgressStyle()) }
            else { ProgressView().progressViewStyle(DazzleProgressStyle()) }
        } else {
            if let fraction { ProgressView(value: fraction).progressViewStyle(.linear) }
            else { ProgressView().progressViewStyle(.linear) }
        }
    }
}

/// A burst of sparkles, fired by bumping `trigger`.
struct SparkleBurst: View {
    let trigger: Int
    @State private var started: Date?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(Pref.dazzleAlwaysAnimate) private var alwaysAnimate = false
    private var reduceMotion: Bool { systemReduceMotion && !alwaysAnimate }
    private static let duration = 1.6
    private static let particles: [(angle: Double, speed: Double, size: Double, color: Int, spin: Double)] = (0..<70).map { i in
        var g = SeededGenerator(seed: UInt64(i) &* 2_654_435_761 &+ 1)
        return (Double.random(in: 0..<(2 * .pi), using: &g), Double.random(in: 120...420, using: &g),
                Double.random(in: 5...12, using: &g), Int.random(in: 0..<Dazzle.palette.count, using: &g), Double.random(in: -6...6, using: &g))
    }

    var body: some View {
        TimelineView(.animation(paused: started == nil)) { ctx in
            Canvas { g, size in
                guard let started else { return }
                let e = ctx.date.timeIntervalSince(started)
                guard e < Self.duration else { return }
                let origin = CGPoint(x: size.width * 0.5, y: size.height * 0.42)
                let fade = 1 - e / Self.duration
                for p in Self.particles {
                    let d = p.speed * e
                    let x = origin.x + cos(p.angle) * d
                    let y = origin.y + sin(p.angle) * d + 260 * e * e   // a little gravity
                    var c = g
                    c.opacity = fade
                    c.translateBy(x: x, y: y)
                    c.rotate(by: .radians(p.spin * e))
                    c.fill(star(size: p.size), with: .color(Dazzle.palette[p.color]))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: trigger) { _, _ in
            guard !reduceMotion else { return }
            started = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration + 0.1) { started = nil }
        }
    }

    private func star(size s: Double) -> Path {
        var p = Path()
        for i in 0..<8 {
            let r = i.isMultiple(of: 2) ? s : s * 0.38
            let a = Double(i) * .pi / 4
            let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Repeatable randomness, so the sparkle pattern is the same every time.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}

extension View {
    /// The surface a file list or queue sits on: the usual background, or dark glass over the
    /// aurora when dazzled.
    func paneSurface(_ dazzled: Bool, normal: Color) -> some View {
        background(dazzled ? Dazzle.glass : normal)
    }
}
