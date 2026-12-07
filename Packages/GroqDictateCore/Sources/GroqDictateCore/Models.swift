import Foundation

/// One segment of Groq's `verbose_json` response. Groq's `text` is exactly
/// the segments' texts joined, so keeping every segment keeps the text.
public struct TranscriptSegment: Decodable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Groq's text, the segments it is made of, and the audio's length in
/// seconds (0 when Groq didn't say).
public struct GroqTranscript: Equatable, Sendable {
    public let text: String
    public let segments: [TranscriptSegment]
    public let duration: Double

    public init(text: String, segments: [TranscriptSegment], duration: Double) {
        self.text = text
        self.segments = segments
        self.duration = duration
    }
}

public struct GroqModelOption: Equatable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    public static let defaultModelID = "whisper-large-v3"

    public static let all: [GroqModelOption] = [
        GroqModelOption(id: "whisper-large-v3", title: "Whisper Large V3 (most accurate)"),
        GroqModelOption(id: "whisper-large-v3-turbo", title: "Whisper Large V3 Turbo"),
    ]

    public static func resolvedModelID(_ storedValue: String?) -> String {
        guard let storedValue, all.contains(where: { $0.id == storedValue }) else {
            return defaultModelID
        }
        return storedValue
    }
}

/// Typed transcription failure shared by macOS and iOS. User-facing copy
/// belongs to each app's string table, not to the core transport.
public enum GroqError: Error, Equatable, Sendable {
    case invalidKey
    case accountRestricted
    case forbidden(String)
    case badRequest(String)
    case notFound
    case fileTooLarge
    case unprocessable(String)
    case unreadableAudio
    case failedDependency(String)
    case rateLimited(retryAfter: TimeInterval?)
    case capacityExceeded
    case serverUnavailable
    case timedOut
    case networkUnavailable
    case emptyTranscription
    case decodingFailed
    case other(String)

    public var diagnosticCode: String {
        switch self {
        case .invalidKey: return "invalid_key"
        case .accountRestricted: return "account_restricted"
        case .forbidden: return "forbidden"
        case .badRequest: return "bad_request"
        case .notFound: return "not_found"
        case .fileTooLarge: return "too_large"
        case .unprocessable: return "unprocessable"
        case .unreadableAudio: return "unreadable_audio"
        case .failedDependency: return "failed_dependency"
        case .rateLimited: return "rate_limited"
        case .capacityExceeded: return "capacity_exceeded"
        case .serverUnavailable: return "server_error"
        case .timedOut: return "timed_out"
        case .networkUnavailable: return "network_unavailable"
        case .emptyTranscription: return "empty_transcription"
        case .decodingFailed: return "decoding_failed"
        case .other: return "other"
        }
    }

    public var diagnosticSummary: String? {
        switch self {
        case .forbidden(let message),
             .badRequest(let message),
             .unprocessable(let message),
             .failedDependency(let message),
             .other(let message):
            return message.isEmpty ? nil : message
        default:
            return nil
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .serverUnavailable, .timedOut, .emptyTranscription,
             .failedDependency, .capacityExceeded, .networkUnavailable:
            return true
        case .invalidKey, .accountRestricted, .forbidden, .badRequest, .notFound,
             .fileTooLarge, .unprocessable, .unreadableAudio, .decodingFailed, .other:
            return false
        }
    }
}

public enum DurationFormatting {
    public static func format(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        let hours = value / 3600
        let minutes = (value % 3600) / 60
        let secs = value % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// Whisper's prompt: the end of the previous part, so a part that starts
/// mid-sentence continues it. On real recordings it also halved phantom
/// "thank you"s (`docs/transcript-cleanup.md`). Groq caps the prompt at
/// 224 tokens; English runs about four characters a token.
public enum TranscriptionPrompt {
    public static let previousTextCharacters = 200

    public static func make(previousText: String?) -> String {
        previousText.map(Self.tail) ?? ""
    }

    private static func tail(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > previousTextCharacters else { return trimmed }
        let suffix = trimmed.suffix(previousTextCharacters)
        guard let space = suffix.firstIndex(of: " ") else { return String(suffix) }
        return String(suffix[suffix.index(after: space)...])
    }
}

/// How long compressed audio is kept on device once a recording's transcript is
/// complete. Failed or unfinished recordings always keep their audio.
public enum AudioRetentionPolicy: String, CaseIterable, Equatable, Sendable {
    case days14
    case days30
    case forever

    public static let defaultPolicy: AudioRetentionPolicy = .days14
    public static let userDefaultsKey = "audio-retention-policy"

    public var title: String {
        switch self {
        case .days14: return "14 days"
        case .days30: return "30 days"
        case .forever: return "Forever"
        }
    }

    public var days: Int? {
        switch self {
        case .days14: return 14
        case .days30: return 30
        case .forever: return nil
        }
    }

    public func cutoffDate(relativeTo now: Date = Date()) -> Date? {
        guard let days else { return nil }
        return now.addingTimeInterval(-TimeInterval(days) * 24 * 60 * 60)
    }

    public static func resolved(_ storedValue: String?) -> AudioRetentionPolicy {
        storedValue.flatMap(AudioRetentionPolicy.init(rawValue:)) ?? defaultPolicy
    }
}
