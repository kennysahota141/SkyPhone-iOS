import SwiftUI

/// Free voice control. No account, no key, and nothing leaves this iPhone.
struct FreeModeView: View {
    let model: ProbeModel
    let session: FreeSession
    @State private var vpnChoice = VPNChoice(.tap)
    @Environment(\.dismiss) private var dismiss
    @State private var choosingAI = false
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

    private var title: String {
        switch session.state {
        case .off: "Free voice control"
        case .connecting: "Connecting…"
        case .listening: "Listening"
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
                    if session.active && !session.heard.isEmpty {
                        Text("Heard: “\(session.heard)”").font(.callout).privacySensitive()
                    }
                    if session.recording {
                        Text("Say “open” and an app name, or go to any app and talk.").font(.callout.weight(.semibold))
                    }
                    Button { choosingAI = true } label: {
                        HStack {
                            Label("AI", systemImage: "sparkles").font(.headline)
                            Spacer()
                            Text(settings.brain?.provider.name ?? (settings.provider == .apple ? settings.provider.name : "Finish \(settings.provider.name) setup"))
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
                    Text(settings.brain.map { "Your voice stays on this iPhone. “Sky” requests share your words and screen with \($0.provider.name). Watch what it does." }
                         ?? "Your voice and screen stay on this iPhone. It can make mistakes, so watch what it does.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button {
                        if session.active { session.stop() }
                        else { session.begin(model) { await vpnChoice.confirm() } }
                    } label: {
                        Text(session.active ? "Stop" : "Start")
                            .font(.headline).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(session.active ? Color.red : blue, in: RoundedRectangle(cornerRadius: 20))
                    }.accessibilityIdentifier("free.start")
                }.padding(.horizontal, 24).padding(.vertical, 12).background(.bar)
            }
            .toolbar {
                Button("Close") {
                    session.stop()
                    dismiss()
                }
            }
            .inlineVPNChoice(vpnChoice)
            .sheet(isPresented: $choosingAI) { AIChoiceView() }
        }
    }
}
