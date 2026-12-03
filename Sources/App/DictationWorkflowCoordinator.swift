import AVFoundation
import ApplicationServices
import Cocoa
import GroqDictateCore

final class DictationWorkflowCoordinator {
    typealias TranscribeAudio = @Sendable (URL, Config) async throws -> GroqTranscript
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
        case other
    }

    enum DictationState: Equatable {
        case idle
        case recording
        case processing
        case pendingPaste
        case notice
        case error(ErrorKind)
    }

    enum ToggleAction: Equatable {
        case startRecording
        case stopAndTranscribe
        case handleError(ErrorKind)
        case ignore
    }

    enum EscapeAction: Equatable {
        case cancelActiveWork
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
        let showProcessing: () -> Void
        let showStartingMic: (AudioRecorder) -> Void
        let showRecording: (AudioRecorder) -> Void
    }

    struct ErrorPresentation: Equatable {
        let kind: ErrorKind
        let message: String
        let action: WaveformView.ErrorAction
    }

    private let recorder: AudioRecorder
    private let focusTracker: FocusTracker
    private let transcribeAudio: TranscribeAudio
    private let permissionService: PermissionService
    private let loadConfig: () -> Config?
    private let openMicrophoneSettings: () -> Void
    private let showSettings: () -> Void
    private let ui: UI
    private let dispatchAfter: (TimeInterval, @escaping () -> Void) -> Void

    private(set) var state: DictationState = .idle
    private(set) var dictationTargetApp: NSRunningApplication?
    var onStateChanged: ((DictationState) -> Void)?

    private var hasRequestedPostEventAccess = false
    private var shownPermissionGuidanceActions = Set<PermissionService.GuidanceAction>()
    private var lastAudioFileURL: URL?
    private var pendingRetryAfterSettingsSave = false
    /// Groq's text for the last dictation when cleanup removed something.
    private(set) var lastOriginalTranscript: String?
    private var currentTranscriptionTask: Task<Void, Never>?
    private var currentWorkflowID: String?
    private var panelNoticeToken = UUID()
    private var panelNoticeWorkflowOutcome: String?
    private var pendingPasteToken = UUID()

    init(
        recorder: AudioRecorder,
        focusTracker: FocusTracker,
        transcribeAudio: @escaping TranscribeAudio = DictationWorkflowCoordinator.makeDefaultTranscriber(),
        permissionService: PermissionService = .shared,
        loadConfig: @escaping () -> Config?,
        openMicrophoneSettings: @escaping () -> Void,
        showSettings: @escaping () -> Void,
        ui: UI,
        dispatchAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.recorder = recorder
        self.focusTracker = focusTracker
        self.transcribeAudio = transcribeAudio
        self.permissionService = permissionService
        self.loadConfig = loadConfig
        self.openMicrophoneSettings = openMicrophoneSettings
        self.showSettings = showSettings
        self.ui = ui
        self.dispatchAfter = dispatchAfter
    }

    static func makeDefaultTranscriber(client: GroqClient = GroqClient(policy: .macOS)) -> TranscribeAudio {
        { fileURL, config in
            try await client.transcribe(
                fileURL: fileURL,
                apiKey: config.apiKey,
                model: config.model,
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
        case .recording, .processing, .pendingPaste:
            return true
        case .idle, .notice, .error:
            return false
        }
    }

    var shouldConsumeEscape: Bool {
        switch state {
        case .idle:
            return false
        case .recording, .processing, .pendingPaste, .notice, .error:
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
        guard state == .idle,
              let fileURL = lastAudioFileURL,
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            return false
        }
        AppLog.audit("auto-retrying retained audio after settings save", category: .network, metadata: workflowMetadata(includeTargetApp: true))
        retryTranscription()
        return true
    }

    private func startRecording(triggerSource: String = "unknown") {
        pendingRetryAfterSettingsSave = false
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .denied || micStatus == .restricted {
            AppLog.event("recording blocked: microphone permission denied", category: .audio)
            showError(kind: .micDenied, message: AppStrings.Errors.micDenied, action: .settings)
            return
        }

        dictationTargetApp = focusTracker.currentExternalApp()
        beginWorkflow(triggerSource: triggerSource)
        AppLog.audit(
            "recording requested",
            category: .audio,
            metadata: workflowMetadata(["input_source": triggerSource], includeTargetApp: true)
        )
        invalidatePanelNotice()
        applyConfig()

        let workflowID = currentWorkflowID
        recorder.setRecordingReadyHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.state == .recording, self.currentWorkflowID == workflowID else { return }
                AppLog.metric("recording_input_ready", category: .audio, level: .debug, values: [:])
                self.ui.showRecording(self.recorder)
            }
        }

        do {
            try recorder.start()
            transition(to: .recording, reason: "recording started")
            ui.showStartingMic(recorder)
        } catch {
            recorder.setRecordingReadyHandler(nil)
            recorder.cleanup()
            completeWorkflowIfNeeded(outcome: "recording_start_failed", reason: "recorder start failed")
            AppLog.error("failed to start recording (\(error.localizedDescription))", category: .audio)
            showError(kind: .other, message: AppStrings.Errors.micError, action: .dismissOnly)
        }
    }

    private func stopAndTranscribe() {
        guard case .recording = state else { return }

        recorder.setRecordingReadyHandler(nil)
        transition(to: .processing, reason: "recording stopped, preparing transcription")
        ui.showProcessing()

        recorder.stop { [weak self] fileURL in
            guard let self else { return }
            guard Self.shouldHandleRecorderStopCallback(for: self.state) else {
                AppLog.debug("ignoring late recorder stop callback after state reset", category: .audio)
                return
            }
            AppLog.debug("audio capture ready", category: .audio)
            self.lastAudioFileURL = fileURL

            guard let config = self.loadConfig() else {
                self.showError(kind: .invalidKey, message: AppStrings.Errors.invalidKey, action: .settings)
                return
            }

            self.transcribe(fileURL: fileURL, config: config)
        }
    }

    private func transcribe(fileURL: URL, config: Config) {
        let workflowID = currentWorkflowID
        let transcribeAudio = self.transcribeAudio
        AppLog.audit(
            "transcription started model=\(config.model)",
            category: .network,
            metadata: workflowMetadata(["model": config.model], includeTargetApp: true)
        )
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = Task { @MainActor [weak self] in
            do {
                let transcript = try await transcribeAudio(fileURL, config)
                guard let self,
                      !Task.isCancelled,
                      self.currentWorkflowID == workflowID,
                      Self.shouldHandleTranscriptionCallback(for: self.state)
                else {
                    AppLog.debug("ignoring late transcription callback after state reset", category: .network)
                    return
                }
                AppLog.audit(
                    "transcription succeeded chars=\(transcript.text.count)",
                    category: .network,
                    metadata: self.workflowMetadata(["transcription_chars": String(transcript.text.count)], includeTargetApp: true)
                )
                await self.finishTranscription(transcript, audioURL: fileURL, config: config, workflowID: workflowID)
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.currentWorkflowID == workflowID,
                      Self.shouldHandleTranscriptionCallback(for: self.state)
                else {
                    AppLog.debug("ignoring late transcription callback after state reset", category: .network)
                    return
                }
                self.currentTranscriptionTask = nil
                let groqError = (error as? GroqError) ?? .other(error.localizedDescription)
                AppLog.audit(
                    "transcription failed kind=\(groqError.diagnosticCode)",
                    category: .network,
                    metadata: self.workflowMetadata(["error_kind": groqError.diagnosticCode], includeTargetApp: true)
                )
                if let detail = groqError.diagnosticSummary, !detail.isEmpty {
                    AppLog.debug(
                        "transcription failed kind=\(groqError.diagnosticCode) detail=\(detail)",
                        category: .network
                    )
                } else {
                    AppLog.debug("transcription failed kind=\(groqError.diagnosticCode)", category: .network)
                }
                self.showTranscriptionError(groqError)
            }
        }
    }

    private func retryTranscription() {
        guard let fileURL = lastAudioFileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            AppLog.debug("retry requested but no last audio file; starting new recording", category: .network)
            completeWorkflowIfNeeded(outcome: "retry_without_audio", reason: "retry requested without retained audio")
            transition(to: .idle, reason: "retry fallback to new recording")
            ui.dismissPanel()
            startRecording(triggerSource: "retry_fallback")
            return
        }

        AppLog.audit("retrying transcription", category: .network, metadata: workflowMetadata(includeTargetApp: true))

        guard let config = loadConfig() else {
            showError(kind: .invalidKey, message: AppStrings.Errors.invalidKey, action: .settings)
            return
        }

        transition(to: .processing, reason: "retry transcription")
        ui.showProcessing()
        transcribe(fileURL: fileURL, config: config)
    }

    private func cancel() {
        AppLog.audit(
            "cancel requested in state=\(describe(state))",
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
        )
        if case .recording = state {
            AppLog.audit("recording stop issued process_recording=false", category: .audio, metadata: workflowMetadata())
            recorder.setRecordingReadyHandler(nil)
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
        let presentation = Self.errorPresentation(for: error)
        showError(kind: presentation.kind, message: presentation.message, action: presentation.action)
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
        case .tooLarge:
            resetToIdle(reason: "too-large error action", reactivateTarget: false)
            startRecording()
        case .invalidKey, .restrictedAccount:
            pendingRetryAfterSettingsSave = lastAudioFileURL != nil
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
        recorder.setRecordingReadyHandler(nil)
        recorder.cleanup()
        lastAudioFileURL = nil
        pendingRetryAfterSettingsSave = false
        currentTranscriptionTask?.cancel()
        currentTranscriptionTask = nil
        invalidatePendingPaste()
        invalidatePanelNotice()
        transition(to: .idle, reason: reason)
        ui.dismissPanel()
        if reactivateTarget {
            focusTracker.reactivate(dictationTargetApp)
        }
        completeWorkflowIfNeeded(outcome: "reset_to_idle", reason: reason)
    }

    /// Removes phantom phrases Whisper wrote over silence, checking the WAV
    /// before it is deleted, then applies the user's spelling fixes.
    @MainActor
    private func finishTranscription(
        _ transcript: GroqTranscript,
        audioURL: URL,
        config: Config,
        workflowID: String?
    ) async {
        let transcribeAudio = self.transcribeAudio
        let cleaned = await TranscriptCleanup.cleaned(
            transcript,
            voicedSeconds: { ranges in await SpeechCheck.voicedSeconds(in: ranges, fileURL: audioURL) },
            retranscribe: { range in
                guard let clip = await AudioClip.m4a(from: audioURL, range: range) else { return nil }
                defer { try? FileManager.default.removeItem(at: clip) }
                return try? await transcribeAudio(clip, config).text
            }
        )
        guard !Task.isCancelled,
              self.currentWorkflowID == workflowID,
              Self.shouldHandleTranscriptionCallback(for: self.state)
        else {
            AppLog.debug("ignoring transcript cleanup after state reset", category: .network)
            return
        }
        self.currentTranscriptionTask = nil
        AppLog.metric(
            "transcript_cleanup",
            category: .network,
            level: .debug,
            values: [
                "candidates": String(TranscriptCleanup.candidates(in: transcript.segments).count),
                "changed": String(cleaned != transcript.text)
            ]
        )
        self.lastOriginalTranscript = cleaned == transcript.text ? nil : transcript.text
        // Like an empty answer from Groq: the WAV stays so Retry can resend it.
        guard !cleaned.isEmpty else {
            self.showTranscriptionError(.emptyTranscription)
            return
        }
        self.recorder.cleanup()
        self.lastAudioFileURL = nil
        self.pasteText(SpellingFixes(Config.loadSpellingFixes()).apply(to: cleaned))
    }

    private func pasteText(_ text: String) {
        let clipboardWriteSucceeded = writeToClipboard(text)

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

    private func writeToClipboard(_ text: String) -> Bool {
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
        duration: TimeInterval = AppConstants.Timing.noticeDuration,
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
            simulatePaste()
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
        recorder.inputGain = config.inputGain
        recorder.selectedDeviceUID = config.micUID
    }

    private func simulatePaste() {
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
            category: .app,
            metadata: workflowMetadata(includeTargetApp: true)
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

    static func errorPresentation(for error: GroqError) -> ErrorPresentation {
        switch error {
        case .rateLimited(let retryAfter):
            let message = retryAfter.map { "Rate limited (\(Int(ceil($0)))s)" } ?? AppStrings.Errors.tryAgain
            return ErrorPresentation(kind: .retryable, message: message, action: .retry)
        case .serverUnavailable:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.groqUnavailable, action: .retry)
        case .timedOut:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.transcriptionTimedOut, action: .retry)
        case .emptyTranscription:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.noSpeechDetected, action: .retry)
        case .failedDependency:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.temporaryServiceIssue, action: .retry)
        case .capacityExceeded:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.serviceAtCapacity, action: .retry)
        case .networkUnavailable:
            return ErrorPresentation(kind: .retryable, message: AppStrings.Errors.networkUnavailable, action: .retry)
        case .fileTooLarge:
            return ErrorPresentation(kind: .tooLarge, message: AppStrings.Errors.recordingTooLarge, action: .newRecording)
        case .invalidKey:
            return ErrorPresentation(kind: .invalidKey, message: AppStrings.Errors.invalidKey, action: .settings)
        case .accountRestricted:
            return ErrorPresentation(kind: .restrictedAccount, message: AppStrings.Errors.orgRestricted, action: .settings)
        case .forbidden:
            return ErrorPresentation(kind: .other, message: AppStrings.Errors.accessDenied, action: .dismissOnly)
        case .badRequest:
            return ErrorPresentation(kind: .other, message: AppStrings.Errors.requestRejected, action: .dismissOnly)
        case .unprocessable, .unreadableAudio:
            return ErrorPresentation(kind: .other, message: AppStrings.Errors.couldntProcessAudio, action: .dismissOnly)
        case .notFound:
            return ErrorPresentation(kind: .other, message: AppStrings.Errors.resourceNotFound, action: .dismissOnly)
        case .decodingFailed, .other:
            return ErrorPresentation(kind: .other, message: AppStrings.Errors.unexpectedTranscriptionError, action: .dismissOnly)
        }
    }

    static func toggleAction(for state: DictationState) -> ToggleAction {
        switch state {
        case .idle:
            return .startRecording
        case .recording:
            return .stopAndTranscribe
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
        case .notice:
            return .dismissNotice
        case .error:
            return .dismissError
        case .idle:
            return .ignore
        }
    }

    static func shouldHandleRecorderStopCallback(for state: DictationState) -> Bool {
        if case .processing = state {
            return true
        }
        return false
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
