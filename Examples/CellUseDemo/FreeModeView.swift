import SwiftUI

/// Free voice control. No account, no key, and nothing leaves this iPhone.
struct FreeModeView: View {
    let model: ProbeModel
    let session: FreeSession
    /// Opened with Start sharing on the home screen.
    var startNow = false
    @State private var started = false
    @State private var startAfterSetup = false
    @State private var vpnChoice = VPNChoice(.tap)
    @Environment(\.dismiss) private var dismiss
    @State private var choosingAI = false
    @State private var askingLive = false
    private let settings = AISettings.shared
    private let blue = Color(red: 0.14, green: 0.35, blue: 0.88)

    private struct Example: Identifiable {
        let id: String
        let detail: String
        init(_ phrase: String, _ detail: String) { id = phrase; self.detail = detail }
    }
    private static let examples = [
        Example("Open YouTube", "Opens any app you have"),
        Example("Tap Settings", "Taps words you can see"),
        Example("Scroll down", "Also up, swipe left, swipe right"),
        Example("Type hello", "Tap a text box first"),
        Example("Go home", "Also go back, volume up"),
        Example("Sky, find lofi music on YouTube", "Bigger requests use AI"),
        Example("Sky, what’s on my screen?", "Needs Gemini or another online AI"),
        Example("Stop listening", "Ends the session"),
    ]

    private var ready: Bool { settings.provider == .apple || settings.savedKeys.contains(settings.provider) }

    private var title: String {
        if let step = session.cellular { return step == .pause ? "Turn on Airplane Mode" : "Turn off Airplane Mode" }
        return switch session.state {
        case .off: "Free voice control"
        case .connecting: "Connecting…"
        case .listening: session.live ? "Sharing live" : "Listening"
        case .working: "Working"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: session.active ? "waveform" : "mic.fill")
                        .font(.system(size: 40, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 96, height: 96)
                        .background(LinearGradient(colors: [.cyan, blue], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                        .symbolEffect(.variableColor.iterative, isActive: session.state == .listening)
                        .accessibilityHidden(true)
                    Text(title).font(.title.bold()).accessibilityIdentifier("free.title")
                    Text(session.active || !session.status.isEmpty ? session.status
                         : "Control your iPhone with your voice. No ChatGPT, no payment.")
                        .foregroundStyle(.secondary).accessibilityIdentifier("free.status")
                    if let step = session.cellular {
                        Text(step == .pause
                             ? "You’re on cellular data. Open Control Center, tap the airplane, and keep Wi-Fi off. SkyPhone continues by itself. This interrupts calls."
                             : "Your iPhone is connected. Open Control Center and tap the airplane again. Sharing starts when your data is back.")
                            .font(.callout.weight(.semibold))
                    }
                    if session.active && !session.heard.isEmpty {
                        Text("Heard: “\(session.heard)”").font(.callout).privacySensitive()
                    }
                    if session.live && !session.said.isEmpty {
                        Text(session.said).font(.callout.weight(.medium)).privacySensitive()
                    }
                    if session.recording && session.mode != .commands {
                        Text(session.live ? "Go to any app and talk normally. Any language." : "Go to any app and talk normally, in English.").font(.callout.weight(.semibold))
                    } else if session.recording {
                        Text("Say “open” and an app name, or go to any app and talk.").font(.callout.weight(.semibold))
                    }
                    Button { choosingAI = true } label: {
                        HStack {
                            Label("AI", systemImage: "sparkles").font(.headline)
                            Spacer()
                            Text(ready ? settings.provider.name : "Add \(settings.provider.name) key")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(18).background(blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
                    }.buttonStyle(.plain).accessibilityIdentifier("free.ai")
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Say things like").font(.headline)
                        ForEach(Self.examples) { example in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("“\(example.id)”").font(.body.weight(.medium))
                                Text(example.detail).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if settings.brain == nil, let problem = FreeBrain.problem {
                            Label(problem, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    .padding(18).background(blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
                }
                .padding(24).multilineTextAlignment(.center)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Text(session.live && session.active ? "Google hears your voice and sees your screen until you tap Stop."
                         : session.mode == .talk && session.active ? "What you say and your screen go to \(settings.provider.name) until you tap Stop."
                         : settings.brain.map { "Your voice stays on this iPhone. “Sky” requests share your words and screen with \($0.provider.name). Watch what it does." }
                         ?? "Your voice and screen stay on this iPhone. It can make mistakes, so watch what it does.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if session.active {
                        bigButton("Stop", .red) { session.stop() }.accessibilityIdentifier("free.stop")
                    } else {
                        bigButton(ready ? "Start sharing" : "Add \(settings.provider.name) key", blue) { startSharing() }
                            .accessibilityIdentifier("free.live")
                        if settings.provider != .apple {
                            Button("Simple commands only, no AI") { session.begin(model) { await vpnChoice.confirm() } }
                                .frame(minHeight: 44).accessibilityIdentifier("free.start")
                        }
                    }
                }.padding(.horizontal, 24).padding(.vertical, 12).background(.bar)
            }
            .toolbar {
                Button("Close") {
                    session.stop()
                    dismiss()
                }
            }
            .inlineVPNChoice(vpnChoice)
            .alert("Share with \(settings.provider.name)?", isPresented: $askingLive) {
                Button("Cancel", role: .cancel) { }
                Button("Agree and start") { settings.share(true, with: settings.provider); startSharing() }
            } message: {
                Text(settings.provider.sharingNotice)
            }
            .sheet(isPresented: $choosingAI, onDismiss: {
                guard startAfterSetup else { return }
                startAfterSetup = false
                if ready { startSharing() }
            }) { AIChoiceView() }
            .task {
                guard startNow, !started else { return }
                started = true
                startSharing()
            }
        }
    }

    private func startSharing() {
        guard !session.active else { return }
        let provider = settings.provider
        guard ready else { startAfterSetup = true; choosingAI = true; return }
        guard provider == .apple || settings.sharing.contains(provider) else { askingLive = true; return }
        let mode: FreeSession.Mode = provider == .apple ? .commands : provider == .gemini ? .live : .talk
        session.begin(model, mode: mode) { await vpnChoice.confirm() }
    }

    private func bigButton(_ title: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(color, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}
