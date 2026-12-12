import AVFoundation
import CallKit
import Foundation
import GroqDictateCore
import UIKit
import UserNotifications

@MainActor
final class GroqDictateAppModel: ObservableObject {
    static let shared = GroqDictateAppModel()
    @Published private(set) var sessions: [RecordingSession] = []
    @Published private(set) var currentSessionID: UUID?
    /// The current recording's length, ticking each second. Its own object, so
    /// only the views that show it redraw each second, not the whole list.
    let clock = RecorderClock()
    /// A cancelled take while its Undo is offered; its row is hidden meanwhile.
    @Published private(set) var discardedTake: DiscardedTake?
    private var discardExpiry: Task<Void, Never>?
    /// "Starting…" is on the dock: the mic has been slow to open (`StartingCue`).
    @Published private(set) var startingCaptionShown = false
    /// The mic is live but the dock keeps Starting up so it doesn't flash.
    /// Display only: recording itself has begun.
    @Published private(set) var holdsStartingCue = false
    private var startingCaptionShownAt: TimeInterval?
    private var startingCueTask: Task<Void, Never>?
    @Published private(set) var lifecycle: RecordingLifecycle = .idle {
        didSet {
            guard lifecycle != oldValue else { return }
            switch lifecycle {
            case .starting: beginStartingCue()
            case .recording where oldValue == .starting: holdStartingCue()
            case .recording: break
            case .idle, .stopping, .interrupted, .resuming: resetStartingCue()
            }
            if lifecycle == .recording {
                levels.start { [capture] in capture.level }
            } else if oldValue == .recording {
                levels.stop()
            }
        }
    }
    /// The mic's recent loudness, for the dock; kept after Stop so the take's
    /// shape can stay on screen while it transcribes.
    let levels = RecorderLevels()
    @Published private(set) var apiKey: String
    @Published private(set) var transcriptionEngine: TranscriptionEngine
    @Published private(set) var geminiAPIKey: String
    @Published private(set) var spellingFixesText: String
    @Published private(set) var spellingFixes: SpellingFixes
    @Published private(set) var audioRetention: AudioRetentionPolicy
    @Published private(set) var stoppedSessionID: UUID?
    @Published private(set) var copiedSessionID: UUID?
    @Published private var clipboardCopy: ClipboardCopy?
    @Published var errorMessage: String?

    private let store: SessionStore
    private let capture = AudioCaptureService()
    private let client = GroqClient(policy: .iOS)
    private let keychain = SharedKeychain.store
    private let callObserver = CXCallObserver()
    private lazy var processing = SerialRunner<UUID> { [unowned self] sessionID in
        await performProcessing(sessionID: sessionID)
    }
    private var activeSegmentID: UUID?
    private var rotationTask: Task<Void, Never>?
    private var elapsedTask: Task<Void, Never>?
    private var interruptionFinalizationTask: Task<Void, Never>?
    private var stopUptimes: [UUID: TimeInterval] = [:]
    private var pendingClipboardCopy: PendingClipboardCopy?
    private var notifiedPendingSessionID: UUID?
    private var hasRestored = false
    private var restorationTask: Task<Void, Never>?
    private var pasteboardTask: Task<Void, Never>?
    /// Five minutes; launching with `-part-seconds N` shortens it for device tests.
    private let segmentDuration: Duration = {
        let override = UserDefaults.standard.double(forKey: "part-seconds")
        return .seconds(override > 0 ? max(10, override) : 5 * 60)
    }()
    private static let spellingFixesDefaultsKey = "spelling-fixes"
    private static let pendingClipboardCopyDefaultsKey = "pending-clipboard-copy"

    init() {
        do {
            store = try SessionStore()
        } catch {
            fatalError("Could not create recording store: \(error)")
        }
        apiKey = keychain.load(account: SharedKeychain.apiKeyAccount) ?? ""
        transcriptionEngine = SharedKeychain.engine
        geminiAPIKey = keychain.load(account: SharedKeychain.geminiKeyAccount) ?? ""
        let fixesText = UserDefaults.standard.string(forKey: Self.spellingFixesDefaultsKey) ?? ""
        spellingFixesText = fixesText
        spellingFixes = SpellingFixes(fixesText)
        SharedKeychain.shareSpellingFixes(fixesText)
        audioRetention = AudioRetentionPolicy.resolved(
            UserDefaults.standard.string(forKey: AudioRetentionPolicy.userDefaultsKey)
        )
        pendingClipboardCopy = PendingClipboardCopy.load(from: .standard, key: Self.pendingClipboardCopyDefaultsKey)
        capture.onInterruption = { [weak self] event in
            self?.handleInterruption(event)
        }
        pasteboardTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIPasteboard.changedNotification) {
                self?.refreshClipboardState()
            }
        }
    }

    deinit {
        pasteboardTask?.cancel()
    }

    /// The list's recordings: all but a cancelled take waiting out its Undo.
    var listedSessions: [RecordingSession] {
        guard let hidden = discardedTake?.sessionID else { return sessions }
        return sessions.filter { $0.id != hidden }
    }

    var currentSession: RecordingSession? { sessions.first { $0.id == currentSessionID } }
    var stoppedSession: RecordingSession? { stoppedSessionID.flatMap(session(id:)) }

    func session(id: UUID) -> RecordingSession? {
        sessions.first { $0.id == id }
    }

    func audioURL(sessionID: UUID, fileName: String) -> URL {
        store.audioURL(sessionID: sessionID, fileName: fileName)
    }

    func hasAudio(sessionID: UUID, fileName: String) async -> Bool {
        await store.hasAudio(sessionID: sessionID, fileName: fileName)
    }

    func toggleRecording() {
        switch lifecycle.requestToggle() {
        case .start:
            Task { await startSession() }
        case .stop:
            if let duration = currentSession?.duration {
                clock.elapsed = duration
            }
            Task { await stopSession() }
        case nil:
            break
        }
    }

    /// The session's state as the UI should show it. For the active recording,
    /// `lifecycle` changes on the main actor before disk updates finish, so
    /// the list row and dock switch in the same frame.
    nonisolated static func displayState(
        for session: RecordingSession,
        currentSessionID: UUID?,
        lifecycle: RecordingLifecycle
    ) -> RecordingSession.State {
        guard session.id == currentSessionID else { return session.state }
        switch lifecycle {
        case .stopping:
            return .processing
        case .interrupted:
            return .interrupted
        case .recording:
            return .recording
        case .idle, .starting, .resuming:
            return session.state
        }
    }

    func displayState(for session: RecordingSession) -> RecordingSession.State {
        Self.displayState(for: session, currentSessionID: currentSessionID, lifecycle: lifecycle)
    }

    func saveSettings(
        apiKey: String,
        spellingFixes: String,
        audioRetention: AudioRetentionPolicy? = nil,
        engine: TranscriptionEngine? = nil,
        geminiAPIKey: String? = nil
    ) -> String? {
        let engine = engine ?? transcriptionEngine
        let geminiKey = (geminiAPIKey ?? self.geminiAPIKey).trimmingCharacters(in: .whitespacesAndNewlines)
        if engine == .gemini, geminiKey.isEmpty { return IOSAppStrings.Settings.geminiKeyMissing }
        do {
            let normalizedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedKey != self.apiKey {
                try keychain.save(normalizedKey, account: SharedKeychain.apiKeyAccount)
            }
            if geminiKey != self.geminiAPIKey {
                try keychain.save(geminiKey, account: SharedKeychain.geminiKeyAccount)
                self.geminiAPIKey = geminiKey
            }
            if engine != transcriptionEngine {
                try keychain.save(engine.rawValue, account: SharedKeychain.engineAccount)
                transcriptionEngine = engine
            }
            let fixesText = spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(fixesText, forKey: Self.spellingFixesDefaultsKey)
            SharedKeychain.shareSpellingFixes(fixesText)
            self.apiKey = normalizedKey
            let fixesChanged = fixesText != spellingFixesText
            spellingFixesText = fixesText
            self.spellingFixes = SpellingFixes(fixesText)
            if fixesChanged {
                clipboardCopy = nil
            }
            if let audioRetention {
                UserDefaults.standard.set(audioRetention.rawValue, forKey: AudioRetentionPolicy.userDefaultsKey)
                self.audioRetention = audioRetention
                Task { await self.pruneExpiredAudioIfNeeded() }
            }
            retryAll()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Failed parts become pending again only on a retry, so a run that is
    /// already going doesn't re-upload a part that just failed.
    func retry(_ sessionID: UUID) {
        Task {
            if let session = try? await store.update(sessionID, { session in
                for index in session.segments.indices where session.segments[index].state == .failed {
                    session.segments[index].state = .pending
                }
            }) {
                replace(session)
            }
            await process(sessionID: sessionID)
        }
    }

    func canRetry(_ session: RecordingSession) -> Bool {
        session.pendingCount > 0 && session.id != currentSessionID && !processing.isRunning(session.id)
    }

    func retryAll() {
        for session in sessions where canRetry(session) {
            retry(session.id)
        }
    }

    /// The transcript as shown and copied. Fixes apply here rather than when
    /// stored, so editing the list fixes older recordings too.
    func text(of session: RecordingSession) -> String {
        spellingFixes.apply(to: session.transcript)
    }

    func copyTranscript(_ session: RecordingSession) {
        UIPasteboard.general.string = text(of: session)
        clipboardCopy = ClipboardCopy(sessionID: session.id, changeCount: UIPasteboard.general.changeCount)
        clearPendingClipboardCopy()
    }

    /// Groq's text before cleaning, for recovering a wrong removal.
    func copyOriginalTranscript(_ session: RecordingSession) {
        guard let original = session.originalTranscript else { return }
        UIPasteboard.general.string = original
        clipboardCopy = nil
        clearPendingClipboardCopy()
    }

    /// True until anything else is copied; the change count says so without
    /// reading the pasteboard.
    func isOnClipboard(_ sessionID: UUID) -> Bool {
        clipboardCopy?.sessionID == sessionID && clipboardCopy?.changeCount == UIPasteboard.general.changeCount
    }

    func refreshClipboardState() {
        guard let clipboardCopy, clipboardCopy.changeCount != UIPasteboard.general.changeCount else { return }
        self.clipboardCopy = nil
    }

    func canDelete(_ session: RecordingSession) -> Bool {
        session.id != currentSessionID && !processing.isRunning(session.id)
    }

    func delete(_ sessionID: UUID) async {
        guard let session = session(id: sessionID), canDelete(session) else { return }
        do {
            try await store.delete(sessionID)
            sessions.removeAll { $0.id == sessionID }
            if stoppedSessionID == sessionID { stoppedSessionID = nil }
            if pendingClipboardCopy?.sessionID == sessionID {
                clearPendingClipboardCopy()
                clearTranscriptNotifications()
            }
        } catch {
            errorMessage = "Couldn't delete the recording"
        }
    }

    /// The one way into `.resuming`: the Resume button, iOS's
    /// interruption-ended notice and returning to the app all come here.
    func resume(reportsFailure: Bool = true) {
        guard currentSessionID != nil, lifecycle.beginResume() else { return }
        Task { await resumeInterruptedSession(reportsFailure: reportsFailure) }
    }

    /// iOS often sends no interruption-ended notice (alarms, timers), so
    /// coming back to the app resumes too, but not during a call, which
    /// keeps the mic; there the Resume button stays.
    func resumeAfterReturningToApp() {
        guard callObserver.calls.isEmpty else { return }
        resume(reportsFailure: false)
    }

    /// Runs on `UIApplication.didBecomeActiveNotification`, where iOS
    /// guarantees `applicationState == .active` so pasteboard writes take.
    func appDidBecomeActive() {
        refreshClipboardState()
        clearTranscriptNotifications()
        resumeAfterReturningToApp()
        if hasRestored {
            copyPendingTranscriptIfActive()
        } else {
            Task { await prepareForVisibleApp() }
        }
    }

    func prepareForVisibleApp() async {
        guard UIApplication.shared.applicationState == .active else { return }
        clearTranscriptNotifications()
        await prepare()
        copyPendingTranscriptIfActive()
    }

    func appDidEnterBackground() {
        if lifecycle != .stopping, stoppedSession?.state != .processing {
            stoppedSessionID = nil
            copiedSessionID = nil
        }
    }

    private func prepare() async {
        if let restorationTask {
            await restorationTask.value
            return
        }
        guard !hasRestored else { return }
        let task = Task { @MainActor in
            TimingDiagnostics.shared.record(.restorationStarted)
            await restore()
            hasRestored = true
            TimingDiagnostics.shared.record(.restorationFinished)
        }
        restorationTask = task
        await task.value
        restorationTask = nil
    }

    private func restore() async {
        do {
            sessions = capture.isRecording
                ? try await store.loadAll()
                : try await store.recoverInterruptedSessions()
            await pruneExpiredAudioIfNeeded()
            if !apiKey.isEmpty { retryAll() }
        } catch {
            errorMessage = "Saved recordings could not be loaded"
        }
    }

    private func pruneExpiredAudioIfNeeded() async {
        guard let cutoff = audioRetention.cutoffDate() else { return }
        let activeIDs: Set<UUID> = currentSessionID.map { [$0] } ?? []
        _ = try? await store.pruneExpiredAudio(olderThan: cutoff, skipping: activeIDs)
    }

    private func startSession(requestPermission: Bool = true) async {
        if discardedTake?.captureEnded == true { await deleteDiscarded() }
        stoppedSessionID = nil
        copiedSessionID = nil
        clearPendingClipboardCopy()
        clearTranscriptNotifications()
        // Asked here, while the user is looking at the app, without holding
        // up the recording; the transcript-ready notification is what tells
        // them the text is ready after they leave.
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        let granted = requestPermission
            ? await capture.requestPermission()
            : AVAudioApplication.shared.recordPermission == .granted
        guard granted else {
            lifecycle = .idle
            errorMessage = SharedStrings.micDenied
            return
        }

        var createdID: UUID?
        do {
            let created = try await store.createSession()
            createdID = created.id
            let session = try await startSegment(sessionID: created.id, stateIfRefused: .failed)
            currentSessionID = session.id
            levels.reset()
            lifecycle = .recording
            TimingDiagnostics.shared.record(.recordingStarted, sessionID: session.id)
            replace(session)
            startElapsedAndRotation()
        } catch {
            TimingDiagnostics.shared.record(.recordingStartFailed, sessionID: createdID, code: Self.diagnosticCode(error))
            // A session that never recorded has nothing to keep.
            if let createdID {
                try? await store.delete(createdID)
                sessions.removeAll { $0.id == createdID }
            }
            currentSessionID = nil
            lifecycle = .idle
            errorMessage = error.localizedDescription
        }
    }

    /// Reserves a new take durably, then starts the recorder into its file.
    /// If the recorder refuses, the reservation is removed again.
    private func startSegment(
        sessionID: UUID,
        stateIfRefused: RecordingSession.State
    ) async throws -> RecordingSession {
        let reserved = try await store.update(sessionID) { session in
            session.segments.append(.firstOfTake(in: session))
            session.state = .recording
        }
        guard let segment = reserved.segments.last else { throw AudioCaptureService.CaptureError.couldNotStart }
        do {
            try capture.start(fileURL: store.audioURL(sessionID: sessionID, fileName: segment.fileName))
        } catch {
            if let restored = try? await store.update(sessionID, { session in
                session.segments.removeAll { $0.id == segment.id }
                session.state = stateIfRefused
            }) {
                replace(restored)
            }
            throw error
        }
        activeSegmentID = segment.id
        errorMessage = nil
        return reserved
    }

    private func stopSession() async {
        guard let sessionID = await endCapture() else { return }
        await keep(sessionID)
    }

    /// Stops the recorder and ends the live part. The recording is left
    /// finished and waiting to transcribe, so if the app dies before the next
    /// step, relaunch transcribes it rather than losing it.
    private func endCapture() async -> UUID? {
        lifecycle = .stopping
        let pendingRotation = rotationTask
        pendingRotation?.cancel()
        rotationTask = nil
        elapsedTask?.cancel()
        if let pendingRotation {
            await pendingRotation.value
        }
        if let interruptionFinalizationTask {
            await interruptionFinalizationTask.value
            self.interruptionFinalizationTask = nil
        }
        guard let sessionID = currentSessionID else {
            lifecycle = .idle
            return nil
        }
        capture.stop()
        TimingDiagnostics.shared.record(.recordingStopped, sessionID: sessionID)
        stopUptimes[sessionID] = ProcessInfo.processInfo.systemUptime
        await endActiveSegment(sessionID: sessionID, sessionState: .processing)
        if discardedTake?.sessionID != sessionID {
            stoppedSessionID = sessionID
        }
        currentSessionID = nil
        clock.elapsed = 0
        lifecycle = .idle
        return sessionID
    }

    /// What Stop does with a finished recording: transcribe it and copy the text.
    private func keep(_ sessionID: UUID) async {
        stoppedSessionID = sessionID
        setPendingClipboardCopy(PendingClipboardCopy(sessionID: sessionID, stoppedAt: Date()))
        await process(sessionID: sessionID)
    }

    // MARK: Cancel

    /// Cancel while recording, as Esc on the Mac: a take of ten seconds or
    /// more (or with finished parts) is held for five seconds with Undo, which
    /// keeps it as if Stop had been pressed; a shorter one is dropped at once.
    func cancelRecording() {
        guard lifecycle == .recording, let session = currentSession else { return }
        let canUndo = clock.elapsed >= TakeTiming.undoableAfter || session.segments.count > 1
        discardedTake = DiscardedTake(sessionID: session.id, duration: clock.elapsed, canUndo: canUndo)
        Task { await discardSession() }
    }

    func undoDiscard() {
        guard let take = discardedTake, take.canUndo else { return }
        discardExpiry?.cancel()
        discardExpiry = nil
        discardedTake = nil
        TimingDiagnostics.shared.record(.discardUndone, sessionID: take.sessionID)
        // Before the recorder has finished stopping, discardSession keeps it.
        if take.captureEnded {
            Task { await keep(take.sessionID) }
        }
    }

    private func discardSession() async {
        guard let sessionID = await endCapture() else {
            discardedTake = nil
            return
        }
        TimingDiagnostics.shared.record(.recordingDiscarded, sessionID: sessionID)
        guard let take = discardedTake, take.sessionID == sessionID else {
            // Undone while the recorder was stopping.
            await keep(sessionID)
            return
        }
        guard take.canUndo else {
            await deleteDiscarded()
            return
        }
        discardedTake?.captureEnded = true
        let background = BackgroundTask(name: "Discard")
        discardExpiry = Task { [weak self] in
            defer { background.end() }
            try? await Task.sleep(for: .seconds(TakeTiming.undoWindow))
            guard !Task.isCancelled, let self, self.discardedTake?.sessionID == sessionID else { return }
            await self.deleteDiscarded()
        }
    }

    private func deleteDiscarded() async {
        guard let take = discardedTake else { return }
        discardExpiry?.cancel()
        discardExpiry = nil
        try? await store.delete(take.sessionID)
        sessions.removeAll { $0.id == take.sessionID }
        stopUptimes.removeValue(forKey: take.sessionID)
        discardedTake = nil
    }

    /// Ends the current part where the recorder's whole frames end so far
    /// and starts the next part there, in the same file. The recorder keeps
    /// running: iOS refuses to start one while the app is in the background,
    /// which is where most rollovers happen. False when nothing new was on
    /// disk yet.
    private func rotateSegment() async -> Bool {
        guard lifecycle == .recording,
              let sessionID = currentSessionID,
              let partID = activeSegmentID,
              capture.isRecording,
              !Task.isCancelled,
              let rotated = try? await store.rollOver(sessionID: sessionID, partID: partID)
        else { return false }
        replace(rotated.session)
        // A pause or Stop that came during the store step waits for this task
        // and then ends the part that is current now.
        activeSegmentID = rotated.next.id
        // The finished part is transcribed while the next one records, so
        // only the last part is left at Stop.
        if !apiKey.isEmpty { Task { await process(sessionID: sessionID) } }
        return true
    }

    /// The recorder has stopped, so the part ends where its audio does.
    private func endActiveSegment(sessionID: UUID, sessionState: RecordingSession.State) async {
        let segmentID = activeSegmentID
        activeSegmentID = nil
        let part = segmentID.flatMap { id in session(id: sessionID)?.segments.first { $0.id == id } }
        let audio = if let part { await store.recordedAudio(sessionID: sessionID, segment: part) } else { RecordedAudio?.none }
        let endedAt = Date()
        guard let session = try? await store.update(sessionID, { session in
            if let segmentID, let index = session.segments.firstIndex(where: { $0.id == segmentID }) {
                session.segments[index].end(recorded: audio, at: endedAt)
            }
            // A part that failed while recording continued gets another try
            // in the pass that runs at Stop.
            if sessionState == .processing {
                for index in session.segments.indices where session.segments[index].state == .failed {
                    session.segments[index].state = .pending
                }
            }
            session.state = sessionState
        }) else { return }
        replace(session)
    }

    private func handleInterruption(_ event: AudioCaptureService.InterruptionEvent) {
        switch event {
        case .began, .routeLost:
            guard lifecycle == .recording, let sessionID = currentSessionID else { return }
            if let duration = currentSession?.duration {
                clock.elapsed = duration
            }
            lifecycle = .interrupted
            TimingDiagnostics.shared.record(event == .routeLost ? .routeLost : .interruptionBegan, sessionID: sessionID)
            let pendingRotation = rotationTask
            pendingRotation?.cancel()
            rotationTask = nil
            elapsedTask?.cancel()
            interruptionFinalizationTask = Task { [weak self] in
                if let pendingRotation {
                    await pendingRotation.value
                }
                guard let self,
                      lifecycle == .interrupted || lifecycle == .resuming,
                      currentSessionID == sessionID
                else { return }
                await endActiveSegment(sessionID: sessionID, sessionState: .interrupted)
                clock.elapsed = currentSession?.duration ?? clock.elapsed
            }
        case .ended(let shouldResume):
            guard lifecycle == .interrupted else { return }
            TimingDiagnostics.shared.record(.interruptionEnded, sessionID: currentSessionID, code: shouldResume ? 1 : 0)
            if shouldResume { resume() }
        }
    }

    private func resumeInterruptedSession(reportsFailure: Bool) async {
        if let interruptionFinalizationTask {
            await interruptionFinalizationTask.value
            self.interruptionFinalizationTask = nil
        }
        guard lifecycle == .resuming, let sessionID = currentSessionID else { return }
        do {
            let session = try await startSegment(sessionID: sessionID, stateIfRefused: .interrupted)
            lifecycle = .recording
            TimingDiagnostics.shared.record(.recordingResumed, sessionID: sessionID)
            replace(session)
            startElapsedAndRotation()
        } catch {
            TimingDiagnostics.shared.record(.resumeFailed, sessionID: sessionID, code: Self.diagnosticCode(error))
            lifecycle = .interrupted
            guard reportsFailure else { return }
            errorMessage = (error as? AudioCaptureService.CaptureError)?.isMicrophoneBusy == true
                ? IOSAppStrings.Recording.resumeMicBusy
                : IOSAppStrings.Recording.resumeFailed
        }
    }

    private func beginStartingCue() {
        resetStartingCue()
        startingCueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(StartingCue.grace))
            guard !Task.isCancelled, let self, lifecycle == .starting else { return }
            startingCaptionShownAt = ProcessInfo.processInfo.systemUptime
            startingCaptionShown = true
        }
    }

    private func holdStartingCue() {
        startingCueTask?.cancel()
        let shownFor = startingCaptionShownAt.map { ProcessInfo.processInfo.systemUptime - $0 }
        let hold = StartingCue.holdAfterLive(shownFor: shownFor)
        guard hold > 0 else {
            resetStartingCue()
            return
        }
        holdsStartingCue = true
        startingCueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(hold))
            guard !Task.isCancelled else { return }
            self?.resetStartingCue()
        }
    }

    private func resetStartingCue() {
        startingCueTask?.cancel()
        startingCueTask = nil
        startingCaptionShownAt = nil
        startingCaptionShown = false
        holdsStartingCue = false
    }

    private func startElapsedAndRotation() {
        rotationTask?.cancel()
        elapsedTask?.cancel()
        let segmentDuration = self.segmentDuration
        rotationTask = Task { [weak self] in
            try? await Task.sleep(for: segmentDuration)
            while !Task.isCancelled, let self, lifecycle == .recording, currentSessionID != nil, capture.isRecording {
                if await rotateSegment() {
                    // Stop or a pause during the store step cancelled this task.
                    if !Task.isCancelled, lifecycle == .recording { startElapsedAndRotation() }
                    return
                }
                // Nothing new on disk yet: try again soon, not in five minutes.
                try? await Task.sleep(for: .seconds(5))
            }
        }
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                clock.elapsed = currentSession?.duration ?? 0
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Asks iOS for time to finish, since the usual next step after Stop is
    /// leaving the app to paste.
    private func process(sessionID: UUID) async {
        let backgroundTask = BackgroundTask(name: "Transcription")
        await processing.run(sessionID)
        backgroundTask.end()
    }

    private func performProcessing(sessionID: UUID) async {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if currentSessionID != sessionID,
               let session = try? await store.update(sessionID, { $0.state = .failed }) {
                replace(session)
            }
            errorMessage = IOSAppStrings.Transcription.pendingKey
            return
        }

        do {
            // Each round claims the earliest pending part from the latest saved
            // state, so a part that becomes pending mid-pass (rollover, Stop)
            // is picked up in the same pass.
            var rateLimited = false
            while !rateLimited {
                let isLive = currentSessionID == sessionID
                let claimed = try await store.update(sessionID) { session in
                    guard let index = session.segments.indices
                        .filter({ session.segments[$0].state == .pending })
                        .min(by: { session.segments[$0].index < session.segments[$1].index })
                    else { return }
                    session.segments[index].state = .transcribing
                    session.segments[index].lastError = nil
                    if !isLive { session.state = .processing }
                }
                replace(claimed)
                guard let segment = claimed.segments.first(where: { $0.state == .transcribing }) else { break }
                let segmentID = segment.id
                let prompt = TranscriptionPrompt.make(
                    previousText: claimed.segments.first { $0.index == segment.index - 1 }?.transcript
                )

                var text: String?
                var rawText: String?
                var failure: String?
                var unreadable = false
                do {
                    let part = try await store.partAudio(sessionID: sessionID, segment: segment)
                    defer { if part.isCopy { try? FileManager.default.removeItem(at: part.url) } }
                    let (transcript, cleaned) = try await PartTranscription.run(
                        part.url,
                        prompt: prompt,
                        gemini: SharedKeychain.gemini(fixes: spellingFixes),
                        transcribe: { [client, apiKey] url, prompt in
                            try await Self.transcribeWithTelemetry(
                                client: client, fileURL: url, apiKey: apiKey, prompt: prompt, sessionID: sessionID
                            )
                        },
                        onGemini: { report in
                            // code: Gemini's words; audioSeconds: the voice heard under them.
                            TimingDiagnostics.shared.record(
                                .gemini, sessionID: sessionID, elapsedSeconds: report.elapsedSeconds,
                                code: report.words, audioSeconds: report.voicedSeconds,
                                outcome: report.outcome.diagnosticCode
                            )
                        },
                        onSpeechChecked: { elapsed, voice in
                            // code: stretches with no voice in them, or -1 when the audio couldn't be read.
                            TimingDiagnostics.shared.record(
                                .speechChecked, sessionID: sessionID, elapsedSeconds: elapsed,
                                code: voice.map { $0.filter { $0 == 0 }.count } ?? -1
                            )
                        }
                    )
                    rawText = transcript.text
                    text = cleaned
                } catch let error as GroqError {
                    failure = error.presentation.message
                    if case .rateLimited = error { rateLimited = true }
                    if case .unreadableAudio = error { unreadable = true }
                } catch {
                    failure = SharedStrings.audioSaved
                }
                let finishedText = text
                let finishedRawText = rawText
                let finishedFailure = failure
                let isUnreadable = unreadable
                replace(try await store.update(sessionID) { session in
                    guard let index = session.segments.firstIndex(where: { $0.id == segmentID }) else { return }
                    if let finishedText {
                        session.segments[index].transcript = finishedText
                        session.segments[index].rawTranscript = finishedRawText
                        session.segments[index].state = .complete
                    } else if isUnreadable {
                        // Retrying can't help a file Groq can't decode.
                        session.segments[index].state = .unavailable
                        session.segments[index].lastError = finishedFailure
                    } else {
                        session.segments[index].state = .failed
                        session.segments[index].lastError = finishedFailure
                    }
                    session.transcript = session.assembledTranscript
                })
                // The remaining parts would hit the same limit; they stay pending.
            }

            // The recorder owns the state of the session it is recording.
            let isLive = currentSessionID == sessionID
            let stoppedByRateLimit = rateLimited
            let finished = try await store.update(sessionID) { session in
                guard !isLive else { return }
                // Parts still pending after a full pass became pending after its
                // last claim (Stop during a live pass), and the pass Stop asked
                // for will take them; only a rate limit leaves them waiting.
                let pending = session.segments.contains { $0.state == .pending }
                session.state = pending ? (stoppedByRateLimit ? .failed : .processing) : session.finishedState
            }
            replace(finished)
            // Only the recording just stopped goes to the clipboard; a retried
            // older one finishing later mustn't replace it.
            if !isLive {
                handlePendingClipboardCopy(for: finished)
            }
        } catch SessionStore.StoreError.sessionNotFound {
            // Deleted while queued.
        } catch {
            errorMessage = SharedStrings.audioSaved
        }
    }

    nonisolated static func automaticClipboardText(for session: RecordingSession, fixes: SpellingFixes) -> String? {
        guard session.state == .complete,
              !session.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return fixes.apply(to: session.transcript)
    }

    /// iOS silently drops `UIPasteboard.general` writes from the background
    /// while still bumping `changeCount` locally, so only an active app writes
    /// to the pasteboard. When transcription finishes while inactive or in the
    /// background, keep the persisted pending copy and post "Tap to copy" so
    /// returning to the app (even after a background kill) writes it cleanly.
    private func handlePendingClipboardCopy(for session: RecordingSession) {
        guard let pending = activePendingClipboardCopy(), pending.sessionID == session.id else { return }
        guard session.state == .complete else { return }
        guard let transcript = Self.automaticClipboardText(for: session, fixes: spellingFixes) else {
            clearPendingClipboardCopy()
            if stoppedSessionID == session.id { returnCardToIdle(after: session.id) }
            return
        }
        if UIApplication.shared.applicationState == .active {
            writeTranscriptToClipboardWhileActive(session: session, transcript: transcript, diagnosticCode: 1)
        } else if notifiedPendingSessionID != session.id {
            notifiedPendingSessionID = session.id
            TimingDiagnostics.shared.record(
                .transcriptReady,
                sessionID: session.id,
                elapsedSeconds: stopUptimes.removeValue(forKey: session.id)
                    .map { ProcessInfo.processInfo.systemUptime - $0 },
                code: 10,
                audioSeconds: session.duration
            )
            Self.postTranscriptReadyNotification(transcript: transcript)
        }
    }

    private func copyPendingTranscriptIfActive() {
        guard hasRestored, UIApplication.shared.applicationState == .active else { return }
        guard let pending = activePendingClipboardCopy() else { return }
        guard let session = session(id: pending.sessionID) else {
            clearPendingClipboardCopy()
            return
        }
        guard session.state == .complete else { return }
        guard let transcript = Self.automaticClipboardText(for: session, fixes: spellingFixes) else {
            clearPendingClipboardCopy()
            if stoppedSessionID == session.id { returnCardToIdle(after: session.id) }
            return
        }
        writeTranscriptToClipboardWhileActive(session: session, transcript: transcript, diagnosticCode: 2)
    }

    private func writeTranscriptToClipboardWhileActive(
        session: RecordingSession,
        transcript: String,
        diagnosticCode: Int
    ) {
        let pasteboard = UIPasteboard.general
        pasteboard.string = transcript
        clearPendingClipboardCopy()
        clearTranscriptNotifications()
        stoppedSessionID = session.id
        copiedSessionID = session.id
        clipboardCopy = ClipboardCopy(sessionID: session.id, changeCount: pasteboard.changeCount)
        returnCardToIdle(after: session.id)
        TimingDiagnostics.shared.record(
            .transcriptReady,
            sessionID: session.id,
            elapsedSeconds: stopUptimes.removeValue(forKey: session.id)
                .map { ProcessInfo.processInfo.systemUptime - $0 },
            code: diagnosticCode,
            audioSeconds: session.duration
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func activePendingClipboardCopy(now: Date = Date()) -> PendingClipboardCopy? {
        guard let pending = pendingClipboardCopy else { return nil }
        if pending.isExpired(at: now) {
            clearPendingClipboardCopy()
            return nil
        }
        return pending
    }

    private func setPendingClipboardCopy(_ pending: PendingClipboardCopy) {
        pendingClipboardCopy = pending
        notifiedPendingSessionID = nil
        pending.save(to: .standard, key: Self.pendingClipboardCopyDefaultsKey)
    }

    private func clearPendingClipboardCopy() {
        notifiedPendingSessionID = nil
        guard pendingClipboardCopy != nil else { return }
        pendingClipboardCopy = nil
        PendingClipboardCopy.clear(from: .standard, key: Self.pendingClipboardCopyDefaultsKey)
    }

    /// Results show on the card briefly; the list row keeps the record.
    private func returnCardToIdle(after sessionID: UUID) {
        Task {
            try? await Task.sleep(for: .seconds(TakeTiming.resultShownOnPhone))
            guard stoppedSessionID == sessionID, lifecycle == .idle else { return }
            stoppedSessionID = nil
            copiedSessionID = nil
        }
    }

    private static func postTranscriptReadyNotification(transcript: String) {
        let content = UNMutableNotificationContent()
        content.title = IOSAppStrings.Transcription.readyTapToCopy
        content.body = String(transcript.prefix(120))
        content.sound = .default
        // One identifier so a newer notice replaces the last; cleared on
        // returning to the app or starting a new recording.
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: transcriptNotificationID, content: content, trigger: nil)
        )
    }

    static let transcriptNotificationID = "transcript-ready"

    func clearTranscriptNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.transcriptNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.transcriptNotificationID])
    }

    /// Store updates can arrive out of order; the newer saved copy wins.
    private func replace(_ session: RecordingSession) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            guard session.updatedAt >= sessions[index].updatedAt else { return }
            sessions[index] = session
        } else {
            sessions.insert(session, at: 0)
        }
        sessions.sort { $0.createdAt > $1.createdAt }
    }

    private nonisolated static func transcribeWithTelemetry(
        client: GroqClient,
        fileURL: URL,
        apiKey: String,
        prompt: String,
        sessionID: UUID
    ) async throws -> GroqTranscript {
        try await client.transcribe(
            fileURL: fileURL,
            apiKey: apiKey,
            prompt: prompt,
            onEvent: { event in
                switch event {
                case .attemptStarted(let requestID, let attempt):
                    TimingDiagnostics.shared.record(.attemptStarted, requestID: requestID, sessionID: sessionID, attempt: attempt)
                case .responseReceived(let requestID, let attempt, let elapsed, let statusCode, _):
                    TimingDiagnostics.shared.record(
                        .responseReceived,
                        requestID: requestID,
                        sessionID: sessionID,
                        attempt: attempt,
                        elapsedSeconds: elapsed,
                        code: statusCode
                    )
                case .attemptSucceeded(let requestID, let attempt, let elapsed):
                    TimingDiagnostics.shared.record(
                        .attemptSucceeded,
                        requestID: requestID,
                        sessionID: sessionID,
                        attempt: attempt,
                        elapsedSeconds: elapsed
                    )
                case .attemptFailed(let requestID, let attempt, let elapsed, _, let urlErrorCode):
                    TimingDiagnostics.shared.record(
                        .attemptFailed,
                        requestID: requestID,
                        sessionID: sessionID,
                        attempt: attempt,
                        elapsedSeconds: elapsed,
                        code: urlErrorCode
                    )
                case .retryScheduled(let requestID, let attempt, let delay):
                    TimingDiagnostics.shared.record(
                        .retryScheduled,
                        requestID: requestID,
                        sessionID: sessionID,
                        attempt: attempt,
                        elapsedSeconds: delay
                    )
                }
            },
            makeTaskDelegate: { requestID, attempt in
                UploadMetricsDelegate(requestID: requestID, sessionID: sessionID, attempt: attempt)
            }
        )
    }

    private static func diagnosticCode(_ error: Error) -> Int {
        (error as? AudioCaptureService.CaptureError)?.code ?? (error as NSError).code
    }
}

struct PendingClipboardCopy: Codable, Equatable {
    static let lifetime: TimeInterval = 60 * 60

    let sessionID: UUID
    let stoppedAt: Date

    func isExpired(at now: Date) -> Bool {
        now.timeIntervalSince(stoppedAt) > Self.lifetime
    }

    func save(to defaults: UserDefaults, key: String) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }

    static func load(from defaults: UserDefaults, key: String) -> PendingClipboardCopy? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PendingClipboardCopy.self, from: data)
    }

    static func clear(from defaults: UserDefaults, key: String) {
        defaults.removeObject(forKey: key)
    }
}

private struct ClipboardCopy: Equatable {
    let sessionID: UUID
    let changeCount: Int
}

@MainActor
private final class BackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

struct DiscardedTake: Equatable {
    let sessionID: UUID
    let duration: TimeInterval
    let canUndo: Bool
    var captureEnded = false
}

@MainActor
final class RecorderClock: ObservableObject {
    @Published var elapsed: TimeInterval = 0
}

/// The last few seconds of mic loudness (`WaveformReadings`), read while the
/// app is on screen. Only the dock's waveform observes it, so its updates
/// don't redraw the list.
@MainActor
final class RecorderLevels: ObservableObject {
    @Published private(set) var readings = WaveformReadings()
    private var task: Task<Void, Never>?

    func reset() {
        readings = WaveformReadings(endingAt: ProcessInfo.processInfo.systemUptime)
    }

    func start(reading level: @escaping @MainActor () -> Float) {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if UIApplication.shared.applicationState == .active {
                    readings.append(level(), at: ProcessInfo.processInfo.systemUptime)
                }
                try? await Task.sleep(for: .seconds(WaveformReadings.interval))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
