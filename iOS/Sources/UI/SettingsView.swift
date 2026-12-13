import GroqDictateCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: GroqDictateAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draftAPIKey: String
    @State private var draftEngine: TranscriptionEngine
    @State private var draftGeminiKey: String
    @State private var draftSpellingFixes: String
    @State private var draftAudioRetention: AudioRetentionPolicy
    @State private var saveError: String?
    /// A saved key shows masked with Change; a missing or changing one shows its field.
    @State private var editingGroqKey: Bool
    @State private var editingGeminiKey: Bool
    @FocusState private var focusedKey: KeyField?
    private enum KeyField { case groq, gemini }

    init(model: GroqDictateAppModel) {
        self.model = model
        _draftAPIKey = State(initialValue: "")
        _draftEngine = State(initialValue: model.transcriptionEngine)
        _draftGeminiKey = State(initialValue: "")
        _editingGroqKey = State(initialValue: model.apiKey.isEmpty)
        _editingGeminiKey = State(initialValue: model.geminiAPIKey.isEmpty)
        _draftSpellingFixes = State(initialValue: model.spellingFixesText)
        _draftAudioRetention = State(initialValue: model.audioRetention)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Transcribe with", selection: $draftEngine) {
                        ForEach(TranscriptionEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if draftEngine == .gemini {
                        keyRow("Gemini API key", note: nil, saved: model.geminiAPIKey, editing: $editingGeminiKey,
                               text: $draftGeminiKey, prompt: "From aistudio.google.com", field: .gemini)
                    }
                    keyRow("Groq API key", note: draftEngine == .gemini ? "Used if Gemini fails" : nil,
                           saved: model.apiKey, editing: $editingGroqKey,
                           text: $draftAPIKey, prompt: "gsk_…", field: .groq)
                } header: {
                    Text("Transcription")
                }

                Section {
                    TextField(
                        "Groq: grog, grok",
                        text: $draftSpellingFixes,
                        axis: .vertical
                    )
                    .lineLimit(3...12)
                    .accessibilityLabel("Spelling fixes")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: draftSpellingFixes) { _, value in
                        if value.count > SpellingFixes.maximumCharacters {
                            draftSpellingFixes = String(value.prefix(SpellingFixes.maximumCharacters))
                        }
                    }
                } header: {
                    Text("Spelling fixes")
                } footer: {
                    Text("One per line, e.g. Groq: grog, grok")
                }

                Section {
                    Picker("Keep audio", selection: $draftAudioRetention) {
                        ForEach(AudioRetentionPolicy.allCases, id: \.self) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }
                } header: {
                    Text("Audio")
                } footer: {
                    Text("Completed recordings remove their audio after this; transcripts stay. Unfinished or failed recordings keep their audio.")
                }

                Section {
                    LabeledContent("Build", value: Self.build)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveError = model.saveSettings(
                            apiKey: effective(draftAPIKey, saved: model.apiKey),
                            spellingFixes: draftSpellingFixes,
                            audioRetention: draftAudioRetention,
                            engine: draftEngine,
                            geminiAPIKey: effective(draftGeminiKey, saved: model.geminiAPIKey)
                        )
                        if saveError == nil { dismiss() }
                    }
                    .disabled(!hasChanges)
                }
            }
            .alert("Couldn’t save settings", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
        }
        .tint(.primary)
    }

    /// The build number and the commit it was built from, when the build
    /// passed them (GIT_COMMIT and CURRENT_PROJECT_VERSION).
    private static let build: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let number = info["CFBundleVersion"] as? String ?? "?"
        let commit = info["GitCommit"] as? String ?? ""
        return commit.isEmpty ? number : "\(number) (\(commit))"
    }()

    /// What was typed, else the saved key: a field left empty keeps it.
    private func effective(_ typed: String, saved: String) -> String {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? saved : typed
    }

    /// A saved key as its two ends and Change; a missing key, or one being
    /// changed, as an empty field.
    @ViewBuilder
    private func keyRow(
        _ label: String, note: String?, saved: String, editing: Binding<Bool>,
        text: Binding<String>, prompt: String, field: KeyField
    ) -> some View {
        LabeledContent {
            if editing.wrappedValue {
                SecureField(prompt, text: text)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedKey, equals: field)
            } else {
                HStack(spacing: 12) {
                    Text(SavedKey.masked(saved))
                        .foregroundStyle(.secondary)
                    Button("Change") {
                        editing.wrappedValue = true
                        DispatchQueue.main.async { focusedKey = field }
                    }
                    .buttonStyle(.borderless)
                }
            }
        } label: {
            Text(label)
            if let note { Text(note) }
        }
    }

    private var hasChanges: Bool {
        effective(draftAPIKey, saved: model.apiKey) != model.apiKey
            || draftSpellingFixes.trimmingCharacters(in: .whitespacesAndNewlines) != model.spellingFixesText
            || draftAudioRetention != model.audioRetention
            || draftEngine != model.transcriptionEngine
            || effective(draftGeminiKey, saved: model.geminiAPIKey) != model.geminiAPIKey
    }
}
