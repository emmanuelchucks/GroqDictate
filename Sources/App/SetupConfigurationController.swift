import Foundation
import GroqDictateCore

struct SetupConfigurationState: Equatable {
    struct MicrophoneOption: Equatable {
        let id: String?
        let title: String
    }

    let existingAPIKey: String
    let microphoneOptions: [MicrophoneOption]
    let selectedMicrophoneID: String?
    var spellingFixes: String = ""
    var audioRetention: AudioRetentionPolicy = .defaultPolicy
    var transcriptionEngine: TranscriptionEngine = .groq
    var existingGeminiAPIKey: String = ""
}

struct SetupSaveRequest: Equatable {
    let apiKey: String
    let selectedMicrophoneID: String?
    var spellingFixes: String = ""
    var audioRetention: AudioRetentionPolicy = .defaultPolicy
    var transcriptionEngine: TranscriptionEngine = .groq
    var geminiAPIKey: String = ""
}

enum SetupSaveError: Error, Equatable {
    case emptyAPIKey
    case emptyGeminiAPIKey
    case invalidAPIKey
    case keychainFailure(String)
}

final class SetupConfigurationController {
    private let loadAPIKey: () -> String?
    private let loadSelectedMicrophoneID: () -> String?
    private let loadInputDevices: () -> [AudioDevice]
    private let saveAPIKey: (String) throws -> Void
    private let savePreferences: (String?) -> Void
    private let loadSpellingFixes: () -> String
    private let saveSpellingFixes: (String) -> Void
    private let loadAudioRetention: () -> AudioRetentionPolicy
    private let saveAudioRetention: (AudioRetentionPolicy) -> Void
    private let loadTranscriptionEngine: () -> TranscriptionEngine
    private let saveTranscriptionEngine: (TranscriptionEngine) -> Void
    private let loadGeminiAPIKey: () -> String?
    private let saveGeminiAPIKey: (String) throws -> Void

    convenience init() {
        self.init(
            loadAPIKey: {
                Config.keychain.load(account: Config.KeychainKey.apiKey)
            },
            loadSelectedMicrophoneID: {
                UserDefaults.standard.string(forKey: Config.DefaultsKey.micUID)
            },
            loadInputDevices: AudioRecorder.availableInputDevices,
            saveAPIKey: Config.saveAPIKey,
            savePreferences: Config.savePreferences,
            loadSpellingFixes: Config.loadSpellingFixes,
            saveSpellingFixes: Config.saveSpellingFixes,
            loadAudioRetention: Config.loadAudioRetention,
            saveAudioRetention: Config.saveAudioRetention,
            loadTranscriptionEngine: Config.loadTranscriptionEngine,
            saveTranscriptionEngine: Config.saveTranscriptionEngine,
            loadGeminiAPIKey: Config.loadGeminiAPIKey,
            saveGeminiAPIKey: Config.saveGeminiAPIKey
        )
    }

    init(
        loadAPIKey: @escaping () -> String?,
        loadSelectedMicrophoneID: @escaping () -> String?,
        loadInputDevices: @escaping () -> [AudioDevice],
        saveAPIKey: @escaping (String) throws -> Void,
        savePreferences: @escaping (String?) -> Void,
        loadSpellingFixes: @escaping () -> String = { "" },
        saveSpellingFixes: @escaping (String) -> Void = { _ in },
        loadAudioRetention: @escaping () -> AudioRetentionPolicy = { .defaultPolicy },
        saveAudioRetention: @escaping (AudioRetentionPolicy) -> Void = { _ in },
        loadTranscriptionEngine: @escaping () -> TranscriptionEngine = { .groq },
        saveTranscriptionEngine: @escaping (TranscriptionEngine) -> Void = { _ in },
        loadGeminiAPIKey: @escaping () -> String? = { nil },
        saveGeminiAPIKey: @escaping (String) throws -> Void = { _ in }
    ) {
        self.loadAPIKey = loadAPIKey
        self.loadSelectedMicrophoneID = loadSelectedMicrophoneID
        self.loadInputDevices = loadInputDevices
        self.saveAPIKey = saveAPIKey
        self.savePreferences = savePreferences
        self.loadSpellingFixes = loadSpellingFixes
        self.saveSpellingFixes = saveSpellingFixes
        self.loadAudioRetention = loadAudioRetention
        self.saveAudioRetention = saveAudioRetention
        self.loadTranscriptionEngine = loadTranscriptionEngine
        self.saveTranscriptionEngine = saveTranscriptionEngine
        self.loadGeminiAPIKey = loadGeminiAPIKey
        self.saveGeminiAPIKey = saveGeminiAPIKey
    }

    func makeState() -> SetupConfigurationState {
        let microphoneOptions = filteredMicrophoneOptions(from: loadInputDevices())
        let selectedMicrophoneID = resolvedSelectedMicrophoneID(
            from: loadSelectedMicrophoneID(),
            options: microphoneOptions
        )

        return SetupConfigurationState(
            existingAPIKey: loadAPIKey() ?? "",
            microphoneOptions: microphoneOptions,
            selectedMicrophoneID: selectedMicrophoneID,
            spellingFixes: loadSpellingFixes(),
            audioRetention: loadAudioRetention(),
            transcriptionEngine: loadTranscriptionEngine(),
            existingGeminiAPIKey: loadGeminiAPIKey() ?? ""
        )
    }

    func save(_ request: SetupSaveRequest) -> Result<Void, SetupSaveError> {
        let key = request.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            AppLog.metric("setup_validation", category: .app, level: .event, values: ["result": "empty_key", "stage": "local"])
            return .failure(.emptyAPIKey)
        }
        guard key.hasPrefix("gsk_") else {
            AppLog.metric("setup_validation", category: .app, level: .event, values: ["result": "invalid_prefix", "stage": "local"])
            return .failure(.invalidAPIKey)
        }

        let geminiKey = request.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.transcriptionEngine == .gemini, geminiKey.isEmpty {
            return .failure(.emptyGeminiAPIKey)
        }

        let state = makeState()
        let selectedMicrophoneID = resolvedSelectedMicrophoneID(
            from: request.selectedMicrophoneID,
            options: state.microphoneOptions
        )
        let spellingFixes = String(
            request.spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SpellingFixes.maximumCharacters)
        )

        if key != state.existingAPIKey {
            do {
                try saveAPIKey(key)
            } catch {
                return .failure(.keychainFailure(error.localizedDescription))
            }
        }

        if !geminiKey.isEmpty, geminiKey != state.existingGeminiAPIKey {
            do {
                try saveGeminiAPIKey(geminiKey)
            } catch {
                return .failure(.keychainFailure(error.localizedDescription))
            }
        }

        savePreferences(selectedMicrophoneID)
        saveTranscriptionEngine(request.transcriptionEngine)
        saveSpellingFixes(spellingFixes)
        saveAudioRetention(request.audioRetention)
        AppLog.metric(
            "setup_save",
            category: .app,
            level: .event,
            values: ["result": "saved"]
        )
        return .success(())
    }

    private func filteredMicrophoneOptions(from devices: [AudioDevice]) -> [SetupConfigurationState.MicrophoneOption] {
        devices.compactMap { device in
            guard !device.uid.contains("CADefaultDeviceAggregate") else { return nil }
            guard !device.name.contains("CADefaultDevice") else { return nil }
            return .init(id: device.uid, title: device.name)
        }
    }

    private func resolvedSelectedMicrophoneID(
        from storedValue: String?,
        options: [SetupConfigurationState.MicrophoneOption]
    ) -> String? {
        guard let storedValue, !storedValue.isEmpty else { return nil }
        guard options.contains(where: { $0.id == storedValue }) else { return nil }
        return storedValue
    }
}
