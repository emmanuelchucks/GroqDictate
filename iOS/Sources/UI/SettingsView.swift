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

    init(model: GroqDictateAppModel) {
        self.model = model
        _draftAPIKey = State(initialValue: model.apiKey)
        _draftEngine = State(initialValue: model.transcriptionEngine)
        _draftGeminiKey = State(initialValue: model.geminiAPIKey)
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
                        SecureField("Gemini API key", text: $draftGeminiKey)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Transcription")
                } footer: {
                    if draftEngine == .gemini {
                        Text("Groq Whisper takes over when Gemini fails or its text doesn't fit the voice heard.")
                    }
                }

                Section {
                    SecureField("gsk_…", text: $draftAPIKey)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Groq API key")
                } footer: {
                    Text("Keys are stored only in this iPhone's Keychain.")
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
                            apiKey: draftAPIKey,
                            spellingFixes: draftSpellingFixes,
                            audioRetention: draftAudioRetention,
                            engine: draftEngine,
                            geminiAPIKey: draftGeminiKey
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

    private var hasChanges: Bool {
        draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines) != model.apiKey
            || draftSpellingFixes.trimmingCharacters(in: .whitespacesAndNewlines) != model.spellingFixesText
            || draftAudioRetention != model.audioRetention
            || draftEngine != model.transcriptionEngine
            || draftGeminiKey.trimmingCharacters(in: .whitespacesAndNewlines) != model.geminiAPIKey
    }
}
