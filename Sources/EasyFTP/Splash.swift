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

/// Shown once per launch, not every time the main window is rebuilt.
@MainActor
enum SplashState {
    static var shown = false
}
