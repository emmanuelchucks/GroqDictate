import GroqDictateCore

/// The keychain items the app and its keyboard both read. A free Apple team
/// has no App Groups, so the app's own keychain group is the only store the
/// keyboard can share; the app writes, the keyboard only reads.
enum SharedKeychain {
    static let store = KeychainStore(service: "com.groqdictate.ios", accessibility: .afterFirstUnlockThisDeviceOnly)
    static let apiKeyAccount = "groq-api-key"
    /// A copy of the app's spelling-fixes setting, whose own home is UserDefaults.
    static let spellingFixesAccount = "spelling-fixes"
    static let geminiKeyAccount = "gemini-api-key"
    /// `TranscriptionEngine`'s raw value; none means Groq.
    static let engineAccount = "transcription-engine"

    static var engine: TranscriptionEngine {
        store.load(account: engineAccount).flatMap(TranscriptionEngine.init) ?? .groq
    }

    /// Gemini's key when Gemini is the chosen engine and has one.
    static var activeGeminiKey: String? {
        guard engine == .gemini, let key = store.load(account: geminiKeyAccount), !key.isEmpty else { return nil }
        return key
    }

    /// The part to text with Gemini, its vocabulary the names in the spelling fixes,
    /// or nil when Groq is the engine (`docs/gemini.md`).
    static func gemini(fixes: SpellingFixes) -> PartTranscription.TranscribeWithGemini? {
        guard let key = activeGeminiKey else { return nil }
        let client = GeminiClient(requestTimeout: 45, resourceTimeout: 45)
        let vocabulary = fixes.names
        return { url in try await client.transcribe(fileURL: url, apiKey: key, vocabulary: vocabulary) }
    }

    static func shareSpellingFixes(_ text: String) {
        guard store.load(account: spellingFixesAccount) != text else { return }
        try? store.save(text, account: spellingFixesAccount)
    }
}
