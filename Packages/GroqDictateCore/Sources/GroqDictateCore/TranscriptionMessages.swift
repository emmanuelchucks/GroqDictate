import Foundation

/// Words every surface shows the same way: the Mac panel, the iPhone dock and the keyboard.
public enum SharedStrings {
    public static let starting = "Starting…"
    public static let noSpeech = "No speech detected"
    public static let micDenied = "Mic access denied"
    /// A failure that isn't Groq's, with the take kept for Retry.
    public static let audioSaved = "Transcription stopped. Audio saved."

    /// The mic sends only silence (`MicCue`); naming it says where to look.
    public static func noSound(from micName: String?) -> String {
        let name = micName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "No sound from \(name.isEmpty ? "the mic" : name)"
    }
}

/// A transcription failure as each surface shows it: one short line, and what to offer beside it.
public struct ErrorPresentation: Equatable, Sendable {
    public enum Remedy: Equatable, Sendable {
        case retry
        case settings
        /// The take can't be sent; only a new recording helps.
        case newRecording
        case nothing
    }

    public let message: String
    public let remedy: Remedy
}

extension GroqError {
    /// Short enough for the keyboard's one status line; never Groq's own text.
    public var presentation: ErrorPresentation {
        switch self {
        case .invalidKey:
            return ErrorPresentation(message: "Invalid API key", remedy: .settings)
        case .accountRestricted:
            return ErrorPresentation(message: "Organization restricted", remedy: .settings)
        case .rateLimited(let retryAfter):
            let message = retryAfter.map { "Rate limited (\(Int(ceil($0)))s)" } ?? "Service at capacity"
            return ErrorPresentation(message: message, remedy: .retry)
        case .capacityExceeded:
            return ErrorPresentation(message: "Service at capacity", remedy: .retry)
        case .serverUnavailable, .failedDependency:
            return ErrorPresentation(message: "Groq unavailable", remedy: .retry)
        case .timedOut, .networkUnavailable:
            return ErrorPresentation(message: "Check connection", remedy: .retry)
        case .fileTooLarge:
            return ErrorPresentation(message: "Recording too large", remedy: .newRecording)
        case .unreadableAudio, .unprocessable:
            return ErrorPresentation(message: "Couldn't read the audio", remedy: .nothing)
        case .forbidden:
            return ErrorPresentation(message: "Access denied", remedy: .nothing)
        case .badRequest, .notFound, .decodingFailed, .other:
            return ErrorPresentation(message: "Request rejected", remedy: .nothing)
        }
    }
}
