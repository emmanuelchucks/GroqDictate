import Foundation
import GroqDictateCore

struct SetupConfigurationState: Equatable {
    struct MicrophoneOption: Equatable {
        let id: String?
        let title: String
    }

    let existingAPIKey: String
    let selectedModelID: String
    let modelOptions: [Config.ModelOption]
    let microphoneOptions: [MicrophoneOption]
    let selectedMicrophoneID: String?
    let inputGain: Float
    var spellingFixes: String = ""
    var audioRetention: AudioRetentionPolicy = .defaultPolicy
}

struct SetupSaveRequest: Equatable {
    let apiKey: String
    let selectedModelID: String
    let selectedMicrophoneID: String?
    let inputGain: Float
    var spellingFixes: String = ""
    var audioRetention: AudioRetentionPolicy = .defaultPolicy
}

enum SetupSaveError: Error, Equatable {
    case emptyAPIKey
    case invalidAPIKey
    case keychainFailure(String)
}

final class SetupConfigurationController {
    private let loadAPIKey: () -> String?
    private let loadSelectedModelID: () -> String?
    private let loadSelectedMicrophoneID: () -> String?
    private let loadInputGain: () -> Float
    private let loadInputDevices: () -> [AudioDevice]
    private let saveAPIKey: (String) throws -> Void
    private let savePreferences: (String, String?, Float) -> Void
    private let loadSpellingFixes: () -> String
    private let saveSpellingFixes: (String) -> Void
    private let loadAudioRetention: () -> AudioRetentionPolicy
    private let saveAudioRetention: (AudioRetentionPolicy) -> Void

    convenience init() {
        self.init(
            loadAPIKey: {
                Config.keychain.load(account: Config.KeychainKey.apiKey)
            },
            loadSelectedModelID: {
                UserDefaults.standard.string(forKey: Config.DefaultsKey.model)
            },
            loadSelectedMicrophoneID: {
                UserDefaults.standard.string(forKey: Config.DefaultsKey.micUID)
            },
            loadInputGain: {
                UserDefaults.standard.float(forKey: Config.DefaultsKey.inputGain)
            },
            loadInputDevices: AudioRecorder.availableInputDevices,
            saveAPIKey: Config.saveAPIKey,
            savePreferences: Config.savePreferences,
            loadSpellingFixes: Config.loadSpellingFixes,
            saveSpellingFixes: Config.saveSpellingFixes,
            loadAudioRetention: Config.loadAudioRetention,
            saveAudioRetention: Config.saveAudioRetention
        )
    }

    init(
        loadAPIKey: @escaping () -> String?,
        loadSelectedModelID: @escaping () -> String?,
        loadSelectedMicrophoneID: @escaping () -> String?,
        loadInputGain: @escaping () -> Float,
        loadInputDevices: @escaping () -> [AudioDevice],
        saveAPIKey: @escaping (String) throws -> Void,
        savePreferences: @escaping (String, String?, Float) -> Void,
        loadSpellingFixes: @escaping () -> String = { "" },
        saveSpellingFixes: @escaping (String) -> Void = { _ in },
        loadAudioRetention: @escaping () -> AudioRetentionPolicy = { .defaultPolicy },
        saveAudioRetention: @escaping (AudioRetentionPolicy) -> Void = { _ in }
    ) {
        self.loadAPIKey = loadAPIKey
        self.loadSelectedModelID = loadSelectedModelID
        self.loadSelectedMicrophoneID = loadSelectedMicrophoneID
        self.loadInputGain = loadInputGain
        self.loadInputDevices = loadInputDevices
        self.saveAPIKey = saveAPIKey
        self.savePreferences = savePreferences
        self.loadSpellingFixes = loadSpellingFixes
        self.saveSpellingFixes = saveSpellingFixes
        self.loadAudioRetention = loadAudioRetention
        self.saveAudioRetention = saveAudioRetention
    }

    func makeState() -> SetupConfigurationState {
        let modelOptions = Config.modelOptions
        let selectedModelID = Config.resolvedModelID(loadSelectedModelID())
        let microphoneOptions = filteredMicrophoneOptions(from: loadInputDevices())
        let selectedMicrophoneID = resolvedSelectedMicrophoneID(
            from: loadSelectedMicrophoneID(),
            options: microphoneOptions
        )
        let savedGain = loadInputGain()
        let inputGain = savedGain > 0 ? savedGain : Config.DefaultValue.inputGain

        return SetupConfigurationState(
            existingAPIKey: loadAPIKey() ?? "",
            selectedModelID: selectedModelID,
            modelOptions: modelOptions,
            microphoneOptions: microphoneOptions,
            selectedMicrophoneID: selectedMicrophoneID,
            inputGain: inputGain,
            spellingFixes: loadSpellingFixes(),
            audioRetention: loadAudioRetention()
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

        let state = makeState()
        let selectedModelID = Config.resolvedModelID(request.selectedModelID)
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

        savePreferences(selectedModelID, selectedMicrophoneID, request.inputGain)
        saveSpellingFixes(spellingFixes)
        saveAudioRetention(request.audioRetention)
        AppLog.metric(
            "setup_save",
            category: .app,
            level: .event,
            values: [
                "model": selectedModelID,
                "result": "saved"
            ]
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
