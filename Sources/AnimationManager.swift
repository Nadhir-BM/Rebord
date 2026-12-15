// AnimationManager — one place for every curve and timing in Rebord.
//
// The values come straight from the other apps, so the motion is the same, not an approximation:
//   • DualStream (StudioWorkspaceView / UpdatePromptOverlay): spring(response 0.45, damping 0.86) for things
//     that arrive, easeOut 0.20–0.25 s for fades and panels, a slow breathing glow (easeInOut 1.6 s).
//   • MyLaunch (TutorialMotion): the tutorial's cover → move → uncover choreography.
//
// The HTML parts of Rebord (tabs, notes, Settings) use web/motion.css, which holds these same curves:
// each SwiftUI spring there is sampled into a CSS linear() curve (see Motion.cssLinear).

import SwiftUI

enum Motion {
    // MARK: DualStream
    /// Cards and rows arriving, the update window's content changing state.
    static let spring = Animation.spring(response: 0.45, dampingFraction: 0.86)
    /// Opening / closing an overlay (the update prompt).
    static let overlay = Animation.easeOut(duration: 0.25)
    /// Dismissing, small toggles.
    static let dismiss = Animation.easeOut(duration: 0.2)
    static let toggle = Animation.easeInOut(duration: 0.2)
    static let quick = Animation.easeOut(duration: 0.15)
    /// The halo behind the update icon breathes, like DualStream's verified badge.
    static let breathe = Animation.easeInOut(duration: 1.6).repeatForever(autoreverses: true)
    static let rowTransition = AnyTransition.opacity.combined(with: .scale(scale: 0.96))

    // MARK: MyLaunch tutorial (TutorialMotion, unchanged)
    enum Tutorial {
        static let move = Animation.spring(response: 0.46, dampingFraction: 0.95)
        static let travelDuration = Duration.milliseconds(440)
        static let cover = Animation.easeOut(duration: 0.08)
        static let coverDuration = Duration.milliseconds(100)
        static let uncover = Animation.easeOut(duration: 0.22)
        static let content = Animation.easeInOut(duration: 0.24)
        static let exit = Animation.easeOut(duration: 0.08)
        static let reduced = AnyTransition.opacity.animation(.easeInOut(duration: 0.15))

        static func text(delay: Double, reduceMotion: Bool) -> AnyTransition {
            guard !reduceMotion else { return reduced }
            return .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 8)).animation(.easeOut(duration: 0.24).delay(delay)),
                removal: .opacity.animation(exit))
        }
        static func swap(reduceMotion: Bool) -> AnyTransition {
            guard !reduceMotion else { return .identity }
            return .asymmetric(
                insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.10)),
                removal: .opacity.animation(.easeOut(duration: 0.09)))
        }
        static func card(reduceMotion: Bool) -> AnyTransition {
            guard !reduceMotion else { return reduced }
            return .asymmetric(
                insertion: .opacity.combined(with: .scale(scale: 0.97)).animation(.easeOut(duration: 0.30)),
                removal: .opacity.animation(exit))
        }
    }

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// A SwiftUI spring sampled into a CSS `linear()` curve, with the time it takes to settle.
    /// Used to write web/motion.css; kept here so the two can be checked against each other.
    static func cssLinear(response: Double, damping: Double, samples: Int = 40) -> (seconds: Double, curve: String) {
        let w0 = 2 * Double.pi / response
        let wd = w0 * (1 - damping * damping).squareRoot()
        func x(_ t: Double) -> Double {
            damping < 1 ? 1 - exp(-damping * w0 * t) * (cos(wd * t) + (damping * w0 / wd) * sin(wd * t))
                        : 1 - exp(-w0 * t) * (1 + w0 * t)
        }
        var settle = 0.0, t = 0.0
        while t < 5 { if abs(1 - x(t)) > 0.001 { settle = t }; t += 0.001 }
        settle += 0.01
        let pts = (0...samples).map { i in i == samples ? "1" : String(format: "%.4g", x(settle * Double(i) / Double(samples))) }
        return (settle, "linear(" + pts.joined(separator: ", ") + ")")
    }
}

/// MyLaunch's TutorialButtonStyle: the same discreet reaction for every button (hover, press).
struct MotionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { MotionButtonBody(configuration: configuration) }
    private struct MotionButtonBody: View {
        let configuration: Configuration
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let pressed = configuration.isPressed
            configuration.label
                .contentShape(Rectangle())
                .opacity(pressed ? 0.78 : (hovered && enabled ? 0.9 : 1))
                .scaleEffect(pressed && !Motion.reduceMotion ? 0.975 : 1)
                .animation(.easeOut(duration: pressed ? 0.08 : 0.18), value: pressed)
                .animation(.easeOut(duration: 0.15), value: hovered)
                .onHover { hovered = $0 }
        }
    }
}

/// MyLaunch's TutorialNudge: a few gentle back-and-forths when a step arrives, then still.
struct MotionNudge: ViewModifier {
    let travel: CGSize
    let isActive: Bool
    @State private var shifted = false
    func body(content: Content) -> some View {
        content
            .offset(shifted ? travel : .zero)
            .task(id: isActive) {
                guard isActive, !Motion.reduceMotion else { shifted = false; return }
                try? await Task.sleep(for: .milliseconds(700))
                for _ in 0..<3 {
                    for s in [true, false] {
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeInOut(duration: 0.55)) { shifted = s }
                        try? await Task.sleep(for: .milliseconds(550))
                    }
                }
            }
    }
}
