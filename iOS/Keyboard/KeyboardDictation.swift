import GroqDictateCore
import UIKit

/// One take at a time: record, transcribe, insert at the cursor. A take that
/// wasn't inserted stays on disk until Retry inserts it or a new take replaces it.
@MainActor
final class KeyboardDictation: ObservableObject {
    enum Phase: Equatable {
        case ready
        case starting
        case recording(since: Date)
        case transcribing
        case inserted
        case failed(String)
        case blocked(String)
    }

    @Published private(set) var phase: Phase = .ready
    let microphone = WebMicrophone()
    var insert: (String) -> Void = { _ in }
    var hasFullAccess: () -> Bool = { false }

    private let client = GroqClient(policy: .iOS)
    private let take: URL = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("take.flac")
    }()
    private var settleTask: Task<Void, Never>?

    var canRetry: Bool {
        if case .failed = phase { return FileManager.default.fileExists(atPath: take.path) }
        return false
    }

    /// Settles to what the keyboard can do now each time it's shown.
    func appear() {
        switch phase {
        case .starting, .recording, .transcribing, .failed:
            return
        case .ready, .inserted, .blocked:
            break
        }
        if !hasFullAccess() {
            phase = .blocked(KeyboardStrings.needsFullAccess)
        } else if apiKey.isEmpty {
            phase = .blocked(KeyboardStrings.needsKey)
        } else if FileManager.default.fileExists(atPath: take.path) {
            phase = .failed(IOSAppStrings.Recording.notTranscribed)
        } else {
            phase = .ready
        }
    }

    /// The keyboard going away ends the take; its audio waits for Retry.
    func disappear() {
        guard case .recording = phase else { return }
        Task {
            try? await microphone.stop()
            phase = .failed(IOSAppStrings.Recording.notTranscribed)
        }
    }

    func toggle() {
        switch phase {
        case .ready, .inserted, .failed:
            Task { await start() }
        case .recording:
            Task { await stopAndTranscribe() }
        case .starting, .transcribing, .blocked:
            break
        }
    }

    func retry() {
        guard canRetry else { return }
        Task { await transcribe() }
    }

    private var apiKey: String {
        SharedKeychain.store.load(account: SharedKeychain.apiKeyAccount) ?? ""
    }

    private func start() async {
        settleTask?.cancel()
        try? FileManager.default.removeItem(at: take)
        phase = .starting
        do {
            try await microphone.start(writingTo: take)
            phase = .recording(since: Date())
        } catch {
            try? FileManager.default.removeItem(at: take)
            phase = .failed(IOSAppStrings.Errors.micDenied)
        }
    }

    private func stopAndTranscribe() async {
        phase = .transcribing
        try? await microphone.stop()
        await transcribe()
    }

    private func transcribe() async {
        phase = .transcribing
        let key = apiKey
        let fixes = SpellingFixes(SharedKeychain.store.load(account: SharedKeychain.spellingFixesAccount) ?? "")
        do {
            let result = try await client.transcribe(fileURL: take, apiKey: key)
            let text = await TranscriptCleanup.cleaned(
                result,
                voicedSeconds: { [take] ranges in await SpeechCheck.voicedSeconds(in: ranges, fileURL: take) },
                retranscribe: { [client, take] range in
                    guard let clip = await AudioClip.m4a(from: take, range: range) else { return nil }
                    defer { try? FileManager.default.removeItem(at: clip) }
                    return try? await client.transcribe(fileURL: clip, apiKey: key).text
                }
            )
            let fixed = fixes.apply(to: text).trimmingCharacters(in: .whitespacesAndNewlines)
            try? FileManager.default.removeItem(at: take)
            guard !fixed.isEmpty else {
                settle(after: .failed(IOSAppStrings.Errors.noSpeechDetected))
                return
            }
            insert(fixed)
            UIPasteboard.general.string = fixed
            settle(after: .inserted)
        } catch let error as GroqError {
            phase = .failed(IOSAppStrings.message(for: error))
        } catch {
            phase = .failed(IOSAppStrings.Transcription.audioSafe)
        }
    }

    /// A result shows for a moment, then the keyboard is ready again.
    private func settle(after result: Phase) {
        phase = result
        settleTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, phase == result else { return }
            phase = .ready
        }
    }
}

enum KeyboardStrings {
    static let needsFullAccess = "Turn on Allow Full Access for GroqDictate in Settings › General › Keyboard"
    static let needsKey = "Add your Groq API key in the GroqDictate app"
    static let inserted = "Inserted"
    static let retry = "Retry"
}
