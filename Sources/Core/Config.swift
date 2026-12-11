import Foundation
import GroqDictateCore

/// Which service turns a part into text (`docs/gemini.md`). Groq stays the
/// fallback for Gemini, so its key is needed either way.
enum TranscriptionEngine: String, CaseIterable, Sendable {
    case groq
    case gemini

    var title: String {
        switch self {
        case .groq: return AppStrings.Setup.engineGroq
        case .gemini: return AppStrings.Setup.engineGemini
        }
    }
}

struct Config: Sendable {
    let apiKey: String
    let micUID: String?
    /// The Gemini key when Gemini is the chosen engine and has a key.
    var geminiAPIKey: String? = nil

    enum DefaultsKey {
        static let micUID = "mic-uid"
        static let spellingFixes = "spelling-fixes"
        static let transcriptionEngine = "transcription-engine"
    }

    enum KeychainKey {
        static let apiKey = "groq-api-key"
        static let geminiAPIKey = "gemini-api-key"
    }

    static let keychain = KeychainStore(service: "com.groqdictate", accessibility: .whenUnlocked)

    static func load() -> Config? {
        guard let apiKey = keychain.load(account: KeychainKey.apiKey), !apiKey.isEmpty else {
            return nil
        }

        let defaults = UserDefaults.standard
        let mic = defaults.string(forKey: DefaultsKey.micUID)

        let gemini = loadTranscriptionEngine() == .gemini ? loadGeminiAPIKey() : nil

        return Config(
            apiKey: apiKey,
            micUID: (mic?.isEmpty ?? true) ? nil : mic,
            geminiAPIKey: gemini
        )
    }

    static func loadGeminiAPIKey() -> String? {
        guard let key = keychain.load(account: KeychainKey.geminiAPIKey), !key.isEmpty else { return nil }
        return key
    }

    static func saveGeminiAPIKey(_ key: String) throws {
        try keychain.save(key, account: KeychainKey.geminiAPIKey)
    }

    static func loadTranscriptionEngine() -> TranscriptionEngine {
        UserDefaults.standard.string(forKey: DefaultsKey.transcriptionEngine).flatMap(TranscriptionEngine.init) ?? .groq
    }

    static func saveTranscriptionEngine(_ engine: TranscriptionEngine) {
        UserDefaults.standard.set(engine.rawValue, forKey: DefaultsKey.transcriptionEngine)
    }

    static func saveAPIKey(_ key: String) throws {
        try keychain.save(key, account: KeychainKey.apiKey)
    }

    static func savePreferences(micUID: String?) {
        let defaults = UserDefaults.standard
        defaults.set(micUID ?? "", forKey: DefaultsKey.micUID)
    }

    static func loadSpellingFixes() -> String {
        UserDefaults.standard.string(forKey: DefaultsKey.spellingFixes) ?? ""
    }

    static func saveSpellingFixes(_ text: String) {
        UserDefaults.standard.set(text, forKey: DefaultsKey.spellingFixes)
    }

    static func loadAudioRetention() -> AudioRetentionPolicy {
        AudioRetentionPolicy.resolved(
            UserDefaults.standard.string(forKey: AudioRetentionPolicy.userDefaultsKey)
        )
    }

    static func saveAudioRetention(_ policy: AudioRetentionPolicy) {
        UserDefaults.standard.set(policy.rawValue, forKey: AudioRetentionPolicy.userDefaultsKey)
    }

    static var hasAPIKey: Bool {
        guard let key = keychain.load(account: KeychainKey.apiKey) else { return false }
        return !key.isEmpty
    }
}
