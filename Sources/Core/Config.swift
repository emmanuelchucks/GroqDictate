import Foundation
import GroqDictateCore

struct Config: Sendable {
    let apiKey: String
    let model: String
    let inputGain: Float
    let micUID: String?

    enum DefaultsKey {
        static let model = "groq-model"
        static let micUID = "mic-uid"
        static let inputGain = "input-gain"
        static let spellingFixes = "spelling-fixes"
    }

    enum KeychainKey {
        static let apiKey = "groq-api-key"
    }

    enum DefaultValue {
        static let model = GroqModelOption.defaultModelID
        static let inputGain: Float = 1.0
    }

    typealias ModelOption = GroqModelOption

    static let modelOptions: [ModelOption] = GroqModelOption.all

    static let keychain = KeychainStore(service: "com.groqdictate", accessibility: .whenUnlocked)

    static func load() -> Config? {
        guard let apiKey = keychain.load(account: KeychainKey.apiKey), !apiKey.isEmpty else {
            return nil
        }

        let defaults = UserDefaults.standard
        let gain = defaults.float(forKey: DefaultsKey.inputGain)
        let mic = defaults.string(forKey: DefaultsKey.micUID)

        return Config(
            apiKey: apiKey,
            model: resolvedModelID(defaults.string(forKey: DefaultsKey.model)),
            inputGain: gain > 0 ? gain : DefaultValue.inputGain,
            micUID: (mic?.isEmpty ?? true) ? nil : mic
        )
    }

    static func resolvedModelID(_ storedValue: String?) -> String {
        GroqModelOption.resolvedModelID(storedValue)
    }

    static func saveAPIKey(_ key: String) throws {
        try keychain.save(key, account: KeychainKey.apiKey)
    }

    static func savePreferences(model: String, micUID: String?, inputGain: Float) {
        let defaults = UserDefaults.standard
        defaults.set(model, forKey: DefaultsKey.model)
        defaults.set(micUID ?? "", forKey: DefaultsKey.micUID)
        defaults.set(inputGain, forKey: DefaultsKey.inputGain)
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
