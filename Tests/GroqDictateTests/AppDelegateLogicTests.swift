import XCTest
@testable import GroqDictate

final class AppDelegateLogicTests: XCTestCase {
    func testToggleAction_matchesDictationState() {
        XCTAssertEqual(AppDelegate.toggleAction(for: .idle), .startRecording)
        XCTAssertEqual(AppDelegate.toggleAction(for: .recording), .stopAndTranscribe)
        XCTAssertEqual(AppDelegate.toggleAction(for: .processing), .ignore)
        XCTAssertEqual(AppDelegate.toggleAction(for: .pendingPaste), .ignore)
        XCTAssertEqual(AppDelegate.toggleAction(for: .notice), .ignore)
        XCTAssertEqual(AppDelegate.toggleAction(for: .discarded(127)), .undoDiscard)
        XCTAssertEqual(AppDelegate.toggleAction(for: .error(.retryable)), .handleError(.retryable))
    }

    func testErrorPresentation_networkUnavailableIsRetryableWithCompactCopy() {
        let presentation = DictationWorkflowCoordinator.errorPresentation(for: .networkUnavailable)

        XCTAssertEqual(presentation.kind, .retryable)
        XCTAssertEqual(presentation.message, AppStrings.Errors.networkUnavailable)
        XCTAssertEqual(presentation.action, .retry)
    }

    func testErrorPresentation_unexpectedErrorStaysDismissOnly() {
        let presentation = DictationWorkflowCoordinator.errorPresentation(for: .other("Network error"))

        XCTAssertEqual(presentation.kind, .other)
        XCTAssertEqual(presentation.message, AppStrings.Errors.unexpectedTranscriptionError)
        XCTAssertEqual(presentation.action, .dismissOnly)

        let unreadable = DictationWorkflowCoordinator.errorPresentation(for: .unreadableAudio)
        XCTAssertEqual(unreadable.kind, .other)
        XCTAssertEqual(unreadable.message, AppStrings.Errors.couldntProcessAudio)

        let decoding = DictationWorkflowCoordinator.errorPresentation(for: .decodingFailed)
        XCTAssertEqual(decoding.kind, .other)
        XCTAssertEqual(decoding.message, AppStrings.Errors.unexpectedTranscriptionError)
    }

    func testEscapeAction_matchesDismissAndCancelStates() {
        XCTAssertEqual(AppDelegate.escapeAction(for: .idle), .ignore)
        XCTAssertEqual(AppDelegate.escapeAction(for: .recording), .cancelActiveWork)
        XCTAssertEqual(AppDelegate.escapeAction(for: .processing), .cancelActiveWork)
        XCTAssertEqual(AppDelegate.escapeAction(for: .pendingPaste), .cancelActiveWork)
        XCTAssertEqual(AppDelegate.escapeAction(for: .notice), .dismissNotice)
        XCTAssertEqual(AppDelegate.escapeAction(for: .discarded(127)), .confirmDiscard)
        XCTAssertEqual(AppDelegate.escapeAction(for: .error(.other)), .dismissError)
    }

    func testLateCallbacksAreIgnoredOutsideProcessingState() {
        XCTAssertFalse(AppDelegate.shouldHandleRecorderStopCallback(for: .idle))
        XCTAssertFalse(AppDelegate.shouldHandleRecorderStopCallback(for: .recording))
        XCTAssertTrue(AppDelegate.shouldHandleRecorderStopCallback(for: .processing))
        XCTAssertFalse(AppDelegate.shouldHandleRecorderStopCallback(for: .notice))

        XCTAssertFalse(AppDelegate.shouldHandleTranscriptionCallback(for: .idle))
        XCTAssertFalse(AppDelegate.shouldHandleTranscriptionCallback(for: .recording))
        XCTAssertTrue(AppDelegate.shouldHandleTranscriptionCallback(for: .processing))
        XCTAssertFalse(AppDelegate.shouldHandleTranscriptionCallback(for: .error(.retryable)))
    }

    func testPasteDisposition_autoPastesAfterClipboardWrite() {
        XCTAssertEqual(
            AppDelegate.pasteDisposition(clipboardWriteSucceeded: true, canAutoPaste: true),
            .autoPaste
        )
        XCTAssertEqual(
            AppDelegate.pasteDisposition(clipboardWriteSucceeded: true, canAutoPaste: false),
            .autoPaste
        )
        XCTAssertEqual(
            AppDelegate.pasteDisposition(clipboardWriteSucceeded: false, canAutoPaste: true),
            .clipboardWriteFailed
        )
    }

    func testInitialPasteDisposition_requiresOnlyClipboardWrite() {
        XCTAssertEqual(
            AppDelegate.initialPasteDisposition(clipboardWriteSucceeded: true),
            .autoPaste
        )
        XCTAssertEqual(
            AppDelegate.initialPasteDisposition(clipboardWriteSucceeded: false),
            .clipboardWriteFailed
        )
    }

    func testExecutionPasteDisposition_dependsOnlyOnPostEventAccess() {
        XCTAssertEqual(
            AppDelegate.executionPasteDisposition(postEventAccessGranted: true),
            .autoPaste
        )
        XCTAssertEqual(
            AppDelegate.executionPasteDisposition(postEventAccessGranted: false),
            .clipboardOnly
        )
    }

    func testShouldPresentPostEventDeniedGuidance_onlyOnce() {
        XCTAssertTrue(AppDelegate.shouldPresentPostEventDeniedGuidance(shownActions: []))
        XCTAssertFalse(
            AppDelegate.shouldPresentPostEventDeniedGuidance(shownActions: [.postEventDenied])
        )
    }

    func testPostEventDeniedHandling_reactivatesOnlyWhenSystemSettingsWasNotOpened() {
        XCTAssertEqual(
            AppDelegate.postEventDeniedHandling(openedSystemSettings: false),
            .init(
                shouldReactivateTargetOnDismiss: true,
                noticeMessage: AppStrings.Panel.copiedToClipboardAutoPasteDenied
            )
        )

        XCTAssertEqual(
            AppDelegate.postEventDeniedHandling(openedSystemSettings: true),
            .init(
                shouldReactivateTargetOnDismiss: false,
                noticeMessage: AppStrings.Panel.copiedToClipboardAutoPasteDenied
            )
        )
    }

    func testDiagnosticsSanitize_redactsAPIKeysTranscriptPreviewsAndPaths() {
        let input = "token=gsk_secretkey text=hello world /Users/test/tmp/file.wav"

        let sanitized = DiagnosticsStore.sanitize(input)

        XCTAssertEqual(sanitized, "token=gsk_[redacted] text=<redacted>")
    }

    func testDiagnosticsSanitizeMetadata_redactsSensitiveValuesButPreservesShape() {
        let metadata = [
            "request_id": "req_123",
            "file": "/private/var/tmp/audio.wav",
            "note": "message=provider says too much"
        ]

        let sanitized = DiagnosticsStore.sanitize(metadata)

        XCTAssertEqual(
            sanitized,
            [
                "request_id": "req_123",
                "file": "<path>",
                "note": "message=<redacted>"
            ]
        )
    }

    func testInstallLocationCategory_classifiesApplicationsAndDerivedDataSeparately() {
        XCTAssertEqual(
            AppDelegate.installLocationCategory(for: URL(fileURLWithPath: "/Applications/GroqDictate.app")),
            "applications"
        )
        XCTAssertEqual(
            AppDelegate.installLocationCategory(
                for: URL(
                    fileURLWithPath: "/Users/test/Library/Developer/Xcode/DerivedData/GroqDictate/Build/Products/Debug/GroqDictate.app"
                )
            ),
            "derived_data"
        )
        XCTAssertEqual(
            AppDelegate.installLocationCategory(for: URL(fileURLWithPath: "/Users/test/Desktop/GroqDictate.app")),
            "other"
        )
    }

    func testLaunchAtLoginRegistrationEligibility_requiresApplicationsInstall() {
        XCTAssertTrue(
            AppDelegate.isEligibleForLaunchAtLoginRegistration(
                bundleURL: URL(fileURLWithPath: "/Applications/GroqDictate.app")
            )
        )
        XCTAssertFalse(
            AppDelegate.isEligibleForLaunchAtLoginRegistration(
                bundleURL: URL(
                    fileURLWithPath: "/Users/test/Library/Developer/Xcode/DerivedData/GroqDictate/Build/Products/Debug/GroqDictate.app"
                )
            )
        )
    }

    func testShouldRepairLaunchAtLoginRegistration_onlyForRegisteredNonApplicationsBuilds() {
        XCTAssertTrue(
            AppDelegate.shouldRepairLaunchAtLoginRegistration(
                bundleURL: URL(
                    fileURLWithPath: "/Users/test/Library/Developer/Xcode/DerivedData/GroqDictate/Build/Products/Debug/GroqDictate.app"
                ),
                isLaunchAtLoginRegistered: true
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldRepairLaunchAtLoginRegistration(
                bundleURL: URL(fileURLWithPath: "/Applications/GroqDictate.app"),
                isLaunchAtLoginRegistered: true
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldRepairLaunchAtLoginRegistration(
                bundleURL: URL(fileURLWithPath: "/Applications/GroqDictate.app"),
                isLaunchAtLoginRegistered: false
            )
        )
    }

    func testPruneExpiredAudioCaptures_removesOnlyExpiredFilesUnderPolicy() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gd-prune-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let oldFile = dir.appendingPathComponent("old-upload-0.flac")
        let recentFile = dir.appendingPathComponent("recent-upload-0.flac")
        try Data([1, 2, 3]).write(to: oldFile)
        try Data([4, 5, 6]).write(to: recentFile)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-20 * 24 * 60 * 60)],
            ofItemAtPath: oldFile.path
        )

        // Forever removes nothing.
        XCTAssertEqual(AudioRecorder.pruneExpiredAudioCaptures(policy: .forever, directory: dir, now: now), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path))

        // 14 days removes oldFile and keeps recentFile.
        XCTAssertEqual(AudioRecorder.pruneExpiredAudioCaptures(policy: .days14, directory: dir, now: now), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentFile.path))
    }

    func testPruneKeepsAudioOfATakeThatWasNeverTranscribed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let old = now.addingTimeInterval(-20 * 24 * 60 * 60)

        let failedTake = UUID()
        let doneTake = UUID()
        let failedAudio = dir.appendingPathComponent("\(failedTake.uuidString)-upload-0.flac")
        let doneAudio = dir.appendingPathComponent("\(doneTake.uuidString)-upload-0.flac")
        let marker = AudioRecorder.pendingMarkerURL(sessionID: failedTake, directory: dir)
        for url in [failedAudio, doneAudio, marker] {
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        XCTAssertEqual(AudioRecorder.pruneExpiredAudioCaptures(policy: .days14, directory: dir, now: now), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: doneAudio.path))

        // Once the take is transcribed or discarded, its audio ages out like any other.
        AudioRecorder.markAudioCapturesResolved(sessionID: failedTake, directory: dir)
        XCTAssertEqual(AudioRecorder.pruneExpiredAudioCaptures(policy: .days14, directory: dir, now: now), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedAudio.path))
    }
}
