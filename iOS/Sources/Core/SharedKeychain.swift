import GroqDictateCore

/// The keychain items the app and its keyboard both read. A free Apple team
/// has no App Groups, so the app's own keychain group is the only store the
/// keyboard can share; the app writes, the keyboard only reads.
enum SharedKeychain {
    static let store = KeychainStore(service: "com.groqdictate.ios", accessibility: .afterFirstUnlockThisDeviceOnly)
    static let apiKeyAccount = "groq-api-key"
    /// A copy of the app's spelling-fixes setting, whose own home is UserDefaults.
    static let spellingFixesAccount = "spelling-fixes"

    static func shareSpellingFixes(_ text: String) {
        guard store.load(account: spellingFixesAccount) != text else { return }
        try? store.save(text, account: spellingFixesAccount)
    }
}
