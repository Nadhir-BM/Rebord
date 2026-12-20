// OnboardingManager — Rebord's tutorial, built on MyLaunch's tutorial system (TutorialView / TutorialMotion):
// the same spotlight cut-out, the same "cover → move → uncover" choreography between steps, the same
// description bubble placement, gesture pill with its nudge, and bottom-right bar (progress, Skip, Back, Next).
// Here the light falls on Rebord's real tabs, names and note on the edge of the screen: the overlay reports
// where they are (R.command {type:'tour'} → "tourRects").

import AppKit
import SwiftUI

// MARK: - Steps

struct TourStep: Identifiable, Equatable {
    enum Kind: String { case intro, tabs, names, note, tasks, voice, move, phone, mylaunch, finish }
    let kind: Kind
    let tag: String
    let title: String
    let description: String
    let hint: String
    let gesture: String
    var id: String { kind.rawValue }
    var isCard: Bool { kind == .intro || kind == .phone || kind == .mylaunch || kind == .finish }

    static var all: [TourStep] { [
        TourStep(kind: .intro, tag: L("WELCOME"), title: L("Notes on the edge of your screen"),
                 description: L("Rebord keeps your notes as small tabs on the side of your Mac. Here's how it works, in a minute."),
                 hint: "", gesture: ""),
        TourStep(kind: .tabs, tag: L("THE TABS"), title: L("Your notes live on the side"),
                 description: L("Each coloured tab is a note. They stay on the edge of the screen, above every app, and never get in the way."),
                 hint: L("Settings → General: hide the names until you move to the side."), gesture: L("Move the mouse to the edge")),
        TourStep(kind: .names, tag: L("OPEN A NOTE"), title: L("Touch the side, click a name"),
                 description: L("Move to the edge and every tab shows its name. Click one and its note slides out. “New sticky” adds a note."),
                 hint: L("Or press ⌃⌥N from any app."), gesture: L("Click a name")),
        TourStep(kind: .note, tag: L("WRITE"), title: L("Write without leaving what you're doing"),
                 description: L("Click anywhere in the note and type. It saves by itself. Click outside it, or press Esc, and it tucks back."),
                 hint: L("Click the dot by the name to change its colour."), gesture: L("Click anywhere to write")),
        TourStep(kind: .tasks, tag: L("TASKS & REMINDERS"), title: L("Tick it off, get reminded"),
                 description: L("Add task makes a checkbox, or type [] and a space. Give a task a time, like “tomorrow 5pm”: when it's due, its tab glows until you tick it."),
                 hint: L("Select text to make it bold, or turn lines into bullets."), gesture: L("[] + space")),
        TourStep(kind: .voice, tag: L("VOICE"), title: L("Talk instead of typing"),
                 description: L("Press the mic and talk: your words appear in the note. Your voice is turned into text on your Mac, nothing is recorded."),
                 hint: L("Or hold ⌃⌥Space from any app."), gesture: L("Press the mic")),
        TourStep(kind: .move, tag: L("ANY SIDE"), title: L("Put the tabs where you like"),
                 description: L("Press and hold a tab, then move the tabs anywhere on the screen. Let go and they land on the nearest edge."),
                 hint: L("Settings → General: side, position, and how a note opens."), gesture: L("Press and hold")),
        TourStep(kind: .phone, tag: L("IPHONE & NOTES"), title: L("Your notes on your iPhone too"),
                 description: L("Turn on iPhone sync: your writing goes to Apple Notes and your tasks to Reminders, both ways. Notes tagged #rebord in Apple Notes appear on the side."),
                 hint: L("Settings → iPhone sync."), gesture: ""),
        TourStep(kind: .mylaunch, tag: L("OUR OTHER APP"), title: L("Your notes in MyLaunch"),
                 description: L("MyLaunch shows all your apps on one screen, opened with a three-finger pinch. Your Rebord notes live there too, as widgets: tick a task in one app and it's ticked in the other."),
                 hint: L("Later: Settings → MyLaunch."), gesture: ""),
        TourStep(kind: .finish, tag: L("ALL SET"), title: L("You're ready"),
                 description: L("Your tabs are waiting on the side of the screen. You can see this tutorial again from Settings → Help."),
                 hint: "", gesture: ""),
    ] }
}

/// Where the real Rebord elements are, in the window's coordinates (top-left origin).
final class TourModel: ObservableObject {
    @Published var rects: [String: CGRect] = [:]
}

// MARK: - Spotlight shapes (MyLaunch, unchanged)

private struct SpotlightCutoutShape: Shape {
    var holeRect: CGRect
    var cornerRadius: CGFloat
    var animatableData: AnimatablePair<CGRect.AnimatableData, CGFloat> {
        get { AnimatablePair(holeRect.animatableData, cornerRadius) }
        set { holeRect.animatableData = newValue.first; cornerRadius = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        if holeRect.size.width > 1, holeRect.size.height > 1 {
            let r = max(0, min(cornerRadius, min(holeRect.width, holeRect.height) * 0.5))
            path.addRoundedRect(in: holeRect, cornerSize: CGSize(width: r, height: r), style: .circular)
        }
        return path
    }
}

private struct SpotlightRevealShape: Shape {
    var holeRect: CGRect
    var cornerRadius: CGFloat
    var animatableData: AnimatablePair<CGRect.AnimatableData, CGFloat> {
        get { AnimatablePair(holeRect.animatableData, cornerRadius) }
        set { holeRect.animatableData = newValue.first; cornerRadius = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        guard holeRect.size.width > 1, holeRect.size.height > 1 else { return Path() }
        let r = max(0, min(cornerRadius, min(holeRect.width, holeRect.height) * 0.5))
        return Path(roundedRect: holeRect, cornerSize: CGSize(width: r, height: r), style: .circular)
    }
}

private let tourNavy = Color(red: 14/255, green: 18/255, blue: 32/255)

// MARK: - The tutorial

struct RebordTutorialView: View {
    @ObservedObject var model: TourModel
    let prepare: (TourStep.Kind) -> Void
    let hasMyLaunch: Bool
    let openMyLaunch: () -> Void
    let onDismiss: () -> Void

    private let steps = TourStep.all
    @State private var currentStepIndex = 0      // what the bar shows, at once
    @State private var shownStepIndex = 0        // what the light shows, once covered
    @State private var isCovered = true
    @State private var hasEntered = false
    @State private var leaving = false
    @State private var transitionTask: Task<Void, Never>?
    @State private var sealSpin = false
    @State private var sealGlow = false

    private var reduceMotion: Bool { Motion.reduceMotion }
    private var step: TourStep { steps[min(max(0, shownStepIndex), steps.count - 1)] }

    private func spec(_ kind: TourStep.Kind) -> (rect: CGRect, radius: CGFloat)? {
        func r(_ k: String, pad: CGFloat) -> CGRect? { model.rects[k].map { $0.insetBy(dx: -pad, dy: -pad) } }
        switch kind {
        case .tabs, .move: return r("pills", pad: 10).map { ($0, 14) }
        case .names: return r("peek", pad: 10).map { ($0, 18) }
        case .note: return r("card", pad: 8).map { ($0, 22) }
        case .tasks: return r("tools", pad: 8).map { ($0, 12) }
        case .voice: return r("mic", pad: 12).map { ($0, 40) }
        case .intro, .phone, .mylaunch, .finish: return nil
        }
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let s = spec(step.kind)
            let target = s?.rect ?? CGRect(x: size.width * 0.5 - 2, y: size.height * 0.5 - 2, width: 4, height: 4)
            let opensWide = !hasEntered && !reduceMotion && s != nil
            let hole = leaving ? CGRect(x: target.midX - 1, y: target.midY - 1, width: 2, height: 2)
                               : (opensWide ? target.insetBy(dx: -36, dy: -36) : target)
            let radius = s?.radius ?? 22

            ZStack(alignment: .topLeading) {
                // 1. Blur and dim around the light (the material never changes, only its mask moves)
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    Color.black.opacity(step.isCard ? 0.46 : 0.40)
                }
                .frame(width: size.width, height: size.height)
                .mask { SpotlightCutoutShape(holeRect: hole, cornerRadius: radius).fill(style: FillStyle(eoFill: true)) }
                .allowsHitTesting(false)

                // clicks don't reach the apps (or the tabs) under the tutorial
                Color.black.opacity(0.001).frame(width: size.width, height: size.height).contentShape(Rectangle()).onTapGesture {}

                // 2. The light: opaque while it travels, then outlined
                SpotlightRevealShape(holeRect: hole, cornerRadius: radius)
                    .fill(tourNavy).opacity(isCovered || step.isCard ? 1 : 0).allowsHitTesting(false)
                SpotlightRevealShape(holeRect: hole, cornerRadius: radius)
                    .stroke(Color.white.opacity(0.94), lineWidth: 2)
                    .opacity(hasEntered && !step.isCard && !leaving ? 1 : 0).allowsHitTesting(false)

                // 3. Texts wait for the light to arrive and uncover
                if !isCovered && !leaving {
                    if step.isCard {
                        centerCard(size: size)
                            .frame(width: size.width, height: size.height)
                            .transition(Motion.Tutorial.card(reduceMotion: reduceMotion))
                    } else if let s {
                        coachmark(hole: s.rect, size: size)
                            .frame(width: size.width, height: size.height)
                            .id(step.id)
                            .transition(Motion.Tutorial.text(delay: 0.08, reduceMotion: reduceMotion))
                    }
                }

                // 4. The bar stays put between steps
                if hasEntered && !leaving && !steps[currentStepIndex].isCard {
                    bar.frame(width: size.width, height: size.height, alignment: barOnLeft(size) ? .bottomLeading : .bottomTrailing)
                        .transition(Motion.Tutorial.text(delay: 0.08, reduceMotion: reduceMotion))
                }
            }
            .frame(width: size.width, height: size.height)
            .opacity(leaving ? 0 : 1)
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .onExitCommand { finish() }
        .onAppear {
            prepare(steps[0].kind)
            withAnimation(reduceMotion ? nil : Motion.Tutorial.move) { hasEntered = true }
            uncoverOnArrival()
            // Test hook (REBORD_TOUR_AUTOPLAY=1): walks through every step by itself.
            if OnboardingManager.autoplay {
                Task { @MainActor in
                    for i in 1..<steps.count {
                        try? await Task.sleep(for: .milliseconds(3000))
                        go(to: i)
                    }
                    try? await Task.sleep(for: .milliseconds(3000))
                    finish()
                }
            }
        }
        .onDisappear { transitionTask?.cancel() }
    }

    // MARK: bubble + gesture pill (MyLaunch's coachmark)

    @ViewBuilder private func coachmark(hole: CGRect, size: CGSize) -> some View {
        let bubbleWidth = min(336, max(250, size.width - 48))
        let placement = Self.placement(hole: hole, container: size, bubble: CGSize(width: bubbleWidth, height: 236), barOnLeft: barOnLeft(size))
        ZStack(alignment: .topLeading) {
            if !step.gesture.isEmpty {
                HStack(spacing: 6) {
                    Circle().fill(Color(red: 15/255, green: 23/255, blue: 42/255)).frame(width: 7, height: 7)
                    Text(step.gesture).font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Color(red: 15/255, green: 23/255, blue: 42/255))
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background { Capsule().fill(Color.white).shadow(color: .black.opacity(0.42), radius: 14, y: 6) }
                .modifier(MotionNudge(travel: step.kind == .move ? CGSize(width: -8, height: 0) : CGSize(width: 0, height: -4), isActive: true))
                .position(placement.gesture)
                .allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(step.tag).font(.system(size: 10.5, weight: .bold)).tracking(1.1).foregroundStyle(.white.opacity(0.58))
                Text(step.title).font(.system(size: 15, weight: .bold)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                Text(step.description).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.84)).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                if !step.hint.isEmpty {
                    Text(step.hint).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.54))
                        .padding(.top, 2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .frame(width: bubbleWidth, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(tourNavy.opacity(0.92))
                .shadow(color: .black.opacity(0.55), radius: 28, y: 14))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
            .position(placement.bubble)
        }
    }

    // MARK: intro, iPhone and finish cards (MyLaunch's centred card)

    @ViewBuilder private func centerCard(size: CGSize) -> some View {
        let isFirst = step.kind == .intro, isLast = step.kind == .finish
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if isLast {
                    ZStack {
                        Image(systemName: "seal.fill").resizable().scaledToFit().foregroundStyle(rebordAccent)
                            .rotationEffect(.degrees(sealSpin ? 360 : 0))
                            .shadow(color: rebordAccent.opacity(sealGlow ? 0.9 : 0.35), radius: sealGlow ? 10 : 4)
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white)
                            .scaleEffect(sealGlow ? 1 : 0.92)
                    }
                    .frame(width: 26, height: 26)
                    .onAppear {   // DualStream's verified badge: slow turn, breathing glow
                        guard !reduceMotion else { return }
                        withAnimation(.linear(duration: 9).repeatForever(autoreverses: false)) { sealSpin = true }
                        withAnimation(Motion.breathe) { sealGlow = true }
                    }
                } else {
                    TabsMark()
                }
                Text(step.tag).font(.system(size: 10.5, weight: .bold)).tracking(1.1).foregroundStyle(.white.opacity(0.62))
                Spacer()
            }
            Text(step.title).font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
            Text(step.description).font(.system(size: 13)).foregroundStyle(.white.opacity(0.78)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            if !step.hint.isEmpty {
                Text(step.hint).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.54))
            }
            if step.kind == .mylaunch {
                MyLaunchScene()
                // the tour covers the screen: it closes before MyLaunch, or its page, opens
                Button { finish(then: openMyLaunch) } label: {
                    secondaryLabel(hasMyLaunch ? L("Choose a widget") : L("Get MyLaunch"))
                }
                .buttonStyle(MotionButtonStyle())
            }
            HStack(spacing: 8) {
                if !isFirst {
                    Button { go(to: currentStepIndex - 1) } label: { secondaryLabel(L("← Back")) }.buttonStyle(MotionButtonStyle())
                } else {
                    Button { finish() } label: {
                        Text(L("Skip")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.66)).padding(4)
                    }.buttonStyle(MotionButtonStyle())
                }
                Spacer()
                Button { isLast ? finish() : go(to: currentStepIndex + 1) } label: {
                    primaryLabel(isFirst ? L("Start the tour →") : isLast ? L("Start using Rebord") : L("Next →"))
                }
                .buttonStyle(MotionButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 400)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(tourNavy.opacity(0.94))
            .shadow(color: .black.opacity(0.55), radius: 30, y: 14))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
    }

    private func secondaryLabel(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
    }

    private func primaryLabel(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .bold)).foregroundStyle(Color(red: 9/255, green: 13/255, blue: 24/255))
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white).shadow(color: .black.opacity(0.28), radius: 8, y: 3) }
    }

    /// MyLaunch keeps its bar bottom-right; Rebord's light is often on the right edge, so the bar moves away from it.
    private func barOnLeft(_ size: CGSize) -> Bool {
        let r = model.rects["card"] ?? model.rects["pills"] ?? .zero
        return r.midX > size.width / 2
    }

    // MARK: bottom-right bar (MyLaunch's C4 bar)

    private var bar: some View {
        let total = steps.count
        let progress = CGFloat(currentStepIndex + 1) / CGFloat(total)
        return VStack(alignment: .leading, spacing: 10) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.16))
                    Capsule().fill(Color.white).frame(width: max(12, g.size.width * progress))
                        .animation(Motion.Tutorial.content, value: progress)
                }
            }
            .frame(height: 4)
            HStack(spacing: 12) {
                Button { finish() } label: {
                    Text(L("Skip")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.66)).padding(4)
                }.buttonStyle(MotionButtonStyle())
                HStack(spacing: 8) {
                    Button { go(to: currentStepIndex - 1) } label: { secondaryLabel(L("← Back")) }
                        .buttonStyle(MotionButtonStyle())
                        .opacity(currentStepIndex > 0 ? 1 : 0).disabled(currentStepIndex == 0)
                    Button { go(to: currentStepIndex + 1) } label: { primaryLabel(L("Next →")) }
                        .buttonStyle(MotionButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 10/255, green: 14/255, blue: 26/255).opacity(0.92))
            .shadow(color: .black.opacity(0.55), radius: 24, y: 12))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
        .padding(.horizontal, 24).padding(.bottom, 28)
    }

    // MARK: navigation (MyLaunch: cover, move, uncover; a new click interrupts the trip)

    private func go(to index: Int) {
        guard steps.indices.contains(index), index != currentStepIndex else { return }
        transitionTask?.cancel()
        withAnimation(reduceMotion ? nil : Motion.Tutorial.content) { currentStepIndex = index }
        prepare(steps[index].kind)
        guard !reduceMotion else { shownStepIndex = index; isCovered = false; return }
        let wasCovered = isCovered
        withAnimation(Motion.Tutorial.cover) { isCovered = true }
        transitionTask = Task { @MainActor in
            if !wasCovered {
                try? await Task.sleep(for: Motion.Tutorial.coverDuration)
                guard !Task.isCancelled else { return }
            }
            withAnimation(Motion.Tutorial.move) { shownStepIndex = index }
            await reveal()
        }
    }

    private func uncoverOnArrival() {
        guard !reduceMotion else { isCovered = false; return }
        transitionTask?.cancel()
        transitionTask = Task { @MainActor in await reveal() }
    }

    private func reveal() async {
        try? await Task.sleep(for: Motion.Tutorial.travelDuration)
        guard !Task.isCancelled else { return }
        withAnimation(Motion.Tutorial.uncover) { isCovered = false }
    }

    /// End: the light closes on itself, everything fades (DualStream's dismiss), then the window goes.
    private func finish(then next: (() -> Void)? = nil) {
        transitionTask?.cancel()
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : Motion.Tutorial.move) { leaving = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.16 : 0.45)) { onDismiss(); next?() }
    }

    // MARK: placement (MyLaunch's computeFloatingPlacement)

    static func placement(hole: CGRect, container: CGSize, bubble: CGSize, barOnLeft: Bool = false) -> (bubble: CGPoint, gesture: CGPoint) {
        let margin: CGFloat = 24, gap: CGFloat = 22
        let navZone = CGRect(x: barOnLeft ? 0 : container.width - 340, y: container.height - 122, width: 340, height: 122)
        func clamp(_ p: CGPoint, _ s: CGSize) -> CGPoint {
            let minX = margin + s.width / 2, maxX = max(minX, container.width - margin - s.width / 2)
            let minY = margin + s.height / 2, maxY = max(minY, container.height - margin - s.height / 2)
            return CGPoint(x: min(max(p.x, minX), maxX), y: min(max(p.y, minY), maxY))
        }
        let gestureBelow = hole.maxY + 26 < container.height - 32
        let gestureY = gestureBelow ? hole.maxY + 24 : max(32, hole.minY - 24)
        var gesture = CGPoint(x: min(max(hole.midX, 130), max(130, container.width - 130)), y: gestureY)
        let right = clamp(CGPoint(x: hole.maxX + gap + bubble.width / 2, y: hole.minY + bubble.height / 2), bubble)
        let left = clamp(CGPoint(x: hole.minX - gap - bubble.width / 2, y: hole.minY + bubble.height / 2), bubble)
        let below = clamp(CGPoint(x: hole.midX, y: (gestureBelow ? gestureY + 22 : hole.maxY) + gap + bubble.height / 2), bubble)
        let above = clamp(CGPoint(x: hole.midX, y: hole.minY - gap - bubble.height / 2 - (gestureBelow ? 0 : 28)), bubble)
        let candidates: [CGPoint]
        if hole.midY < container.height * 0.35 { candidates = [below, right, left, above] }
        else if hole.midY > container.height * 0.65 { candidates = [above, right, left, below] }
        else { candidates = [right, left, below, above] }
        let ex = hole.insetBy(dx: -12, dy: -12)
        var chosen = candidates[0]
        for c in candidates {
            let box = CGRect(x: c.x - bubble.width / 2, y: c.y - bubble.height / 2, width: bubble.width, height: bubble.height)
            if !box.intersects(ex) && !box.intersects(navZone) { chosen = c; break }
        }
        let chosenBox = CGRect(x: chosen.x - bubble.width / 2 - 8, y: chosen.y - bubble.height / 2 - 8, width: bubble.width + 16, height: bubble.height + 16)
        let gs = CGSize(width: 230, height: 32)
        let options = [gesture, CGPoint(x: gesture.x, y: hole.maxY + 24), CGPoint(x: gesture.x, y: hole.minY - 24),
                       CGPoint(x: hole.minX - 14 - gs.width / 2, y: hole.midY), CGPoint(x: hole.maxX + 14 + gs.width / 2, y: hole.midY),
                       CGPoint(x: chosen.x, y: chosenBox.minY - 22), CGPoint(x: chosen.x, y: chosenBox.maxY + 22)]
        let bounds = CGRect(origin: .zero, size: container).insetBy(dx: 8, dy: 8)
        if let free = options.first(where: { c in
            let b = CGRect(x: c.x - gs.width / 2, y: c.y - gs.height / 2, width: gs.width, height: gs.height)
            return bounds.contains(b) && !b.intersects(chosenBox) && !b.intersects(navZone) && !b.intersects(hole)
        }) { gesture = free }
        return (chosen, gesture)
    }
}

/// Rebord's mark for the intro card: three tabs that slide in from the edge, one after the other.
private struct TabsMark: View {
    @State private var shown = false
    private let colors: [Color] = [Color(red: 0.941, green: 0.706, blue: 0.235), Color(red: 0.29, green: 0.608, blue: 0.941),
                                   Color(red: 0.298, green: 0.78, blue: 0.478)]
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 3, bottomTrailingRadius: 0, topTrailingRadius: 0)
                    .fill(colors[i]).frame(width: 9, height: 7)
                    .offset(x: shown ? 0 : 14).opacity(shown ? 1 : 0)
                    .animation(Motion.spring.delay(0.25 + Double(i) * 0.08), value: shown)
            }
        }
        .frame(width: 26, height: 26, alignment: .trailing)
        .onAppear { shown = true }
    }
}

/// MyLaunch's grid in small: apps, and a Rebord note among them whose task gets ticked.
private struct MyLaunchScene: View {
    @State private var ticked = false
    private let apps: [Color] = [Color(red: 0.29, green: 0.608, blue: 0.941), Color(red: 0.298, green: 0.78, blue: 0.478),
                                 Color(red: 0.941, green: 0.478, blue: 0.333), Color(red: 0.647, green: 0.498, blue: 0.941)]
    private let ink = Color(red: 0.13, green: 0.11, blue: 0.08)

    var body: some View {
        HStack(spacing: 10) {
            column(0, 1)
            VStack(alignment: .leading, spacing: 7) {
                line(L("Book the train"), done: ticked)
                line(L("Buy coffee"), done: false)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 78)
            .background(Color(red: 0.955, green: 0.765, blue: 0.40), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            column(2, 3)
        }
        .padding(12)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityHidden(true)
        .onAppear { withAnimation(Motion.reduceMotion ? nil : Motion.spring.delay(1.1)) { ticked = true } }
    }

    private func column(_ a: Int, _ b: Int) -> some View {
        VStack(spacing: 10) {
            ForEach([a, b], id: \.self) { i in
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(apps[i].gradient).frame(width: 34, height: 34)
            }
        }
    }

    private func line(_ text: String, done: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 13, weight: .medium))
            Text(text).font(.system(size: 12.5, weight: .medium, design: .rounded)).strikethrough(done).opacity(done ? 0.6 : 1)
        }
        .foregroundStyle(ink)
    }
}

// MARK: - Window and state

final class OnboardingManager {
    static let doneKey = "RebordTutorialDone"
    static let autoplay = ProcessInfo.processInfo.environment["REBORD_TOUR_AUTOPLAY"] != nil
    private var panel: NSPanel?
    let model = TourModel()
    var prepare: (TourStep.Kind) -> Void = { _ in }
    var onClose: () -> Void = {}
    var hasMyLaunch: () -> Bool = { false }
    var openMyLaunch: () -> Void = {}

    var isDone: Bool { UserDefaults.standard.bool(forKey: Self.doneKey) }
    var isShowing: Bool { panel != nil }

    /// Covers the screen the tabs live on.
    func show(on frame: NSRect) {
        guard panel == nil else { return }
        let p = OverlayPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: RebordTutorialView(model: model, prepare: { [weak self] k in self?.prepare(k) },
                                                                  hasMyLaunch: hasMyLaunch(), openMyLaunch: { [weak self] in self?.openMyLaunch() }) { [weak self] in
            self?.close()
        })
        p.setFrame(frame, display: true)
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func close() {
        if !Self.autoplay { UserDefaults.standard.set(true, forKey: Self.doneKey) }   // remembered: not shown again at launch
        panel?.orderOut(nil)
        panel = nil
        model.rects = [:]
        onClose()
    }
}
