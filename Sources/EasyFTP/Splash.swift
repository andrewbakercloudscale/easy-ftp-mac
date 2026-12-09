import AppKit
import SwiftUI

/// The launch splash: the icon drops in with a spring, a ring of light sweeps round it, the
/// name and tagline rise in, and the whole card fades away about 1.6 s later. It never blocks
/// input for long: a click dismisses it at once. Reduce Motion gives a plain fade.
struct SplashView: View {
    let onFinish: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(Pref.dazzleAlwaysAnimate) private var alwaysAnimate = false
    private var reduceMotion: Bool { systemReduceMotion && !alwaysAnimate }
    @Environment(\.dazzled) private var dazzled
    @State private var iconIn = false
    @State private var textIn = false
    @State private var ring: Double = 0
    @State private var leaving = false

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2"
    }

    var body: some View {
        if dazzled && !reduceMotion {
            DazzleSplash(version: version, onFinish: onFinish)
        } else {
            plain
        }
    }

    private var plain: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial)
            if dazzled { AuroraBackground().opacity(0.9) }
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .trim(from: 0, to: ring)
                        .stroke(AngularGradient(colors: dazzled ? Dazzle.rainbow : [.accentColor.opacity(0.1), .accentColor, .teal, .accentColor.opacity(0.1)],
                                                center: .center),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 168, height: 168)
                        .shadow(color: (dazzled ? Dazzle.accent : .accentColor).opacity(0.6), radius: 8)
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 128, height: 128)
                        .shadow(color: .black.opacity(0.3), radius: 10, y: 6)
                        .scaleEffect(iconIn ? 1 : (reduceMotion ? 1 : 0.4))
                        .rotationEffect(.degrees(iconIn || reduceMotion ? 0 : -25))
                        .opacity(iconIn ? 1 : 0)
                }
                VStack(spacing: 6) {
                    Text("CloudScale Easy FTP")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                    Text("SFTP · SCP · FTPS — safe transfers, two panes")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Version \(version)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                .offset(y: textIn || reduceMotion ? 0 : 14)
                .opacity(textIn ? 1 : 0)
            }
            .scaleEffect(leaving && !reduceMotion ? 1.06 : 1)
        }
        .opacity(leaving ? 0 : 1)
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("CloudScale Easy FTP is starting")
        .task {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.62)) { iconIn = true }
            withAnimation(.easeInOut(duration: reduceMotion ? 0 : 1.1)) { ring = 1 }
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 50 : 300))
            withAnimation(.easeOut(duration: 0.45)) { textIn = true }
            try? await Task.sleep(for: .milliseconds(1300))
            finish()
        }
    }

    private func finish() {
        guard !leaving else { return }
        withAnimation(.easeIn(duration: 0.35)) { leaving = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onFinish() }
    }
}

/// Be Dazzled's launch, about three seconds: a warp-speed starfield rushes out of the centre,
/// the icon spins in on its axis and lands with a white flash, rainbow shockwaves and a burst of
/// stars, two neon rings orbit it, fireworks go off around it, and the name shimmers in rainbow.
/// Text stays white on a dark glass card so it reads on every frame. A click ends it at once.
struct DazzleSplash: View {
    let version: String
    let onFinish: () -> Void
    @State private var start = Date()
    @State private var leaving = false
    private static let length = 3.1
    private static let impact = 0.85

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSince(start)
            ZStack {
                Color(red: 0.02, green: 0.01, blue: 0.06)
                AuroraBackground().opacity(min(1, t / 0.8))
                Canvas { g, size in DazzleSplashFX.draw(g, size: size, t: t, impact: Self.impact) }
                    .blendMode(.plusLighter)
                    .allowsHitTesting(false)
                VStack(spacing: 22) {
                    icon(t)
                    title(t)
                }
                // The white flash at impact.
                RadialGradient(colors: [.white, .white.opacity(0)], center: .center, startRadius: 0, endRadius: 520)
                    .opacity(flash(t))
                    .allowsHitTesting(false)
            }
            .scaleEffect(leaving ? 1.12 : 1)
            .opacity(leaving ? 0 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("CloudScale Easy FTP is starting")
        .task {
            start = Date()
            try? await Task.sleep(for: .seconds(Self.length))
            finish()
        }
    }

    private func flash(_ t: Double) -> Double {
        let d = t - Self.impact
        guard d > -0.05 else { return 0 }
        return max(0, 0.85 - d * 2.6)
    }

    private func icon(_ t: Double) -> some View {
        // Flies in from far away, spinning twice on its vertical axis, and lands at `impact`.
        let p = min(1, max(0, t / Self.impact))
        let ease = 1 - pow(1 - p, 3)
        let landed = t >= Self.impact
        let bounce = landed ? 1 + 0.12 * exp(-(t - Self.impact) * 7) * cos((t - Self.impact) * 26) : 0.05 + 0.95 * ease
        let pulse = landed ? 0.55 + 0.45 * sin(t * 6) : 0.3
        return ZStack {
            ForEach(0..<2) { i in
                Circle()
                    .trim(from: 0, to: 0.72)
                    .stroke(AngularGradient(colors: Dazzle.rainbow, center: .center),
                            style: StrokeStyle(lineWidth: i == 0 ? 5 : 3, lineCap: .round, dash: i == 0 ? [] : [2, 9]))
                    .frame(width: i == 0 ? 188 : 222, height: i == 0 ? 188 : 222)
                    .rotationEffect(.degrees((i == 0 ? 1 : -1.6) * t * 240))
                    .shadow(color: Dazzle.palette[i == 0 ? 0 : 3], radius: 10)
                    .shadow(color: Dazzle.palette[i == 0 ? 1 : 4], radius: 22)
                    .opacity(min(1, max(0, (t - 0.25) * 2.5)))
            }
            Circle()
                .fill(RadialGradient(colors: [Dazzle.accent.opacity(0.75), .clear], center: .center, startRadius: 10, endRadius: 140))
                .frame(width: 280, height: 280)
                .opacity(pulse)
                .blendMode(.plusLighter)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 136, height: 136)
                .shadow(color: Dazzle.palette[3].opacity(0.9), radius: 18)
                .shadow(color: .black.opacity(0.5), radius: 12, y: 8)
                .rotation3DEffect(.degrees(landed ? 0 : (1 - ease) * 720), axis: (x: 0, y: 1, z: 0.15), perspective: 0.6)
                .scaleEffect(bounce)
                .opacity(min(1, t / 0.2))
        }
        .frame(width: 240, height: 240)
    }

    private func title(_ t: Double) -> some View {
        let appear = min(1, max(0, (t - Self.impact - 0.1) / 0.45))
        let sweep = (t - Self.impact) * 0.9
        return VStack(spacing: 6) {
            Text("CloudScale Easy FTP")
                .font(.system(size: 34, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
                .overlay {
                    // A rainbow shimmer passing over white letters.
                    LinearGradient(colors: [.clear] + Dazzle.palette + [.clear],
                                   startPoint: UnitPoint(x: sweep * 2 - 1.2, y: 0.5),
                                   endPoint: UnitPoint(x: sweep * 2 - 0.2, y: 0.5))
                        .mask(Text("CloudScale Easy FTP").font(.system(size: 34, weight: .heavy, design: .rounded)))
                        .blendMode(.plusLighter)
                }
                .shadow(color: Dazzle.accent.opacity(0.9), radius: 14)
            Text("SFTP · SCP · FTPS — safe transfers, two panes")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
            Text("Version \(version)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.top, 2)
        }
        .padding(.horizontal, 26).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Dazzle.glass))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(AngularGradient(colors: Dazzle.rainbow, center: .center, angle: .degrees(t * 120)), lineWidth: 1.5))
        .scaleEffect(0.8 + 0.2 * appear)
        .offset(y: (1 - appear) * 30)
        .opacity(appear)
    }

    private func finish() {
        guard !leaving else { return }
        withAnimation(.easeIn(duration: 0.4)) { leaving = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { onFinish() }
    }
}

/// The particle layers of the Dazzle splash, drawn each frame from fixed seeds so every launch
/// plays the same show.
enum DazzleSplashFX {
    private struct Streak { let angle, speed, delay, width: Double; let color: Int }
    private struct Spark { let angle, speed, size, spin: Double; let color: Int }
    private struct Firework { let x, y, time: Double; let color: Int }

    private static let streaks: [Streak] = (0..<160).map { i in
        var g = SeededGenerator(seed: UInt64(i + 1) &* 0x9E3779B97F4A7C15)
        return Streak(angle: .random(in: 0..<(2 * .pi), using: &g), speed: .random(in: 500...1500, using: &g),
                      delay: .random(in: 0...0.7, using: &g), width: .random(in: 1...2.6, using: &g),
                      color: .random(in: 0..<Dazzle.palette.count, using: &g))
    }
    private static let sparks: [Spark] = (0..<140).map { i in
        var g = SeededGenerator(seed: UInt64(i + 7) &* 0xBF58476D1CE4E5B9)
        return Spark(angle: .random(in: 0..<(2 * .pi), using: &g), speed: .random(in: 160...620, using: &g),
                     size: .random(in: 4...11, using: &g), spin: .random(in: -8...8, using: &g),
                     color: .random(in: 0..<Dazzle.palette.count, using: &g))
    }
    private static let fireworks: [Firework] = [
        Firework(x: 0.18, y: 0.26, time: 1.15, color: 0), Firework(x: 0.82, y: 0.24, time: 1.35, color: 3),
        Firework(x: 0.14, y: 0.74, time: 1.6, color: 5), Firework(x: 0.86, y: 0.72, time: 1.8, color: 1),
        Firework(x: 0.5, y: 0.12, time: 2.05, color: 4), Firework(x: 0.32, y: 0.88, time: 2.25, color: 2),
        Firework(x: 0.68, y: 0.9, time: 2.4, color: 0),
    ]

    static func draw(_ g: GraphicsContext, size: CGSize, t: Double, impact: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2 - 40)
        let reach = hypot(size.width, size.height) / 2

        // 1. Warp-speed streaks rushing out of the centre until just after impact.
        for s in streaks {
            let e = t - s.delay
            guard e > 0, t < impact + 0.5 else { continue }
            let head = min(reach, s.speed * e * e * 1.2)
            let tail = max(0, head - 40 - s.speed * 0.12)
            var p = Path()
            p.move(to: CGPoint(x: c.x + cos(s.angle) * tail, y: c.y + sin(s.angle) * tail))
            p.addLine(to: CGPoint(x: c.x + cos(s.angle) * head, y: c.y + sin(s.angle) * head))
            var gg = g
            gg.opacity = min(1, e * 3) * max(0, 1 - max(0, t - impact) * 2)
            gg.stroke(p, with: .color(Dazzle.palette[s.color]), style: StrokeStyle(lineWidth: s.width, lineCap: .round))
        }

        let d = t - impact
        guard d > 0 else { return }

        // 2. Three rainbow shockwaves.
        for k in 0..<3 {
            let e = d - Double(k) * 0.12
            guard e > 0, e < 1.1 else { continue }
            let r = 90 + e * reach * 1.1
            var gg = g
            gg.opacity = max(0, 1 - e / 1.1)
            gg.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                      with: .color(Dazzle.palette[(k * 2) % Dazzle.palette.count]), lineWidth: 6 - Double(k) * 1.5)
        }

        // 3. The star burst from the icon, with a little gravity.
        if d < 1.9 {
            for s in sparks {
                let dist = s.speed * d * (1 - d * 0.18)
                let x = c.x + cos(s.angle) * dist
                let y = c.y + sin(s.angle) * dist + 140 * d * d
                var gg = g
                gg.opacity = max(0, 1 - d / 1.9)
                gg.translateBy(x: x, y: y)
                gg.rotate(by: .radians(s.spin * d))
                gg.fill(star(s.size), with: .color(Dazzle.palette[s.color]))
            }
        }

        // 4. Fireworks around the edges.
        for (n, f) in fireworks.enumerated() {
            let e = t - f.time
            guard e > 0, e < 1.2 else { continue }
            let o = CGPoint(x: size.width * f.x, y: size.height * f.y)
            let count = 28
            for i in 0..<count {
                let a = Double(i) / Double(count) * 2 * .pi + Double(n)
                let r = 150 * (1 - exp(-e * 4))
                let x = o.x + cos(a) * r
                let y = o.y + sin(a) * r + 60 * e * e
                var gg = g
                gg.opacity = max(0, 1 - e / 1.2)
                let col = Dazzle.palette[(f.color + (i % 3)) % Dazzle.palette.count]
                var trail = Path()
                trail.move(to: CGPoint(x: o.x + cos(a) * r * 0.6, y: o.y + sin(a) * r * 0.6 + 60 * e * e * 0.6))
                trail.addLine(to: CGPoint(x: x, y: y))
                gg.stroke(trail, with: .color(col.opacity(0.55)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                gg.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(.white))
                gg.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(col.opacity(0.6)))
            }
        }
    }

    private static func star(_ s: Double) -> Path {
        var p = Path()
        for i in 0..<10 {
            let r = i.isMultiple(of: 2) ? s : s * 0.4
            let a = Double(i) * .pi / 5 - .pi / 2
            let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Shown once per launch, not every time the main window is rebuilt.
@MainActor
enum SplashState {
    static var shown = false
}
