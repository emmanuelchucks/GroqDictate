import Foundation

enum AppStrings {
    enum App {
        static let name = "GroqDictate"
        static let iconAccessibilityDescription = "GroqDictate"
    }

    enum Menu {
        static let startDictation = "Start Dictation (Right ⌘)"
        static let stopDictation = "Stop Dictation (Right ⌘)"
        static let undoDiscard = "Undo Discard (Right ⌘)"
        static let retryTranscription = "Retry Transcription (Right ⌘)"
        static let newDictation = "New Dictation (Right ⌘)"
        static let openSettingsAction = "Open Settings…"
        static let openMicSettingsAction = "Open Microphone Settings…"
        static let transcribing = "Transcribing…"
        static let setupAPIKey = "Set up Groq API key…"
        static let permissionsNeeded = "Permissions needed — Settings…"
        static let about = "About GroqDictate"
        static let launchAtLogin = "Launch at Login"
        static let settings = "Settings…"
        static let copyOriginal = "Copy Original Transcript"
        static let quit = "Quit GroqDictate"
    }

    enum About {
        static let title = "GroqDictate"
        static let github = "GitHub"
        static let dismiss = "OK"
        static let shortcutsTitle = "Shortcuts"
        static let triggerShortcut = "Right ⌘  Start / stop"
        static let cancelShortcut = "Esc  Cancel / dismiss"
    }

    enum EditMenu {
        static let title = "Edit"
        static let undo = "Undo"
        static let redo = "Redo"
        static let cut = "Cut"
        static let copy = "Copy"
        static let paste = "Paste"
        static let selectAll = "Select All"
    }

    enum Panel {
        static let startingMic = "Starting…"
        static let recording = "Recording"
        static let transcribing = "Transcribing"
        static let copiedToClipboard = "Copied"
        static let copiedToClipboardAutoPasteDenied = "Copied · press ⌘V"
        static let clipboardWriteFailed = "Clipboard unavailable"
        static let escHint = "esc"
        static let retry = "Retry"
        static let newRecording = "New"
        static let settings = "Settings"
        static let undo = "Undo"
        static let undoHint = "Right ⌘ to undo"
        static func discarded(_ duration: String) -> String { "Discarded \(duration)" }
    }

    enum Setup {
        static let title = "GroqDictate Settings"
        static let apiKeyLabel = "Groq API key"
        static let modelLabel = "Model"
        static let micLabel = "Microphone"
        static let levelLabel = "Level"
        static let inputGainLabel = "Input gain"
        static let keepAudioLabel = "Keep audio"
        static let spellingFixesLabel = "Spelling fixes"
        static let spellingFixesSublabel = "One per line"
        static let spellingFixesHint = "One per line, e.g. Groq: grog, grok"
        static let keyHint = "Stored in Keychain"
        static let keyPrompt = "gsk_… from console.groq.com"
        static let save = "Save"
        static let diagnostics = "Diagnostics…"
        static let systemDefaultMic = "System Default"

        static let permissionMicrophone = "Microphone"
        static let permissionAccessibility = "Accessibility"
        static let permissionInputMonitoring = "Input Monitoring"
        static let permissionAllowed = "Allowed"
        static let permissionNeeded = "Permission needed"
        static let permissionRetoggleNeeded = "Re-toggle"
        static let grantButton = "Grant"
        static let privacySettingsButton = "Privacy Settings"

        static let keyEmpty = "API key cannot be empty."
        static let keyInvalid = "Invalid key — should start with gsk_"
        static func keychainError(_ message: String) -> String { "Keychain error: \(message)" }
    }

    enum Errors {
        static let micDenied = "Mic access denied"
        static let micError = "Mic error"
        static let invalidKey = "Invalid API key"
        static let orgRestricted = "Organization restricted"
        static let resourceNotFound = "Resource not found"
        static let tryAgain = "Try again"
        static let recordingTooLarge = "Recording too large"
        static let requestRejected = "Request rejected"
        static let accessDenied = "Access denied"
        static let couldntProcessAudio = "Couldn't process audio"
        static let temporaryServiceIssue = "Temporary service issue"
        static let serviceAtCapacity = "Service at capacity"
        static let networkUnavailable = "Check connection"
        static let groqUnavailable = "Groq unavailable"
        static let transcriptionTimedOut = "Timed out"
        static let noSpeechDetected = "No speech detected"
        static let unexpectedTranscriptionError = "Unexpected transcription error"
    }
}
