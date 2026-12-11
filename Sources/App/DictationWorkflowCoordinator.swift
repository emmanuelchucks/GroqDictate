import AVFoundation
import ApplicationServices
import Cocoa
import GroqDictateCore

final class DictationWorkflowCoordinator {
    typealias TranscribeAudio = @Sendable (URL, Config, String) async throws -> GroqTranscript
    typealias TranscribeWithGemini = @Sendable (_ fileURL: URL, _ apiKey: String, _ vocabulary: [String]) async throws -> String

    struct SessionPart: Equatable {
        let index: Int
        let audioURL: URL
        var cleanedText: String?
        var rawText: String?
        var failedError: GroqError?

        var isPending: Bool {
            cleanedText == nil && failedError == nil
        }

        var isCompleted: Bool {
            cleanedText != nil
        }
    }
    struct PostEventDeniedHandling: Equatable {
        let shouldReactivateTargetOnDismiss: Bool
        let noticeMessage: String
    }

    enum ErrorKind: Equatable {
        case retryable
        case tooLarge
        case invalidKey
        case micDenied
        case restrictedAccount
        /// The take's mic sent only silence; Right ⌘ starts a new take.
        case noSound
        case other
    }

    enum DictationState: Equatable {
        case idle
        case recording
        case processing
        case pendingPaste
        case notice
        case discarded(TimeInterval)
        case error(ErrorKind)
    }

    enum ToggleAction: Equatable {
        case startRecording
        case stopAndTranscribe
        case undoDiscard
        case handleError(ErrorKind)
        case ignore
    }

    enum EscapeAction: Equatable {
        case cancelActiveWork
        case confirmDiscard
        case dismissNotice
        case dismissError
        case ignore
    }

    enum PasteDisposition: Equatable {
        case clipboardWriteFailed
        case autoPaste
        case clipboardOnly
    }

    struct UI {
        let dismissPanel: () -> Void
        let orderFrontPanel: () -> Void
        let showError: (String, WaveformView.ErrorAction) -> Void
        let showNotice: (String, WaveformView.NoticeTone) -> Void
        let showDiscarded: (TimeInterval) -> Void
        let showProcessing: () -> Void
        let showRecording: (AudioRecorder) -> Void
        let updateCompletedParts: (Int) -> Void

        init(
            dismissPanel: @escaping () -> Void,
            orderFrontPanel: @escaping () -> Void,
            showError: @escaping (String, WaveformView.ErrorAction) -> Void,
            showNotice: @escaping (String, WaveformView.NoticeTone) -> Void,
            showDiscarded: @escaping (TimeInterval) -> Void = { _ in },
            showProcessing: @escaping () -> Void,
            showRecording: @escaping (AudioRecorder) -> Void,
            updateCompletedParts: @escaping (Int) -> Void = { _ in }
        ) {
            self.dismissPanel = dismissPanel
            self.orderFrontPanel = orderFrontPanel
            self.showError = showError
            self.showNotice = showNotice
            self.showDiscarded = showDiscarded
            self.showProcessing = showProcessing
            self.showRecording = showRecording
            self.updateCompletedParts = updateCompletedParts
        }
    }

    struct PanelError: Equatable {
        let kind: ErrorKind
        let message: String
        let action: WaveformView.ErrorAction
    }

    private let recorder: AudioRecorder
    private let focusTracker: FocusTracker
    private let transcribeAudio: TranscribeAudio
    private let transcribeWithGemini: TranscribeWithGemini
    private let permissionService: PermissionService
    private let loadConfig: () -> Config?
    private let loadSpellingFixes: () -> String
    private let writeClipboard: (String) -> Bool
    private let postPasteShortcut: () -> Void
    private let openMicrophoneSettings: () -> Void
    private let showSettings: () -> Void
    private let ui: UI
    private let now: () -> TimeInterval
    private let dispatchAfter: (TimeInterval, @escaping () -> Void) -> Void

    private(set) var state: DictationState = .idle
    private(set) var dictationTargetApp: NSRunningApplication?
    var onStateChanged: ((DictationState) -> Void)?

    private var hasRequestedPostEventAccess = false
    private var shownPermissionGuidanceActions = Set<PermissionService.GuidanceAction>()
    private(set) var sessionParts: [SessionPart] = []
    private var recordingFinished = false
    private var isSimulatedRecording = false
    /// A simulated take's first sound, standing in for the recorder's in tests.
    private var simulatedFirstSoundAt: TimeInterval?
    private var pendingFinalPartForDiscard = false
    private var pendingUndoAfterStop = false
    private var backgroundUploadsPausedForLiveRecording = false
    private var pendingRetryAfterSettingsSave = false
    /// Groq's text for the last dictation when cleanup removed something.
    private(set) var lastOriginalTranscript: String?
    private var currentTranscriptionTask: Task<Void, Never>?
    private var currentWorkflowID: String?
    private var panelNoticeToken = UUID()
    private var panelNoticeWorkflowOutcome: String?
    private var pendingPasteToken = UUID()
    private var discardUndoToken = UUID()

    init(
        recorder: AudioRecorder,
        focusTracker: FocusTracker,
        transcribeAudio: @escaping TranscribeAudio = DictationWorkflowCoordinator.makeDefaultTranscriber(),
        transcribeWithGemini: @escaping TranscribeWithGemini = { url, key, vocabulary in
            try await GeminiClient().transcribe(fileURL: url, apiKey: key, vocabulary: vocabulary)
        },
        permissionService: PermissionService = .shared,
        loadConfig: @escaping () -> Config?,
        loadSpellingFixes: @escaping () -> String = Config.loadSpellingFixes,
        writeClipboard: @escaping (String) -> Bool = DictationWorkflowCoordinator.defaultWriteToClipboard,
        postPasteShortcut: (() -> Void)? = nil,
        openMicrophoneSettings: @escaping () -> Void,
        showSettings: @escaping () -> Void,
        ui: UI,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        dispatchAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.recorder = recorder
        self.focusTracker = focusTracker
        self.transcribeAudio = transcribeAudio
        self.transcribeWithGemini = transcribeWithGemini
        self.permissionService = permissionService
        self.loadConfig = loadConfig
        self.loadSpellingFixes = loadSpellingFixes
        self.writeClipboard = writeClipboard
        self.postPasteShortcut = postPasteShortcut ?? Self.defaultSimulatePaste
        self.openMicrophoneSettings = openMicrophoneSettings
        self.showSettings = showSettings
        self.ui = ui
        self.now = now
        self.dispatchAfter = dispatchAfter
    }

    static func makeDefaultTranscriber(client: GroqClient = GroqClient(policy: .macOS)) -> TranscribeAudio {
        { fileURL, config, prompt in
            try await client.transcribe(
                fileURL: fileURL,
                apiKey: config.apiKey,
                prompt: prompt,
                onEvent: { event in
                    switch event {
                    case .attemptStarted(let requestID, let attempt):
                        AppLog.metric(
                            "groq_attempt_started",
                            category: .network,
                            level: .debug,
                            values: ["attempt": String(attempt), "request_id": requestID.uuidString]
                        )
                    case .responseReceived(let requestID, let attempt, let elapsed, let statusCode, let groqRequestID):
                        var values = [
                            "attempt": String(attempt),
                            "elapsed_ms": String(Int(elapsed * 1000)),
                            "request_id": requestID.uuidString
                        ]
                        if let statusCode { values["status"] = String(statusCode) }
                        if let groqRequestID { values["groq_request_id"] = groqRequestID }
                        AppLog.metric("groq_response_received", category: .network, level: .debug, values: values)
                    case .attemptSucceeded(let requestID, let attempt, let elapsed):
                        AppLog.metric(
                            "groq_attempt_succeeded",
                            category: .network,
                            level: .debug,
                            values: [
                                "attempt": String(attempt),
                                "elapsed_ms": String(Int(elapsed * 1000)),
                                "request_id": requestID.uuidString
                            ]
                        )
                    case .attemptFailed(let requestID, let attempt, let elapsed, let error, let urlErrorCode):
                        var values = [
                            "attempt": String(attempt),
                            "elapsed_ms": String(Int(elapsed * 1000)),
                            "error": error.diagnosticCode,
                            "request_id": requestID.uuidString
                        ]
                        if let urlErrorCode { values["url_error_code"] = String(urlErrorCode) }
                        AppLog.metric("groq_attempt_failed", category: .network, level: .debug, values: values)
                    case .retryScheduled(let requestID, let attempt, let delay):
                        AppLog.metric(
                            "groq_retry_scheduled",
                            category: .network,
                            level: .debug,
                            values: [
                                "attempt": String(attempt),
                                "delay_ms": String(Int(delay * 1000)),
                                "request_id": requestID.uuidString
                            ]
                        )
                    }
                }
            )
        }
    }

    var shouldTrackFocusedApp: Bool {
        switch state {
        case .recording, .processing, .pendingPaste, .discarded:
            return true
        case .idle, .notice, .error:
            return false
        }
    }

    var shouldConsumeEscape: Bool {
        switch state {
        case .idle:
            return false
        case .recording, .processing, .pendingPaste, .notice, .discarded, .error:
            return true
        }
    }

    var currentStateDescription: String {
        describe(state)
    }

    func handleFocusedAppUpdate(_ app: NSRunningApplication?) {
        guard shouldTrackFocusedApp else { return }
        dictationTargetApp = app
        AppLog.audit(
            "dictation target updated to \(describe(app))",
            category: .focus,
            metadata: workflowMetadata(includeTargetApp: true)
        )
    }

    func presentRuntimePanelForReopen() {
        ui.orderFrontPanel()
        dispatchAfter(0.05) { [weak self] in
            self?.focusTracker.reactivate(self?.dictationTargetApp)
        }
    }

    func toggle(source: String = "unknown") {
        AppLog.audit(
            "toggle received source=\(source) state=\(describe(state))",
            category: .hotkey,
            metadata: workflowMetadata(["input_source": source], includeTargetApp: true)
        )
        switch Self.toggleAction(for: state) {
        case .startRecording:
            startRecording(triggerSource: source)
        case .stopAndTranscribe:
            stopAndTranscribe()
        case .undoDiscard:
            undoDiscard()
        case .handleError(let kind):
            handleErrorAction(kind)
        case .ignore:
            break
        }
    }

    func handleEscape(source: String = "unknown") {
        AppLog.audit(
            "escape received source=\(source) state=\(describe(state))",
            category: .hotkey,
            metadata: workflowMetadata(["input_source": source], includeTargetApp: true)
        )
        switch Self.escapeAction(for: state) {
        case .cancelActiveWork:
            cancel()
        case .confirmDiscard:
            confirmDiscard(reason: "discard_confirmed_by_escape")
        case .dismissNotice:
            dismissNotice()
        case .dismissError:
            dismissError()
        case .ignore:
            break
        }
    }

    func retryAfterSettingsSaveIfNeeded() -> Bool {
        guard pendingRetryAfterSettingsSave else { return false }
        pendingRetryAfterSettingsSave = false
        guard state == .idle, hasRetainedRetryableAudio else {
            return false
        }
        AppLog.audit("auto-retrying retained audio after settings save", category: .network, metadata: workflowMetadata(includeTargetApp: true))
        retryTranscription()
        return true
    }

    private var hasRetainedRetryableAudio: Bool {
        sessionParts.contains { !$0.isCompleted && FileManager.default.fileExists(atPath: $0.audioURL.path) }
    }

    private func startRecording(triggerSource: String = "unknown") {
        pendingRetryAfterSettingsSave = false
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .denied || micStatus == .restricted {
            AppLog.event("recording blocked: microphone permission denied", category: .audio)
            showError(kind: .micDenied, message: SharedStrings.micDenied, action: .settings)
            return
        }

        dictationTargetApp = focusTracker.currentExternalApp()
        beginWorkflow(triggerSource: triggerSource)
        sessionParts = []
        recordingFinished = false
        isSimulatedRecording = false
        simulatedFirstSoundAt = nil
        pendingFinalPartForDiscard = false
        pendingUndoAfterStop = false
        backgroundUploadsPausedForLiveRecording = false
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        invalidateDiscardUndo()

        AppLog.audit(
            "recording requested",
            category: .audio,
            metadata: workflowMetadata(["input_source": triggerSource], includeTargetApp: true)
        )
        invalidatePanelNotice()
        applyConfig()
        ui.updateCompletedParts(0)

        let workflowID = currentWorkflowID
        recorder.setPartReadyHandler { [weak self] part in
            self?.handleRolledPartReady(part, workflowID: workflowID)
        }

        do {
            try recorder.start()
            transition(to: .recording, reason: "recording started")
            ui.showRecording(recorder)
        } catch {
            recorder.setPartReadyHandler(nil)
            recorder.cleanup()
            completeWorkflowIfNeeded(outcome: "recording_start_failed", reason: "recorder start failed")
            AppLog.error("failed to start recording (\(error.localizedDescription))", category: .audio)
            showError(kind: .other, message: AppStrings.Errors.micError, action: .dismissOnly)
        }
    }

    private func stopAndTranscribe() {
        guard case .recording = state else { return }
        guard firstSoundAt != nil else {
            stopTakeWithoutSound()
            return
        }

        let workflowID = currentWorkflowID
        transition(to: .processing, reason: "recording stopped, preparing transcription")
        ui.showProcessing()

        recorder.stop { [weak self] finalPart in
            guard let self else { return }
            guard self.currentWorkflowID == workflowID, Self.shouldHandleRecorderStopCallback(for: self.state) else {
                AppLog.debug("ignoring late recorder stop callback after state reset", category: .audio)
                return
            }
            self.recorder.setPartReadyHandler(nil)
            AppLog.debug("audio capture ready", category: .audio)
            self.handleFinalPartOnStop(finalPart)
        }
    }

    /// When the take's first sound arrived; nil while its mic has sent only silence.
    private var firstSoundAt: TimeInterval? {
        isSimulatedRecording ? simulatedFirstSoundAt : recorder.micInput.firstSoundAt
    }

    /// A take whose mic sent nothing but silence has nothing to transcribe, keep
    /// or undo: it stops at once and says which mic was silent, until Esc or a new take.
    private func stopTakeWithoutSound() {
        AppLog.audit("recording stop issued process_recording=false reason=no_sound", category: .audio, metadata: workflowMetadata())
        recorder.setPartReadyHandler(nil)
        recorder.stop(processRecording: false) { _ in }
        showTakeWithoutSound()
    }

    private func showTakeWithoutSound() {
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        sessionParts = []
        recordingFinished = false
        // The take's own line stays as it was, in the panel's compact layout, so the mic's name fits.
        AppLog.audit("showing error kind=noSound", category: .ui, metadata: workflowMetadata(["error_kind": "noSound"], includeTargetApp: true))
        invalidatePanelNotice()
        transition(to: .error(.noSound), reason: "error shown")
        ui.showNotice(SharedStrings.noSound(from: recorder.inputName()), .attention)
        completeWorkflowIfNeeded(outcome: "no_sound", reason: "the mic sent only silence")
    }

    /// Logs what the panel's mic cue shows, with the take's workflow id.
    func micCueChanged(_ change: MicCue.Change) {
        guard case .recording = state else { return }
        func ms(_ seconds: TimeInterval) -> String { String(Int((seconds * 1000).rounded())) }
        let (name, values): (String, [String: String]) = switch change {
        case .live(let after):
            ("mic_live", ["elapsed_ms": ms(after)])
        case .noSoundShown(let phase):
            ("no_sound_shown", ["phase": phase == .start ? "start" : "mid", "device": recorder.inputName() ?? "unknown"])
        case .soundReturned(let gap):
            ("sound_returned", ["gap_ms": ms(gap)])
        }
        AppLog.metric(
            name,
            category: .audio,
            level: .audit,
            values: values.merging(workflowMetadata() ?? [:], uniquingKeysWith: { current, _ in current })
        )
    }

    /// Testable entry point: begins a synthetic recording workflow without
    /// touching audio hardware so multi-part orchestration can be unit tested.
    func beginSimulatedRecordingForTesting(startedAgo: TimeInterval = 0, hadSound: Bool = true) {
        pendingRetryAfterSettingsSave = false
        beginWorkflow(triggerSource: "test")
        sessionParts = []
        recordingFinished = false
        simulatedFirstSoundAt = hadSound ? now() - startedAgo : nil
        isSimulatedRecording = true
        pendingFinalPartForDiscard = false
        pendingUndoAfterStop = false
        backgroundUploadsPausedForLiveRecording = false
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        invalidateDiscardUndo()
        ui.updateCompletedParts(0)
        transition(to: .recording, reason: "test recording started")
    }

    /// Testable entry point for delivering a rolled-over 5-minute part.
    func receiveRolledPartForTesting(_ part: AudioRecorder.RecordedPart) {
        handleRolledPartReady(part, workflowID: currentWorkflowID)
    }

    /// Testable entry point for delivering a trailing part captured when Esc
    /// entered `.discarded`.
    func deliverSimulatedDiscardFinalPartForTesting(_ part: AudioRecorder.RecordedPart) {
        guard case .discarded = state else { return }
        insertSessionPart(part)
    }

    /// Testable entry point for finishing recording with the trailing part.
    func finishSimulatedRecordingForTesting(finalPart: AudioRecorder.RecordedPart?) {
        guard case .recording = state else { return }
        transition(to: .processing, reason: "test recording stopped")
        ui.showProcessing()
        handleFinalPartOnStop(finalPart)
    }

    private func handleRolledPartReady(_ part: AudioRecorder.RecordedPart, workflowID: String?) {
        guard currentWorkflowID == workflowID, (state == .recording || state == .processing) else {
            AppLog.debug("ignoring rolled part after state reset", category: .audio)
            return
        }
        insertSessionPart(part)
        AppLog.metric(
            "mac_part_queued",
            category: .network,
            level: .debug,
            values: [
                "during_recording": state == .recording ? "true" : "false",
                "part_index": String(part.index),
                "total_parts": String(sessionParts.count)
            ]
        )
        if !backgroundUploadsPausedForLiveRecording {
            drainPendingPartsIfNeeded()
        }
    }

    private func handleFinalPartOnStop(_ finalPart: AudioRecorder.RecordedPart?) {
        if let finalPart {
            insertSessionPart(finalPart)
        }
        recordingFinished = true
        backgroundUploadsPausedForLiveRecording = false

        if sessionParts.isEmpty, firstSoundAt == nil {
            showTakeWithoutSound()
            return
        }

        // Any part that failed transiently while recording gets a fresh try at Stop.
        for index in sessionParts.indices where sessionParts[index].failedError != nil {
            sessionParts[index].failedError = nil
        }

        guard loadConfig() != nil else {
            showError(kind: .invalidKey, message: GroqError.invalidKey.presentation.message, action: .settings)
            return
        }

        drainPendingPartsIfNeeded()
    }

    private func insertSessionPart(_ part: AudioRecorder.RecordedPart) {
        guard !sessionParts.contains(where: { $0.index == part.index }) else { return }
        sessionParts.append(SessionPart(index: part.index, audioURL: part.fileURL))
        sessionParts.sort { $0.index < $1.index }
    }

    private func drainPendingPartsIfNeeded() {
        guard currentTranscriptionTask == nil else { return }
        let workflowID = currentWorkflowID
        currentTranscriptionTask = Task { @MainActor [weak self] in
            await self?.runTranscriptionLoop(workflowID: workflowID)
        }
    }

    @MainActor
    private func runTranscriptionLoop(workflowID: String?) async {
        let transcribeAudio = self.transcribeAudio
        let transcribeWithGemini = self.transcribeWithGemini

        while !Task.isCancelled {
            guard currentWorkflowID == workflowID, (state == .recording || state == .processing) else {
                return
            }
            guard let partIdx = sessionParts.indices.first(where: { sessionParts[$0].isPending }) else {
                break
            }
            if state == .recording && backgroundUploadsPausedForLiveRecording {
                break
            }
            guard let config = loadConfig() else {
                if recordingFinished {
                    currentTranscriptionTask = nil
                    showError(kind: .invalidKey, message: GroqError.invalidKey.presentation.message, action: .settings)
                    return
                }
                backgroundUploadsPausedForLiveRecording = true
                break
            }

            let part = sessionParts[partIdx]
            let previousText = sessionParts[0..<partIdx]
                .reversed()
                .compactMap(\.cleanedText)
                .first { !$0.isEmpty }
            let prompt = TranscriptionPrompt.make(previousText: previousText)
            let gemini: PartTranscription.TranscribeWithGemini? = config.geminiAPIKey.map { key in
                let vocabulary = SpellingFixes(loadSpellingFixes()).names
                return { url in try await transcribeWithGemini(url, key, vocabulary) }
            }
            let model = gemini == nil ? GroqClient.model : GeminiClient.model

            AppLog.audit(
                "transcription started model=\(model) part=\(part.index)",
                category: .network,
                metadata: workflowMetadata(["model": model, "part_index": String(part.index)], includeTargetApp: true)
            )

            do {
                let partIndex = part.index
                let (transcript, cleaned) = try await PartTranscription.run(
                    part.audioURL,
                    prompt: prompt,
                    gemini: gemini,
                    transcribe: { url, prompt in try await transcribeAudio(url, config, prompt) },
                    onGemini: { report in
                        var values = [
                            "elapsed_ms": String(Int(report.elapsedSeconds * 1000)),
                            "outcome": report.outcome.diagnosticCode,
                            "part_index": String(partIndex)
                        ]
                        if let words = report.words { values["words"] = String(words) }
                        if let voiced = report.voicedSeconds { values["voiced_s"] = String(format: "%.1f", voiced) }
                        AppLog.metric("gemini_part", category: .network, level: .event, values: values)
                    }
                )
                guard !Task.isCancelled,
                      currentWorkflowID == workflowID,
                      (state == .recording || state == .processing)
                else {
                    AppLog.debug("ignoring late transcription callback after state reset", category: .network)
                    return
                }
                AppLog.audit(
                    "transcription succeeded part=\(part.index) chars=\(transcript.text.count)",
                    category: .network,
                    metadata: workflowMetadata(
                        ["part_index": String(part.index), "transcription_chars": String(transcript.text.count)],
                        includeTargetApp: true
                    )
                )

                AppLog.metric(
                    "transcript_cleanup",
                    category: .network,
                    level: .debug,
                    values: [
                        "candidates": String(TranscriptCleanup.candidates(in: transcript.segments, prompt: prompt).count),
                        "changed": String(cleaned != transcript.text),
                        "part_index": String(part.index)
                    ]
                )
                if let currentIdx = sessionParts.firstIndex(where: { $0.index == part.index }) {
                    sessionParts[currentIdx].cleanedText = cleaned
                    sessionParts[currentIdx].rawText = transcript.text
                    sessionParts[currentIdx].failedError = nil
                    if state == .recording {
                        let completedCount = sessionParts.filter(\.isCompleted).count
                        ui.updateCompletedParts(completedCount)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      currentWorkflowID == workflowID,
                      (state == .recording || state == .processing)
                else {
                    AppLog.debug("ignoring late transcription error after state reset", category: .network)
                    return
                }
                let groqError = (error as? GroqError) ?? .other(error.localizedDescription)
                AppLog.audit(
                    "transcription failed part=\(part.index) kind=\(groqError.diagnosticCode)",
                    category: .network,
                    metadata: workflowMetadata(
                        ["error_kind": groqError.diagnosticCode, "part_index": String(part.index)],
                        includeTargetApp: true
                    )
                )
                if let detail = groqError.diagnosticSummary, !detail.isEmpty {
                    AppLog.debug(
                        "transcription failed part=\(part.index) kind=\(groqError.diagnosticCode) detail=\(detail)",
                        category: .network
                    )
                }
                if let currentIdx = sessionParts.firstIndex(where: { $0.index == part.index }) {
                    sessionParts[currentIdx].failedError = groqError
                }

                if state == .recording {
                    switch groqError {
                    case .rateLimited, .invalidKey, .accountRestricted:
                        backgroundUploadsPausedForLiveRecording = true
                    default:
                        break
                    }
                    break
                } else {
                    break
                }
            }
        }

        guard !Task.isCancelled, currentWorkflowID == workflowID else { return }
        currentTranscriptionTask = nil

        guard recordingFinished, state == .processing else { return }

        if let firstFailure = sessionParts.compactMap(\.failedError).first {
            showTranscriptionError(firstFailure)
            return
        }

        if sessionParts.contains(where: { $0.isPending }) {
            drainPendingPartsIfNeeded()
            return
        }

        let assembled = sessionParts
            .compactMap(\.cleanedText)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let hadRemoval = sessionParts.contains { $0.rawText != nil && $0.rawText != $0.cleanedText }
        if hadRemoval {
            lastOriginalTranscript = sessionParts
                .compactMap { $0.rawText ?? $0.cleanedText }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        } else {
            lastOriginalTranscript = nil
        }

        guard !assembled.isEmpty else {
            // Groq answers the same bytes the same way, so there is nothing to retry.
            recorder.cleanup(audioResolved: true)
            sessionParts = []
            recordingFinished = false
            showTransientPanelNotice(
                SharedStrings.noSpeech,
                tone: .quiet,
                reactivateTargetOnDismiss: true,
                workflowOutcome: "no_speech"
            )
            return
        }

        recorder.cleanup(audioResolved: true)
        sessionParts = []
        recordingFinished = false
        pasteText(SpellingFixes(loadSpellingFixes()).apply(to: assembled))
    }

    private func retryTranscription() {
        guard hasRetainedRetryableAudio else {
            AppLog.debug("retry requested but no retained audio files; starting new recording", category: .network)
            completeWorkflowIfNeeded(outcome: "retry_without_audio", reason: "retry requested without retained audio")
            transition(to: .idle, reason: "retry fallback to new recording")
            ui.dismissPanel()
            startRecording(triggerSource: "retry_fallback")
            return
        }

        AppLog.audit("retrying transcription", category: .network, metadata: workflowMetadata(includeTargetApp: true))

        guard loadConfig() != nil else {
            showError(kind: .invalidKey, message: GroqError.invalidKey.presentation.message, action: .settings)
            return
        }

        if currentWorkflowID == nil {
            beginWorkflow(triggerSource: "retry")
        }

        for index in sessionParts.indices where !sessionParts[index].isCompleted {
            sessionParts[index].failedError = nil
        }
        recordingFinished = true
        backgroundUploadsPausedForLiveRecording = false

        transition(to: .processing, reason: "retry transcription")
        ui.showProcessing()
        drainPendingPartsIfNeeded()
    }

    private func cancel() {
        AppLog.audit(
            "cancel requested in state=\(describe(state))",
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
        )
        if case .recording = state {
            // Undo is offered from the first sound: a take with none has nothing to keep.
            let elapsed = firstSoundAt.map { max(0, now() - $0) } ?? 0
            let canUndo = firstSoundAt != nil && (elapsed >= TakeTiming.undoableAfter || !sessionParts.isEmpty)
            if canUndo {
                discardRecordingWithUndo(elapsed: elapsed)
                return
            }
            AppLog.audit("recording stop issued process_recording=false", category: .audio, metadata: workflowMetadata())
            recorder.setPartReadyHandler(nil)
            recorder.stop(processRecording: false) { _ in }
        }
        if currentTranscriptionTask != nil {
            AppLog.audit("transcription request cancelled", category: .network, metadata: workflowMetadata())
        }
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        invalidatePendingPaste()
        completeWorkflowIfNeeded(outcome: "cancelled", reason: "cancel requested")
        resetToIdle(reason: "cancel")
    }

    private func discardRecordingWithUndo(elapsed: TimeInterval) {
        let workflowID = currentWorkflowID
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        recorder.setPartReadyHandler(nil)
        pendingUndoAfterStop = false

        transition(to: .discarded(elapsed), reason: "long take discarded with undo window")
        ui.showDiscarded(elapsed)

        if !isSimulatedRecording {
            pendingFinalPartForDiscard = true
            recorder.stop(processRecording: true) { [weak self] finalPart in
                guard let self, self.currentWorkflowID == workflowID else { return }
                self.pendingFinalPartForDiscard = false
                if let finalPart {
                    self.insertSessionPart(finalPart)
                }
                if self.pendingUndoAfterStop {
                    self.pendingUndoAfterStop = false
                    guard case .processing = self.state else { return }
                    self.handleFinalPartOnStop(nil)
                }
            }
        } else {
            pendingFinalPartForDiscard = false
        }

        invalidateDiscardUndo()
        let token = discardUndoToken
        dispatchAfter(TakeTiming.undoWindow) { [weak self] in
            guard let self, self.discardUndoToken == token else { return }
            guard case .discarded = self.state else { return }
            self.confirmDiscard(reason: "discard_expired")
        }
    }

    private func undoDiscard() {
        guard case .discarded = state else { return }
        AppLog.audit("discard undone; proceeding to transcribe", category: .app, metadata: workflowMetadata(includeTargetApp: true))
        invalidateDiscardUndo()
        transition(to: .processing, reason: "discard undone")
        ui.showProcessing()
        if pendingFinalPartForDiscard {
            pendingUndoAfterStop = true
        } else {
            handleFinalPartOnStop(nil)
        }
    }

    private func confirmDiscard(reason: String) {
        AppLog.audit("discard confirmed reason=\(reason)", category: .app, metadata: workflowMetadata(includeTargetApp: true))
        invalidateDiscardUndo()
        pendingFinalPartForDiscard = false
        pendingUndoAfterStop = false
        completeWorkflowIfNeeded(outcome: "cancelled", reason: reason)
        resetToIdle(reason: reason)
    }

    private func invalidateDiscardUndo() {
        discardUndoToken = UUID()
    }

    private func dismissNotice() {
        AppLog.audit("dismissing notice state", category: .app, metadata: workflowMetadata(includeTargetApp: true))
        if let outcome = panelNoticeWorkflowOutcome {
            completeWorkflowIfNeeded(outcome: outcome, reason: "notice dismissed explicitly")
        }
        invalidatePanelNotice()
        transition(to: .idle, reason: "notice dismissed")
        ui.dismissPanel()
    }

    private func dismissError() {
        AppLog.audit("dismissing error state", category: .app, metadata: workflowMetadata(includeTargetApp: true))
        resetToIdle(reason: "error dismissed")
    }

    private func showTranscriptionError(_ error: GroqError) {
        let shown = Self.panelError(for: error)
        showError(kind: shown.kind, message: shown.message, action: shown.action)
    }

    private func showError(kind: ErrorKind, message: String, action: WaveformView.ErrorAction) {
        AppLog.audit(
            "showing error kind=\(describe(kind))",
            category: .ui,
            metadata: workflowMetadata(["error_kind": describe(kind)], includeTargetApp: true)
        )
        invalidatePanelNotice()
        transition(to: .error(kind), reason: "error shown")
        ui.showError(message, action)
    }

    private func handleErrorAction(_ kind: ErrorKind) {
        AppLog.audit(
            "error action invoked for kind=\(describe(kind))",
            category: .ui,
            metadata: workflowMetadata(["error_kind": describe(kind)], includeTargetApp: true)
        )
        switch kind {
        case .retryable:
            retryTranscription()
        case .tooLarge, .noSound:
            resetToIdle(reason: "\(describe(kind)) error action", reactivateTarget: false)
            startRecording()
        case .invalidKey, .restrictedAccount:
            pendingRetryAfterSettingsSave = hasRetainedRetryableAudio
            ui.dismissPanel()
            transition(to: .idle, reason: "open settings from error action")
            completeWorkflowIfNeeded(outcome: "error_action_open_settings", reason: "open settings from error action")
            showSettings()
        case .micDenied:
            openMicrophoneSettings()
            ui.dismissPanel()
            transition(to: .idle, reason: "open mic settings from error action")
            completeWorkflowIfNeeded(outcome: "error_action_open_mic_settings", reason: "open mic settings from error action")
        case .other:
            break
        }
    }

    private func resetToIdle(reason: String, reactivateTarget: Bool = true) {
        AppLog.audit(
            "resetting to idle reason=\(reason) reactivate_target=\(reactivateTarget)",
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
        )
        recorder.setPartReadyHandler(nil)
        // Dismissing an error leaves the take untranscribed, so its saved audio stays.
        var leavesFailedTake = false
        if case .error = state { leavesFailedTake = true }
        recorder.cleanup(audioResolved: !leavesFailedTake)
        sessionParts = []
        recordingFinished = false
        isSimulatedRecording = false
        simulatedFirstSoundAt = nil
        pendingFinalPartForDiscard = false
        pendingUndoAfterStop = false
        backgroundUploadsPausedForLiveRecording = false
        pendingRetryAfterSettingsSave = false
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        invalidatePendingPaste()
        invalidatePanelNotice()
        invalidateDiscardUndo()
        ui.updateCompletedParts(0)
        transition(to: .idle, reason: reason)
        ui.dismissPanel()
        if reactivateTarget {
            focusTracker.reactivate(dictationTargetApp)
        }
        completeWorkflowIfNeeded(outcome: "reset_to_idle", reason: reason)
    }

    private func pasteText(_ text: String) {
        let clipboardWriteSucceeded = writeClipboard(text)

        AppLog.metric(
            "paste_path",
            category: .app,
            level: .audit,
            values: [
                "chars": String(text.count),
                "clipboard_write_succeeded": String(clipboardWriteSucceeded),
                "phase": "clipboard_write"
            ].merging(workflowMetadata(includeTargetApp: true) ?? [:], uniquingKeysWith: { current, _ in current })
        )

        switch Self.initialPasteDisposition(clipboardWriteSucceeded: clipboardWriteSucceeded) {
        case .clipboardWriteFailed:
            completeWorkflowIfNeeded(outcome: "clipboard_write_failed", reason: "clipboard write failed")
            AppLog.error("failed to write transcription to clipboard", category: .app)
            showTransientPanelNotice(AppStrings.Panel.clipboardWriteFailed, tone: .warning)
        case .autoPaste:
            ui.dismissPanel()
            transition(to: .pendingPaste, reason: "awaiting final paste execution")
            focusTracker.reactivate(dictationTargetApp)
            schedulePendingPasteExecution()
        case .clipboardOnly:
            break
        }
    }

    static func defaultWriteToClipboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private func invalidatePanelNotice() {
        panelNoticeToken = UUID()
        panelNoticeWorkflowOutcome = nil
    }

    private func invalidatePendingPaste() {
        pendingPasteToken = UUID()
    }

    private func schedulePendingPasteExecution() {
        invalidatePendingPaste()
        let token = pendingPasteToken

        dispatchAfter(AppConstants.Timing.simulatedPasteDelay) { [weak self] in
            guard let self, self.pendingPasteToken == token else { return }
            guard case .pendingPaste = self.state else { return }
            self.executePendingPaste()
        }
    }

    private func showTransientPanelNotice(
        _ message: String,
        tone: WaveformView.NoticeTone = .success,
        duration: TimeInterval = TakeTiming.resultShownOnMac,
        reactivateTargetOnDismiss: Bool = false,
        workflowOutcome: String? = nil
    ) {
        invalidatePanelNotice()
        let token = panelNoticeToken
        panelNoticeWorkflowOutcome = workflowOutcome

        transition(to: .notice, reason: "panel notice shown")
        AppLog.audit(
            "panel notice shown reactivate_target=\(reactivateTargetOnDismiss)",
            category: .ui,
            metadata: workflowMetadata(includeTargetApp: true)
        )
        ui.showNotice(message, tone)

        dispatchAfter(duration) { [weak self] in
            guard let self, self.panelNoticeToken == token else { return }
            guard case .notice = self.state else { return }
            if let outcome = self.panelNoticeWorkflowOutcome {
                self.completeWorkflowIfNeeded(outcome: outcome, reason: "notice auto-dismissed")
            }
            AppLog.audit(
                "panel notice auto-dismissed reactivate_target=\(reactivateTargetOnDismiss)",
                category: .ui,
                metadata: self.workflowMetadata(includeTargetApp: true)
            )
            self.transition(to: .idle, reason: "panel notice dismissed")
            self.invalidatePanelNotice()
            self.ui.dismissPanel()
            if reactivateTargetOnDismiss {
                self.focusTracker.reactivate(self.dictationTargetApp)
            }
        }
    }

    private func transition(to newState: DictationState, reason: String) {
        let oldState = state
        state = newState
        onStateChanged?(newState)
        AppLog.audit(
            "state \(describe(oldState)) -> \(describe(newState)) reason=\(reason)",
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
        )
    }

    private func describe(_ state: DictationState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording: return "recording"
        case .processing: return "processing"
        case .pendingPaste: return "pendingPaste"
        case .notice: return "notice"
        case .discarded: return "discarded"
        case .error(let kind): return "error(\(describe(kind)))"
        }
    }

    private func describe(_ kind: ErrorKind) -> String {
        switch kind {
        case .retryable: return "retryable"
        case .tooLarge: return "tooLarge"
        case .invalidKey: return "invalidKey"
        case .micDenied: return "micDenied"
        case .restrictedAccount: return "restrictedAccount"
        case .noSound: return "noSound"
        case .other: return "other"
        }
    }

    private func describe(_ app: NSRunningApplication?) -> String {
        guard let app else { return "n/a" }
        let name = app.localizedName ?? "unknown"
        let bundleID = app.bundleIdentifier ?? "unknown.bundle"
        return "\(name) (\(bundleID))"
    }

    private func executePendingPaste() {
        let postEventAccessGranted = ensurePostEventAccessForSimulatedPaste()

        AppLog.metric(
            "paste_path",
            category: .app,
            level: .audit,
            values: [
                "phase": "execution",
                "post_event_access_granted": String(postEventAccessGranted)
            ].merging(workflowMetadata(includeTargetApp: true) ?? [:], uniquingKeysWith: { current, _ in current })
        )

        switch Self.executionPasteDisposition(postEventAccessGranted: postEventAccessGranted) {
        case .autoPaste:
            AppLog.audit("auto-paste execution proceeding", category: .app, metadata: workflowMetadata(includeTargetApp: true))
            transition(to: .idle, reason: "transcription pasted")
            postPasteShortcut()
            completeWorkflowIfNeeded(outcome: "auto_paste", reason: "simulated paste posted")
        case .clipboardOnly:
            AppLog.event("post-event access unavailable; keeping transcription in clipboard", category: .app)
            handlePostEventPermissionDenied()
        case .clipboardWriteFailed:
            showTransientPanelNotice(AppStrings.Panel.clipboardWriteFailed, tone: .warning)
        }
    }

    private func ensurePostEventAccessForSimulatedPaste() -> Bool {
        switch permissionService.preflightPostEventAccess() {
        case .granted, .unavailable:
            return true
        case .denied:
            guard !hasRequestedPostEventAccess else { return false }

            hasRequestedPostEventAccess = true
            AppLog.event(
                "post-event access not granted, prompting user",
                category: .app,
                metadata: workflowMetadata(includeTargetApp: true)
            )
            let status = permissionService.requestPostEventAccess()
            AppLog.audit(
                "post-event access request completed status=\(describe(status))",
                category: .app,
                metadata: workflowMetadata(["post_event_status": describe(status)], includeTargetApp: true)
            )
            return status == .granted || status == .unavailable
        }
    }

    private func handlePostEventPermissionDenied() {
        AppLog.audit(
            "post-event access denied; clipboard-only notice shown",
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
        )
        shownPermissionGuidanceActions.insert(.postEventDenied)
        let handling = Self.postEventDeniedHandling(openedSystemSettings: false)
        showTransientPanelNotice(
            handling.noticeMessage,
            tone: .success,
            duration: AppConstants.Timing.autoPasteBlockedNoticeDuration,
            reactivateTargetOnDismiss: handling.shouldReactivateTargetOnDismiss,
            workflowOutcome: "post_event_denied_clipboard_only"
        )
    }

    private func applyConfig() {
        guard let config = loadConfig() else { return }
        recorder.selectedDeviceUID = config.micUID
    }

    private static func defaultSimulatePaste() {
        let eventSource = CGEventSource(stateID: .combinedSessionState)
        eventSource?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        let vKey: CGKeyCode = 0x09
        let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: vKey, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: vKey, keyDown: false)
        AppLog.audit(
            "simulated paste posting key_events_created=\((keyDown != nil && keyUp != nil) ? "true" : "false")",
            category: .app
        )
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cgAnnotatedSessionEventTap)
        keyUp?.post(tap: .cgAnnotatedSessionEventTap)
    }

    private func beginWorkflow(triggerSource: String) {
        currentWorkflowID = UUID().uuidString
        AppLog.audit(
            "workflow started trigger=\(triggerSource)",
            category: .app,
            metadata: workflowMetadata(["input_source": triggerSource], includeTargetApp: true)
        )
    }

    private func completeWorkflowIfNeeded(outcome: String, reason: String) {
        guard currentWorkflowID != nil else { return }
        AppLog.audit(
            "workflow finished outcome=\(outcome) reason=\(reason)",
            category: .app,
            metadata: workflowMetadata(["workflow_outcome": outcome], includeTargetApp: true)
        )
        currentWorkflowID = nil
    }

    private func workflowMetadata(
        _ metadata: [String: String] = [:],
        includeTargetApp: Bool = false
    ) -> [String: String]? {
        var values = metadata

        if let currentWorkflowID {
            values["workflow_id"] = currentWorkflowID
        }

        if includeTargetApp, let app = dictationTargetApp {
            values["target_app_name"] = app.localizedName ?? "unknown"
            values["target_app_bundle_id"] = app.bundleIdentifier ?? "unknown.bundle"
            values["target_app_pid"] = String(app.processIdentifier)
        }

        return values.isEmpty ? nil : values
    }

    private func describe(_ status: PermissionService.EventAccessStatus) -> String {
        switch status {
        case .granted: return "granted"
        case .denied: return "denied"
        case .unavailable: return "unavailable"
        }
    }

    static func shouldPresentPostEventDeniedGuidance(
        shownActions: Set<PermissionService.GuidanceAction>
    ) -> Bool {
        !shownActions.contains(.postEventDenied)
    }

    static func panelError(for error: GroqError) -> PanelError {
        let shown = error.presentation
        let kind: ErrorKind
        switch error {
        case .invalidKey: kind = .invalidKey
        case .accountRestricted: kind = .restrictedAccount
        case .fileTooLarge: kind = .tooLarge
        default: kind = shown.remedy == .retry ? .retryable : .other
        }
        let action: WaveformView.ErrorAction
        switch shown.remedy {
        case .retry: action = .retry
        case .settings: action = .settings
        case .newRecording: action = .newRecording
        case .nothing: action = .dismissOnly
        }
        return PanelError(kind: kind, message: shown.message, action: action)
    }

    static func toggleAction(for state: DictationState) -> ToggleAction {
        switch state {
        case .idle:
            return .startRecording
        case .recording:
            return .stopAndTranscribe
        case .discarded:
            return .undoDiscard
        case .processing, .pendingPaste, .notice:
            return .ignore
        case .error(let kind):
            return .handleError(kind)
        }
    }

    static func escapeAction(for state: DictationState) -> EscapeAction {
        switch state {
        case .recording, .processing, .pendingPaste:
            return .cancelActiveWork
        case .discarded:
            return .confirmDiscard
        case .notice:
            return .dismissNotice
        case .error:
            return .dismissError
        case .idle:
            return .ignore
        }
    }

    static func shouldHandleRecorderStopCallback(for state: DictationState) -> Bool {
        switch state {
        case .processing, .discarded:
            return true
        case .idle, .recording, .pendingPaste, .notice, .error:
            return false
        }
    }

    static func shouldHandleTranscriptionCallback(for state: DictationState) -> Bool {
        if case .processing = state {
            return true
        }
        return false
    }

    static func initialPasteDisposition(clipboardWriteSucceeded: Bool) -> PasteDisposition {
        guard clipboardWriteSucceeded else { return .clipboardWriteFailed }
        return .autoPaste
    }

    static func executionPasteDisposition(postEventAccessGranted: Bool) -> PasteDisposition {
        postEventAccessGranted ? .autoPaste : .clipboardOnly
    }

    static func pasteDisposition(clipboardWriteSucceeded: Bool, canAutoPaste: Bool) -> PasteDisposition {
        guard clipboardWriteSucceeded else { return .clipboardWriteFailed }
        return .autoPaste
    }

    static func postEventDeniedHandling(openedSystemSettings: Bool) -> PostEventDeniedHandling {
        PostEventDeniedHandling(
            shouldReactivateTargetOnDismiss: !openedSystemSettings,
            noticeMessage: AppStrings.Panel.copiedToClipboardAutoPasteDenied
        )
    }
}
