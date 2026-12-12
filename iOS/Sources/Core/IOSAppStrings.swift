import Foundation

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
        static let retry = "Retry transcription"
        /// The short form beside a failure reason, in the dock and the keyboard.
        static let retryShort = "Retry"
        static let readyTapToCopy = "Tap to copy"
    }

    enum Settings {
        static let geminiKeyMissing = "Add a Gemini API key, or choose Groq Whisper."
    }
}
