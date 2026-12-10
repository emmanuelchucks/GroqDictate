import GroqDictateCore
import UIKit

/// One take at a time: record, transcribe, insert at the cursor. A take that
/// wasn't inserted stays on disk until Retry inserts it or a new take replaces it.
///
/// Every tap changes `phase` at once; the mic and the take's files are then
/// worked on one step at a time, in the order asked (`step`), and a take that
/// was abandoned (`takeNumber` moved on) does nothing more.
@MainActor
final class KeyboardDictation: ObservableObject {
    enum Phase: Equatable {
        case ready
        case starting
        case recording(since: Date)
        case transcribing
        case inserted
        case noSpeech
        /// Cancelled while recording; Undo keeps it for `TakeTiming.undoWindow`.
        case discarded
        case failed(String)
        case blocked(String)
    }

    @Published private(set) var phase: Phase = .ready
    /// "Starting…" is showing: the mic has been slow to open (`StartingCue`).
    @Published private(set) var startingCaptionShown = false
    /// The current or last take's loudness, held once it stops.
    @Published private(set) var readings = WaveformReadings()
    /// The last take's length, once it stops.
    @Published private(set) var takeDuration: TimeInterval?
    /// The last dictation inserted, while it can still be taken back.
    @Published private(set) var lastInserted: String?
    /// Deletes `text` if it is still right before the cursor.
    var removeBeforeCursor: (String) -> Bool = { _ in false }
    let microphone = WebMicrophone()
    /// Inserts at the cursor and returns exactly what went in.
    var insert: (String) -> String = { $0 }
    var hasFullAccess: () -> Bool = { false }

    private let client = GroqClient(policy: .iOS)
    private static let directory: URL = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()
    private let take = KeyboardDictation.directory.appendingPathComponent("take.flac")
    /// The take's readings, length and whether Retry can help, so a take
    /// reopened later keeps its shape and its answer.
    private let takeInfo = KeyboardDictation.directory.appendingPathComponent("take.json")

    private var takeNumber = 0
    private var lastStep: Task<Void, Never>?
    private var transcription: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var discardExpiry: Task<Void, Never>?
    private var startingCueTask: Task<Void, Never>?
    /// Keeps Starting up after the mic is live; cancelled if the keyboard closes.
    private var startingHold: Task<Void, Never>?
    private var startingCaptionShownAt: TimeInterval?
    /// A failure Retry can't help with (the audio can't be read) offers none.
    private var failureOffersRetry = true

    private struct TakeInfo: Codable {
        var readings: WaveformReadings
        var duration: TimeInterval
        var offersRetry: Bool
        var failure: String?
    }

    var canRetry: Bool {
        if case .failed = phase { return failureOffersRetry && FileManager.default.fileExists(atPath: take.path) }
        return false
    }

    /// Settles to what the keyboard can do now each time it's shown.
    func appear() {
        switch phase {
        case .starting, .recording, .transcribing, .failed, .discarded:
            return
        case .ready, .inserted, .noSpeech, .blocked:
            break
        }
        if !hasFullAccess() {
            phase = .blocked(KeyboardStrings.needsFullAccess)
        } else if apiKey.isEmpty {
            phase = .blocked(KeyboardStrings.needsKey)
        } else {
            phase = .ready
            // After any step still finishing an earlier take, which may delete it.
            step { dictation in
                guard dictation.phase == .ready,
                      FileManager.default.fileExists(atPath: dictation.take.path)
                else { return }
                dictation.phase = .failed(dictation.restoreTakeInfo())
            }
        }
    }

    /// The keyboard going away ends the take; its audio waits for Retry. A
    /// discarded take, or one still starting, is gone with it.
    func disappear() {
        switch phase {
        case .starting:
            takeNumber += 1
            startingHold?.cancel()
            endStartingCue()
            phase = .ready
        case .recording(let since):
            failureOffersRetry = true
            phase = .failed(IOSAppStrings.Recording.notTranscribed)
            stopMicrophone(startedAt: since)
        case .discarded:
            discardExpiry?.cancel()
            phase = .ready
            step { $0.deleteTake() }
        case .transcribing:
            // The text has nowhere to go; the take waits for Retry.
            transcription?.cancel()
        default:
            break
        }
    }

    func toggle() {
        switch phase {
        case .ready, .inserted, .noSpeech, .discarded, .failed:
            settleTask?.cancel()
            discardExpiry?.cancel()
            takeNumber += 1
            let number = takeNumber
            failureOffersRetry = true
            phase = .starting
            beginStartingCue(for: number)
            step { await $0.start(number) }
        case .recording(let since):
            phase = .transcribing
            let stopped = stopMicrophone(startedAt: since)
            transcription = Task {
                await stopped.value
                await transcribe()
            }
        case .starting, .transcribing, .blocked:
            break
        }
    }

    /// While recording, ends the take without inserting anything (a long one
    /// can be kept with Undo for a few seconds); while transcribing, stops
    /// waiting and keeps the take for Retry.
    func cancel() {
        switch phase {
        case .recording(let since):
            guard Date().timeIntervalSince(since) >= TakeTiming.undoableAfter else {
                phase = .ready
                stopMicrophone(startedAt: since, thenDelete: true)
                return
            }
            phase = .discarded
            let stopped = stopMicrophone(startedAt: since)
            discardExpiry = Task {
                await stopped.value
                try? await Task.sleep(for: .seconds(TakeTiming.undoWindow))
                guard !Task.isCancelled, phase == .discarded else { return }
                phase = .ready
                step { $0.deleteTake() }
            }
        case .transcribing:
            transcription?.cancel()
        default:
            break
        }
    }

    /// Keeps a cancelled take, as Stop would have.
    func undoDiscard() {
        guard phase == .discarded else { return }
        discardExpiry?.cancel()
        phase = .transcribing
        let pending = lastStep
        transcription = Task {
            await pending?.value
            await transcribe()
        }
    }

    func undoLastInsert() {
        guard let lastInserted, removeBeforeCursor(lastInserted) else { return }
        self.lastInserted = nil
    }

    func retry() {
        guard canRetry else { return }
        phase = .transcribing
        let pending = lastStep
        transcription = Task {
            await pending?.value
            await transcribe()
        }
    }

    private var apiKey: String {
        SharedKeychain.store.load(account: SharedKeychain.apiKeyAccount) ?? ""
    }

    // MARK: Steps on the mic and the take's files

    @discardableResult
    private func step(_ work: @escaping @MainActor (KeyboardDictation) async -> Void) -> Task<Void, Never> {
        let previous = lastStep
        let next = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
        lastStep = next
        return next
    }

    @discardableResult
    private func stopMicrophone(startedAt since: Date, thenDelete: Bool = false) -> Task<Void, Never> {
        let end = Date()
        return step { dictation in
            try? await dictation.microphone.stop()
            dictation.takeDuration = max(0, end.timeIntervalSince(since))
            dictation.saveTakeInfo()
            if thenDelete { dictation.deleteTake() }
        }
    }

    private func start(_ number: Int) async {
        guard number == takeNumber else { return }
        deleteTake()
        readings = WaveformReadings(endingAt: ProcessInfo.processInfo.systemUptime)
        takeDuration = nil
        // WebKit hands over the raw mic with no gain control, hence its own scale.
        microphone.onAudio = { [weak self] samples, sampleRate in
            self?.readings.append(samples: samples, sampleRate: sampleRate, endingAt: ProcessInfo.processInfo.systemUptime, scale: .webKitMic)
        }
        do {
            try await microphone.start(writingTo: take)
            let liveAt = Date()
            if number == takeNumber {
                startingCueTask?.cancel()
                let shownFor = startingCaptionShownAt.map { ProcessInfo.processInfo.systemUptime - $0 }
                let hold = StartingCue.holdAfterLive(shownFor: shownFor)
                if hold > 0 {
                    let wait = Task { _ = try? await Task.sleep(for: .seconds(hold)) }
                    startingHold = wait
                    await wait.value
                }
            }
            guard number == takeNumber else {
                // The keyboard closed while the mic was opening.
                try? await microphone.stop()
                deleteTake()
                return
            }
            endStartingCue()
            phase = .recording(since: liveAt)
        } catch {
            guard number == takeNumber else { return }
            endStartingCue()
            deleteTake()
            failureOffersRetry = false
            phase = .failed(SharedStrings.micDenied)
        }
    }

    private func saveTakeInfo(failure: String? = nil) {
        let info = TakeInfo(readings: readings, duration: takeDuration ?? 0, offersRetry: failureOffersRetry, failure: failure)
        try? JSONEncoder().encode(info).write(to: takeInfo, options: .atomic)
    }

    /// Brings back a saved take's shape and whether Retry helps; returns what to say about it.
    private func restoreTakeInfo() -> String {
        guard let data = try? Data(contentsOf: takeInfo),
              let info = try? JSONDecoder().decode(TakeInfo.self, from: data)
        else {
            readings = WaveformReadings()
            takeDuration = nil
            failureOffersRetry = true
            return IOSAppStrings.Recording.notTranscribed
        }
        readings = info.readings
        takeDuration = info.duration > 0 ? info.duration : nil
        failureOffersRetry = info.offersRetry
        return info.failure ?? IOSAppStrings.Recording.notTranscribed
    }

    private func deleteTake() {
        try? FileManager.default.removeItem(at: take)
        try? FileManager.default.removeItem(at: takeInfo)
    }

    // MARK: Starting cue

    private func beginStartingCue(for number: Int) {
        endStartingCue()
        startingCueTask = Task {
            try? await Task.sleep(for: .seconds(StartingCue.grace))
            guard !Task.isCancelled, number == takeNumber, phase == .starting else { return }
            startingCaptionShownAt = ProcessInfo.processInfo.systemUptime
            startingCaptionShown = true
        }
    }

    private func endStartingCue() {
        startingCueTask?.cancel()
        startingCueTask = nil
        startingHold = nil
        startingCaptionShownAt = nil
        startingCaptionShown = false
    }

    // MARK: Transcription

    private func transcribe() async {
        phase = .transcribing
        let key = apiKey
        let client = client
        let fixes = SpellingFixes(SharedKeychain.store.load(account: SharedKeychain.spellingFixesAccount) ?? "")
        do {
            let (_, text) = try await PartTranscription.run(take, transcribe: { url, prompt in
                try await client.transcribe(fileURL: url, apiKey: key, prompt: prompt)
            })
            let fixed = fixes.apply(to: text).trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            deleteTake()
            guard !fixed.isEmpty else {
                settle(after: .noSpeech)
                return
            }
            lastInserted = insert(fixed)
            UIPasteboard.general.string = fixed
            settle(after: .inserted)
        } catch where Task.isCancelled {
            fail(IOSAppStrings.Recording.notTranscribed, offersRetry: true)
        } catch let error as GroqError {
            let shown = error.presentation
            fail(shown.message, offersRetry: shown.remedy == .retry || shown.remedy == .settings)
        } catch {
            fail(SharedStrings.audioSaved, offersRetry: true)
        }
    }

    private func fail(_ message: String, offersRetry: Bool) {
        failureOffersRetry = offersRetry
        saveTakeInfo(failure: offersRetry ? nil : message)
        phase = .failed(message)
    }

    /// A result shows for a moment, then the keyboard is ready again.
    private func settle(after result: Phase) {
        phase = result
        settleTask = Task {
            try? await Task.sleep(for: .seconds(TakeTiming.resultShownOnPhone))
            guard !Task.isCancelled, phase == result else { return }
            phase = .ready
        }
    }
}

enum KeyboardStrings {
    static let needsFullAccess = "Turn on Allow Full Access for GroqDictate in Settings › General › Keyboard"
    static let needsKey = "Add your Groq API key in the GroqDictate app"
    static let inserted = "Inserted"
}
