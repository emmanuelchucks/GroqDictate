import AVFoundation
import GroqDictateCore
import os
import UIKit
import UserNotifications

/// One take at a time: record, transcribe, insert at the cursor. A take that
/// wasn't inserted stays on disk and is transcribed again each time the
/// keyboard reopens, until it goes in or a new take replaces it.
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
        /// Transcribed after the keyboard reopened somewhere other than where the
        /// take began: one tap puts it in (it's on the clipboard too).
        case readyToInsert(String)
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
    /// Why a take is being finished now rather than when it stopped, for the status line.
    @Published private(set) var resumeNote: String?
    /// The text before the cursor, to tell whether a reopened keyboard is back
    /// where the take began. (iOS gives a field a new `documentIdentifier`
    /// each time you come back to it, so that can't tell.)
    var textBeforeCursor: () -> String? = { nil }
    /// Deletes `text` if it is still right before the cursor.
    var removeBeforeCursor: (String) -> Bool = { _ in false }
    let microphone = WebMicrophone()
    /// Inserts at the cursor and returns exactly what went in.
    var insert: (String) -> String = { $0 }
    var hasFullAccess: () -> Bool = { false }

    private let client = GroqClient(policy: .iOS)
    /// What happened to a take, in the device log (never its words): the
    /// keyboard has no other record, since it can't share the app's files.
    private let log = Logger(subsystem: "com.groqdictate.ios.keyboard", category: "take")
    private static let directory: URL = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()
    private let take = KeyboardDictation.directory.appendingPathComponent("take.aac")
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
    private var takeBeganAfter: String?
    private var stoppedByLeaving = false
    private var takeInfoSavedAt: TimeInterval = 0

    private struct TakeInfo: Codable {
        var readings: WaveformReadings
        var duration: TimeInterval
        var offersRetry: Bool
        var failure: String?
        var beganAfter: String?
        var stoppedByLeaving: Bool?
        /// Saved while a transcription runs. Found on opening, it means iOS
        /// ended the keyboard mid-way (as it does past its memory limit), and
        /// trying again by itself could end it on every open.
        var transcribing: Bool?
    }

    /// The phase without its words, for the log.
    private var phaseName: String {
        switch phase {
        case .ready: return "ready"
        case .starting: return "starting"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        case .inserted: return "inserted"
        case .noSpeech: return "noSpeech"
        case .discarded: return "discarded"
        case .readyToInsert: return "readyToInsert"
        case .failed: return "failed"
        case .blocked: return "blocked"
        }
    }

    var canRetry: Bool {
        if case .failed = phase { return failureOffersRetry && FileManager.default.fileExists(atPath: take.path) }
        return false
    }

    /// Settles to what the keyboard can do now each time it's shown, and
    /// finishes a take left on disk: one stopped by leaving the keyboard, or
    /// one whose upload failed in a way Retry can help.
    func appear() {
        log.notice("appear phase=\(self.phaseName, privacy: .public) take=\(FileManager.default.fileExists(atPath: self.take.path))")
        switch phase {
        case .starting, .recording, .transcribing, .discarded, .readyToInsert:
            return
        case .ready, .inserted, .noSpeech, .blocked, .failed:
            break
        }
        if !hasFullAccess() {
            phase = .blocked(KeyboardStrings.needsFullAccess)
        } else if apiKey.isEmpty {
            phase = .blocked(KeyboardStrings.needsKey)
        } else {
            if case .failed = phase {} else { phase = .ready }
            // After any step still finishing an earlier take, which may delete it.
            step { dictation in
                switch dictation.phase {
                case .ready, .failed: break
                default: return
                }
                guard FileManager.default.fileExists(atPath: dictation.take.path) else {
                    dictation.phase = .ready
                    return
                }
                let (message, endedWhileTranscribing) = dictation.restoreTakeInfo()
                dictation.log.notice("resume left=\(dictation.stoppedByLeaving) retry=\(dictation.failureOffersRetry) endedWhileTranscribing=\(endedWhileTranscribing)")
                guard dictation.failureOffersRetry, !endedWhileTranscribing else {
                    dictation.phase = .failed(message)
                    return
                }
                dictation.resumeNote = dictation.stoppedByLeaving ? KeyboardStrings.stoppedWhenYouLeft : nil
                dictation.phase = .transcribing
                dictation.transcription = Task { await dictation.transcribe(resumed: true) }
            }
        }
    }

    /// The keyboard going away ends the take; its audio waits for Retry. A
    /// discarded take, or one still starting, is gone with it.
    func disappear() {
        log.notice("disappear phase=\(self.phaseName, privacy: .public)")
        switch phase {
        case .starting:
            takeNumber += 1
            startingHold?.cancel()
            endStartingCue()
            phase = .ready
        case .recording(let since):
            failureOffersRetry = true
            stoppedByLeaving = true
            phase = .failed(IOSAppStrings.Recording.notTranscribed)
            stopMicrophone(startedAt: since)
            Self.tellStoppedByLeaving()
        case .discarded:
            discardExpiry?.cancel()
            phase = .ready
            step { $0.deleteTake() }
        case .transcribing:
            // The text has nowhere to go; the take is transcribed again on the next open.
            transcription?.cancel()
            saveTakeInfo()
        default:
            break
        }
    }

    func toggle() {
        switch phase {
        case .ready, .inserted, .noSpeech, .discarded, .failed, .readyToInsert:
            settleTask?.cancel()
            resumeNote = nil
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

    /// Puts a take finished after reopening in at the cursor.
    func insertWaiting() {
        guard case .readyToInsert(let text) = phase else { return }
        lastInserted = insert(text)
        resumeNote = nil
        settle(after: .inserted)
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
        takeBeganAfter = textBeforeCursor()
        stoppedByLeaving = false
        // WebKit hands over the raw mic with no gain control, hence its own scale.
        microphone.onAudio = { [weak self] samples, sampleRate in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            readings.append(samples: samples, sampleRate: sampleRate, endingAt: now, scale: .webKitMic)
            // iOS can end the keyboard mid-take without warning; what's saved here is what reopening finds.
            if now - takeInfoSavedAt >= 1 {
                takeInfoSavedAt = now
                saveTakeInfo(cutOffIfFound: true)
            }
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

    /// `cutOffIfFound`: saved mid-take, so a take found with this info was ended by leaving.
    private func saveTakeInfo(failure: String? = nil, cutOffIfFound: Bool = false, transcribing: Bool = false) {
        let info = TakeInfo(
            readings: readings, duration: takeDuration ?? 0, offersRetry: failureOffersRetry, failure: failure,
            beganAfter: takeBeganAfter, stoppedByLeaving: stoppedByLeaving || cutOffIfFound, transcribing: transcribing
        )
        try? JSONEncoder().encode(info).write(to: takeInfo, options: .atomic)
    }

    /// Brings back a saved take's shape and whether Retry helps; returns what
    /// to say about it, and whether the keyboard was ended while transcribing it.
    private func restoreTakeInfo() -> (message: String, endedWhileTranscribing: Bool) {
        guard let data = try? Data(contentsOf: takeInfo),
              let info = try? JSONDecoder().decode(TakeInfo.self, from: data)
        else {
            readings = WaveformReadings()
            takeDuration = nil
            failureOffersRetry = true
            takeBeganAfter = nil
            stoppedByLeaving = false
            return (IOSAppStrings.Recording.notTranscribed, false)
        }
        readings = info.readings
        takeDuration = info.duration > 0 ? info.duration : Self.length(of: take)
        failureOffersRetry = info.offersRetry
        takeBeganAfter = info.beganAfter
        stoppedByLeaving = info.stoppedByLeaving ?? false
        return (info.failure ?? IOSAppStrings.Recording.notTranscribed, info.transcribing ?? false)
    }

    /// The most memory this keyboard has used, as iOS counts it against the
    /// limit it ends the keyboard at (77 MB on the XR); -1 if unreadable.
    private static var peakFootprintMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.ledger_phys_footprint_peak / 1_048_576) : -1
    }

    /// The length of a take whose keyboard ended before it could note it.
    private static func length(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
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

    /// `resumed`: finishing a take after the keyboard reopened, when the cursor
    /// may be somewhere else; it goes straight in only if the text before the
    /// cursor is what it was when the take began.
    private func transcribe(resumed: Bool = false) async {
        phase = .transcribing
        saveTakeInfo(transcribing: true)
        defer { log.notice("memory peak so far \(Self.peakFootprintMB) MB") }
        let key = apiKey
        let client = client
        let fixes = SpellingFixes(SharedKeychain.store.load(account: SharedKeychain.spellingFixesAccount) ?? "")
        do {
            let log = log
            let (_, text) = try await PartTranscription.run(
                take,
                gemini: SharedKeychain.gemini(fixes: fixes),
                transcribe: { url, prompt in
                    try await client.transcribe(fileURL: url, apiKey: key, prompt: prompt)
                },
                onGemini: { report in
                    log.notice("gemini \(report.outcome.diagnosticCode, privacy: .public) \(Int(report.elapsedSeconds * 1000))ms")
                }
            )
            let fixed = fixes.apply(to: text).trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            deleteTake()
            guard !fixed.isEmpty else {
                log.notice("transcribed: no speech")
                settle(after: .noSpeech)
                return
            }
            UIPasteboard.general.string = fixed
            if resumed, textBeforeCursor() != takeBeganAfter {
                log.notice("transcribed: waiting for Insert")
                phase = .readyToInsert(fixed)
                return
            }
            log.notice("transcribed: inserted resumed=\(resumed)")
            lastInserted = insert(fixed)
            resumeNote = nil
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
        log.notice("failed retry=\(offersRetry)")
        resumeNote = nil
        failureOffersRetry = offersRetry
        saveTakeInfo(failure: offersRetry ? nil : message)
        phase = .failed(message)
    }

    /// iOS ends a keyboard's mic when the keyboard closes; this says so at
    /// once, where the user is, using the app's notification permission.
    private static func tellStoppedByLeaving() {
        let content = UNMutableNotificationContent()
        content.title = KeyboardStrings.stoppedTitle
        content.body = KeyboardStrings.stoppedBody
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "keyboard-stopped", content: content, trigger: nil)
        )
    }

    /// A result shows for a moment, then the keyboard is ready again.
    private func settle(after result: Phase) {
        resumeNote = nil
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
    static let insert = "Insert"
    static let readyToInsert = "Ready to insert"
    static let stoppedWhenYouLeft = "Stopped when you left"
    static let stoppedTitle = "Dictation stopped"
    static let stoppedBody = "The keyboard records only while it's open. What you said is saved."
}
