// The update window: DualStream's UpdatePromptOverlay in its own floating window, in Rebord's colours.
// Same structure (icon, title, text, release notes, buttons per state), same motion (AnimationManager).

import AppKit
import SwiftUI

let rebordAccent = Color(red: 0.941, green: 0.706, blue: 0.235)   // #F0B43C, the first sticky colour

struct UpdatePromptView: View {
    @ObservedObject var updates: GitHubUpdateManager
    let dismiss: () -> Void
    @State private var appeared = false
    @State private var glow = false

    var body: some View {
        ZStack {
            // DualStream's halo, breathing slowly behind the card
            Circle()
                .fill(rebordAccent.opacity(glow ? 0.26 : 0.14))
                .frame(width: 380, height: 380)
                .blur(radius: 90)
                .allowsHitTesting(false)

            VStack(spacing: 16) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(rebordAccent)
                    .shadow(color: rebordAccent.opacity(glow ? 0.6 : 0.2), radius: glow ? 16 : 6)
                content
                    .transition(Motion.rowTransition)
                    .id(stateKey)
            }
            .animation(Motion.spring, value: stateKey)
            .padding(28)
            .frame(width: 420)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.08)))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
            .scaleEffect(appeared ? 1 : 0.96)
            .opacity(appeared ? 1 : 0)
        }
        .frame(width: 560, height: 620)
        .tint(rebordAccent)
        .environment(\.colorScheme, .dark)
        .onAppear {
            withAnimation(Motion.overlay) { appeared = true }
            if !Motion.reduceMotion { withAnimation(Motion.breathe) { glow = true } }
        }
    }

    private var stateKey: String {
        switch updates.state {
        case .updateAvailable: return "available"
        case .downloading: return "downloading"
        case .verifying: return "verifying"
        case .readyToRestart: return "ready"
        case .error: return "error"
        default: return "other"
        }
    }

    @ViewBuilder private var content: some View {
        switch updates.state {
        case .updateAvailable(let version, let notes, _):
            VStack(spacing: 14) {
                Text(L("Update available")).font(.title2.bold())
                Text(L("Rebord %@ is ready to download. You have %@.", version, updates.installedVersionLabel))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                if !notes.isEmpty {
                    ScrollView {
                        ReleaseNotesView(notes: notes, installedBuild: updates.currentAppBuild).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    .padding(10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
                HStack {
                    Button(L("Later")) { updates.dismissPrompt(); dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(L("Update")) { updates.downloadAndInstall() }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                }
            }
        case .downloading(let progress):
            VStack(spacing: 14) {
                Text(L("Downloading…")).font(.title2.bold())
                ProgressView(value: progress).animation(Motion.quick, value: progress)
                Text("\(Int(progress * 100)) %").foregroundStyle(.secondary).monospacedDigit()
                HStack {
                    Button(L("Cancel")) { updates.cancelDownload() }
                    Spacer()
                    Button(L("Hide"), action: dismiss)
                }
            }
        case .verifying:
            VStack(spacing: 14) {
                Text(L("Checking the download…")).font(.title2.bold())
                ProgressView().controlSize(.small)
                Text(L("Rebord checks that the file comes from GitHub and matches the published checksum."))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
            }
        case .readyToRestart(let version):
            VStack(spacing: 14) {
                Text(L("Ready to install")).font(.title2.bold())
                Text(L("Rebord %@ is downloaded and checked. Rebord restarts to install it. Your notes stay as they are.", version))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button(L("Later"), action: dismiss).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(L("Install and restart")) { updates.applyUpdateAndRelaunch() }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                }
            }
        case .error(let message):
            VStack(spacing: 14) {
                Text(L("Update failed")).font(.title2.bold())
                Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button(L("Close"), action: dismiss).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(L("Try again")) { updates.checkForUpdates(manual: true) }.buttonStyle(.borderedProminent)
                }
            }
        default:
            VStack(spacing: 14) {
                Text(L("Installing…")).font(.title2.bold())
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// Release notes laid out as headings and bullets (DualStream's layout, without its translation step:
/// Rebord's notes carry an English and a French section).
struct ReleaseNotesView: View {
    let notes: String
    var installedBuild: Int? = nil
    var body: some View {
        let parsed = ReleaseNotes.parse(notes, language: LocalizationTable.code, newerThanBuild: installedBuild)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(parsed.blocks) { b in
                switch b.kind {
                case .heading:
                    Text(b.text).font(.headline).padding(.top, b.id == 0 ? 0 : 4)
                case .bullet:
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        (b.lead.map { Text($0 + " ").bold() } ?? Text("")) + Text(b.text)
                    }
                    .font(.callout)
                case .paragraph:
                    Text(b.text).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .textSelection(.enabled)
    }
}

/// A borderless floating window that holds the prompt, faded in and out like DualStream's overlay.
final class UpdateWindowController {
    private var panel: NSPanel?

    func show(_ updates: GitHubUpdateManager) {
        if let panel { panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let p = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: UpdatePromptView(updates: updates) { [weak self] in self?.hide() })
        p.center()
        p.alphaValue = 1
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func hide() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2                                   // DualStream's dismiss: easeOut 0.2 s
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            p.orderOut(nil)
            self?.panel = nil
        })
    }
}
