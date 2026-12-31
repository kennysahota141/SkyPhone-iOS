import SwiftUI

/// Choose which AI answers "Sky" requests, and add your own key.
struct AIChoiceView: View {
    @Bindable private var settings = AISettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var entered = ""
    @State private var checking = false
    @State private var message = ""

    private var provider: AIProvider { settings.provider }
    private var hasKey: Bool { settings.savedKeys.contains(provider) }

    var body: some View {
        NavigationStack {
            Form {
                Section("AI for “Sky” requests") {
                    Picker("AI", selection: $settings.provider) {
                        ForEach(AIProvider.allCases) { Text($0.name).tag($0) }
                    }
                    Text(provider.cost).font(.footnote).foregroundStyle(.secondary)
                }
                if provider != .apple {
                    Section("Your key") {
                        if hasKey {
                            Label("Key saved on this iPhone", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            Button("Remove key", role: .destructive) { settings.removeKey(for: provider); message = "" }
                        } else {
                            if let page = provider.keyPage { Link("1. Get your key", destination: page) }
                            SecureField("2. Paste your key", text: $entered)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                            Button(checking ? "Checking…" : "3. Check and save") { save() }
                                .disabled(checking || entered.isEmpty)
                        }
                        if !message.isEmpty { Text(message).font(.footnote) }
                    }
                    if hasKey {
                        Section {
                            Toggle("Share my screen with \(provider.name)", isOn: Binding(
                                get: { settings.agreed.contains(provider) }, set: { settings.agree($0, to: provider) }))
                        } footer: {
                            Text(provider.warning + " Don’t use it on banking, password or private message screens.")
                        }
                        Section {
                            let current = settings.model(for: provider)
                            let models = settings.models[provider] ?? []
                            Picker("Model", selection: Binding(get: { current }, set: { settings.choose($0, for: provider) })) {
                                if !models.contains(current) { Text(current.isEmpty ? "Choose one" : current).tag(current) }
                                ForEach(models, id: \.self) { Text($0).tag($0) }
                            }.pickerStyle(.navigationLink)
                        } footer: { Text("It must be able to see pictures.") }
                    }
                }
                Section { Toggle("Speak answers", isOn: $settings.speaks) }
            }
            .navigationTitle("AI").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onChange(of: settings.provider) { _, _ in entered = ""; message = "" }
            .task(id: settings.provider) { await settings.loadModels(for: provider) }
        }
    }

    private func save() {
        let target = provider, key = entered
        checking = true
        message = ""
        Task {
            defer { checking = false }
            do {
                try await settings.save(key, for: target)
                entered = ""
                message = "It works. Turn on screen sharing below."
            } catch { message = error.localizedDescription }
        }
    }
}
