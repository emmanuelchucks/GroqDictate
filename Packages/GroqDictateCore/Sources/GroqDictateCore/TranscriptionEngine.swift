/// Which service turns a part into text first (`docs/gemini.md`). Groq is
/// always the fallback, so its key stays required.
public enum TranscriptionEngine: String, CaseIterable, Sendable {
    case groq
    case gemini

    public var title: String {
        switch self {
        case .groq: return "Groq Whisper"
        case .gemini: return "Gemini"
        }
    }
}
