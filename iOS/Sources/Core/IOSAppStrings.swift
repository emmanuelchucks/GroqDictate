import Foundation
import GroqDictateCore

enum IOSAppStrings {
    enum Recording {
        static let ready = "Ready"
        static let recording = "Recording"
        static let paused = "Paused"
        static let resume = "Resume"
        static let resuming = "Resuming…"
        static let resumeMicBusy = "The mic is in use, maybe by a call. Tap Resume when it's free."
        static let resumeFailed = "Couldn't resume. Recording so far is saved."
        static let transcribing = "Transcribing"
        static let copied = "Copied"
        static let notTranscribed = "Not transcribed"
        static let cancel = "Cancel"
        static let undo = "Undo"
        static let discarded = "Discarded"
        static let delete = "Delete"
        static let deleteTitle = "Delete this recording?"
        static let deleteMessage = "Its audio and transcript are removed from this iPhone."
    }

    enum Transcription {
        static let pendingKey = "Add a Groq API key to transcribe"
        static let audioSafe = "Transcription stopped. Audio saved."
        static let retry = "Retry transcription"
        /// The short form beside a failure reason, in the dock and the keyboard.
        static let retryShort = "Retry"
        static let readyTapToCopy = "Tap to copy"
    }

    enum Errors {
        static let micDenied = "Mic access denied"
        static let invalidKey = "Invalid API key"
        static let recordingTooLarge = "Recording too large"
        static let requestRejected = "Request rejected"
        static let couldntProcessAudio = "Couldn't process audio"
        static let serviceAtCapacity = "Service at capacity"
        static let networkUnavailable = "Check connection"
        static let groqUnavailable = "Groq unavailable"
        static let noSpeechDetected = "No speech detected"
        static let unreadableAudio = "This part's audio can't be read"
    }

    static func message(for error: GroqError) -> String {
        switch error {
        case .invalidKey:
            return Errors.invalidKey
        case .fileTooLarge:
            return Errors.recordingTooLarge
        case .rateLimited, .capacityExceeded:
            return Errors.serviceAtCapacity
        case .serverUnavailable, .failedDependency:
            return Errors.groqUnavailable
        case .unreadableAudio:
            return Errors.unreadableAudio
        case .timedOut, .networkUnavailable:
            return Errors.networkUnavailable
        case .badRequest(let message), .forbidden(let message), .unprocessable(let message), .other(let message):
            return message.isEmpty ? Errors.requestRejected : message
        case .accountRestricted, .notFound, .decodingFailed:
            return Errors.requestRejected
        case .emptyTranscription:
            return Errors.noSpeechDetected
        }
    }
}
