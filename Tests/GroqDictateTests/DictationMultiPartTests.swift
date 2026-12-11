import Foundation
import GroqDictateCore
import XCTest
@testable import GroqDictate

final class DictationMultiPartTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gd-multipart-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    @MainActor
    func testMultiPart_transcribesRolledPartsInBackgroundWithPromptContinuityAndStitchesOnStop() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        let part2URL = try makeDummyFile("part-02.wav")

        let calls = RecordedCalls()
        var pastedText: String?
        let pastedExp = expectation(description: "pasted combined transcript")

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                switch url.lastPathComponent {
                case "part-00.wav":
                    return GroqTranscript(text: "First part about grog.", segments: [], duration: 300)
                case "part-01.wav":
                    return GroqTranscript(text: "Second part continues.", segments: [], duration: 300)
                default:
                    return GroqTranscript(text: "Final thirty seconds.", segments: [], duration: 30)
                }
            },
            loadSpellingFixes: { "Groq: grog" },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))

        try await waitUntil { await calls.count() == 1 }
        XCTAssertEqual(coordinator.state, .recording, "background part 0 upload must not leave recording state")

        coordinator.receiveRolledPartForTesting(.init(index: 1, fileURL: part1URL))
        try await waitUntil { await calls.count() == 2 }
        XCTAssertEqual(coordinator.state, .recording)

        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 2, fileURL: part2URL))
        await fulfillment(of: [pastedExp], timeout: 3.0)

        let recorded = await calls.snapshot()
        XCTAssertEqual(recorded.map(\.file), ["part-00.wav", "part-01.wav", "part-02.wav"])
        XCTAssertEqual(recorded[0].prompt, "")
        XCTAssertEqual(recorded[1].prompt, "First part about grog.")
        XCTAssertEqual(recorded[2].prompt, "Second part continues.")
        XCTAssertEqual(pastedText, "First part about Groq. Second part continues. Final thirty seconds.")
    }

    @MainActor
    func testGeminiEngine_sendsEachPartToGeminiWithTheFixesNamesAndFixesItsText() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        let geminiCalls = RecordedCalls()
        var pastedText: String?
        let pastedExp = expectation(description: "pasted")

        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in
                XCTFail("Groq is the fallback only")
                return GroqTranscript(text: "", segments: [], duration: 0)
            },
            transcribeWithGemini: { url, key, vocabulary in
                await geminiCalls.record(file: url.lastPathComponent, prompt: key + " " + vocabulary.joined(separator: ","))
                return url.lastPathComponent == "part-00.wav" ? "About grog and" : "the Mac."
            },
            loadConfig: { Config(apiKey: "gsk_test", micUID: nil, geminiAPIKey: "gemini-key") },
            loadSpellingFixes: { "Groq: grog\nMac" },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        try await waitUntil { await geminiCalls.count() == 1 }
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 1, fileURL: part1URL))
        await fulfillment(of: [pastedExp], timeout: 3.0)

        let recorded = await geminiCalls.snapshot()
        XCTAssertEqual(recorded.map(\.file), ["part-00.wav", "part-01.wav"])
        XCTAssertEqual(recorded.map(\.prompt), ["gemini-key Groq,Mac", "gemini-key Groq,Mac"])
        XCTAssertEqual(pastedText, "About Groq and the Mac.")
    }

    @MainActor
    func testGeminiEngine_aFailedPartFallsBackToGroqWithTheEarlierPartAsPrompt() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        let groqCalls = RecordedCalls()
        var pastedText: String?
        let pastedExp = expectation(description: "pasted")

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await groqCalls.record(file: url.lastPathComponent, prompt: prompt)
                return GroqTranscript(text: "Groq heard this.", segments: [], duration: 30)
            },
            transcribeWithGemini: { url, _, _ in
                guard url.lastPathComponent == "part-00.wav" else { throw GroqError.serverUnavailable }
                return "Gemini heard that."
            },
            loadConfig: { Config(apiKey: "gsk_test", micUID: nil, geminiAPIKey: "gemini-key") },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 1, fileURL: part1URL))
        await fulfillment(of: [pastedExp], timeout: 3.0)

        let recorded = await groqCalls.snapshot()
        XCTAssertEqual(recorded.map(\.file), ["part-01.wav"])
        XCTAssertEqual(recorded.first?.prompt, "Gemini heard that.")
        XCTAssertEqual(pastedText, "Gemini heard that. Groq heard this.")
    }

    @MainActor
    func testMultiPart_retrySkipsAlreadyCompletedPartsAndOnlyReuploadsFailedPart() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")

        let calls = RecordedCalls()
        let failOnce = AtomicFlag(true)
        var pastedText: String?
        let errorExp = expectation(description: "retryable error shown")
        let pastedExp = expectation(description: "combined pasted after retry")

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                if url.lastPathComponent == "part-00.wav" {
                    return GroqTranscript(text: "Part zero done.", segments: [], duration: 300)
                }
                if await failOnce.takeIfTrue() {
                    throw GroqError.timedOut
                }
                return GroqTranscript(text: "Part one recovered.", segments: [], duration: 40)
            },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            },
            onError: { _, action in
                if action == .retry { errorExp.fulfill() }
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        try await waitUntil { await calls.count() == 1 }

        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 1, fileURL: part1URL))
        await fulfillment(of: [errorExp], timeout: 3.0)
        XCTAssertEqual(coordinator.state, .error(.retryable))

        // Retry via toggle() should ONLY upload part-01.wav again, not part-00.wav.
        coordinator.toggle(source: "test_retry")
        await fulfillment(of: [pastedExp], timeout: 3.0)

        let recorded = await calls.snapshot()
        XCTAssertEqual(recorded.map(\.file), ["part-00.wav", "part-01.wav", "part-01.wav"])
        XCTAssertEqual(recorded[2].prompt, "Part zero done.")
        XCTAssertEqual(pastedText, "Part zero done. Part one recovered.")
    }

    @MainActor
    func testMultiPart_silentMiddlePartDoesNotFailSession() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        let part2URL = try makeDummyFile("part-02.wav")

        var pastedText: String?
        let pastedExp = expectation(description: "pasted skipping silent part")

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, _ in
                switch url.lastPathComponent {
                case "part-00.wav": return GroqTranscript(text: "Hello.", segments: [], duration: 300)
                case "part-01.wav": return GroqTranscript(text: "", segments: [], duration: 300)
                default: return GroqTranscript(text: "World.", segments: [], duration: 20)
                }
            },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        coordinator.receiveRolledPartForTesting(.init(index: 1, fileURL: part1URL))
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 2, fileURL: part2URL))

        await fulfillment(of: [pastedExp], timeout: 3.0)
        XCTAssertEqual(pastedText, "Hello. World.")
    }

    @MainActor
    func testMultiPart_allEmptyTranscriptShowsNoSpeechWithNothingToRetry() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        var notice: String?
        var errorShown = false
        let noticeExp = expectation(description: "no speech shown")

        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in GroqTranscript(text: "", segments: [], duration: 10) },
            writeClipboard: { _ in
                XCTFail("nothing to paste")
                return true
            },
            onError: { _, _ in errorShown = true },
            onNotice: { message, _ in
                notice = message
                noticeExp.fulfill()
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 0, fileURL: part0URL))
        await fulfillment(of: [noticeExp], timeout: 3.0)
        XCTAssertEqual(notice, SharedStrings.noSpeech)
        XCTAssertFalse(errorShown, "no speech is an outcome, not an error with Retry")
        XCTAssertEqual(coordinator.state, .notice)
        XCTAssertTrue(coordinator.sessionParts.isEmpty)
    }

    @MainActor
    func testMultiPart_invalidKeyRetainsAudioAndAutoRetriesAfterSettingsSave() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        var currentKey = "gsk_bad"
        var openedSettings = false
        var pastedText: String?
        let errorExp = expectation(description: "invalid key shown")
        let pastedExp = expectation(description: "auto-retried after settings save")

        let coordinator = makeCoordinator(
            transcribeAudio: { _, config, _ in
                guard config.apiKey == "gsk_good" else { throw GroqError.invalidKey }
                return GroqTranscript(text: "Recovered with new key.", segments: [], duration: 12)
            },
            loadConfig: {
                Config(apiKey: currentKey, micUID: nil)
            },
            showSettings: { openedSettings = true },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            },
            onError: { _, action in
                if action == .settings { errorExp.fulfill() }
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 0, fileURL: part0URL))
        await fulfillment(of: [errorExp], timeout: 3.0)
        XCTAssertEqual(coordinator.state, .error(.invalidKey))

        // User clicks Settings pill (or Right ⌘) -> opens Settings, transitions to idle, retains audio.
        coordinator.toggle(source: "panel_button")
        XCTAssertTrue(openedSettings)
        XCTAssertEqual(coordinator.state, .idle)

        // User saves fixed key in Settings.
        currentKey = "gsk_good"
        XCTAssertTrue(coordinator.retryAfterSettingsSaveIfNeeded())
        await fulfillment(of: [pastedExp], timeout: 3.0)
        XCTAssertEqual(pastedText, "Recovered with new key.")
    }

    @MainActor
    func testMultiPart_rateLimitDuringRecordingDoesNotInterruptRecordingAndRetriesOnStop() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        let rateLimitOnce = AtomicFlag(true)
        let calls = RecordedCalls()
        var pastedText: String?
        let pastedExp = expectation(description: "pasted after stop retry")

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                if url.lastPathComponent == "part-00.wav", await rateLimitOnce.takeIfTrue() {
                    throw GroqError.rateLimited(retryAfter: 5)
                }
                return GroqTranscript(
                    text: url.lastPathComponent == "part-00.wav" ? "Part zero." : "Part one.",
                    segments: [],
                    duration: 300
                )
            },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            },
            onError: { message, _ in
                XCTFail("Unexpected error during live recording: \(message)")
            }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        try await waitUntil { await calls.count() == 1 }
        XCTAssertEqual(coordinator.state, .recording)

        // Stop clears live-recording failure and runs both parts cleanly.
        coordinator.finishSimulatedRecordingForTesting(finalPart: .init(index: 1, fileURL: part1URL))
        await fulfillment(of: [pastedExp], timeout: 3.0)
        XCTAssertEqual(pastedText, "Part zero. Part one.")
    }

    @MainActor
    func testCompletedPartTickUpdatesDuringLiveRecording() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        let part1URL = try makeDummyFile("part-01.wav")
        var observedPartCounts: [Int] = []

        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, _ in
                GroqTranscript(text: "Done \(url.lastPathComponent)", segments: [], duration: 300)
            },
            writeClipboard: { _ in true },
            onCompletedParts: { observedPartCounts.append($0) }
        )

        coordinator.beginSimulatedRecordingForTesting()
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        try await waitUntil { observedPartCounts.contains(1) }

        coordinator.receiveRolledPartForTesting(.init(index: 1, fileURL: part1URL))
        try await waitUntil { observedPartCounts.contains(2) }

        XCTAssertEqual(observedPartCounts, [0, 1, 2])
    }

    @MainActor
    func testEscapeOnShortTakeCancelsImmediatelyWithoutUndo() {
        var shownDiscarded: [TimeInterval] = []
        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in GroqTranscript(text: "", segments: [], duration: 0) },
            writeClipboard: { _ in true },
            onDiscarded: { shownDiscarded.append($0) }
        )

        coordinator.beginSimulatedRecordingForTesting(startedAgo: 4.0)
        coordinator.handleEscape(source: "global_escape")

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(shownDiscarded.isEmpty)
    }

    @MainActor
    func testEscapeOnLongTakeOffersUndoAndRightCommandRecoversTranscript() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        var shownDiscarded: [TimeInterval] = []
        var pastedText: String?
        let pastedExp = expectation(description: "recovered after undo")

        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in
                GroqTranscript(text: "Saved from accidental escape.", segments: [], duration: 127)
            },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            },
            onDiscarded: { shownDiscarded.append($0) }
        )

        coordinator.beginSimulatedRecordingForTesting(startedAgo: 127.0)
        coordinator.handleEscape(source: "global_escape")

        if case .discarded(let elapsed) = coordinator.state {
            XCTAssertEqual(elapsed, 127.0, accuracy: 0.5)
        } else {
            XCTFail("Expected .discarded state, got \(coordinator.state)")
        }
        XCTAssertEqual(shownDiscarded.count, 1)

        coordinator.deliverSimulatedDiscardFinalPartForTesting(.init(index: 0, fileURL: part0URL))
        coordinator.toggle(source: "right_command")

        await fulfillment(of: [pastedExp], timeout: 3.0)
        XCTAssertEqual(pastedText, "Saved from accidental escape.")
    }

    @MainActor
    func testSecondEscapeOrExpiryConfirmsDiscardAndClearsSessionParts() throws {
        let part0URL = try makeDummyFile("part-00.wav")
        var scheduledWork: [() -> Void] = []

        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in GroqTranscript(text: "", segments: [], duration: 0) },
            writeClipboard: { _ in true },
            dispatchAfter: { _, work in scheduledWork.append(work) }
        )

        // Second Esc confirms immediately.
        coordinator.beginSimulatedRecordingForTesting(startedAgo: 35.0)
        coordinator.handleEscape(source: "global_escape")
        coordinator.deliverSimulatedDiscardFinalPartForTesting(.init(index: 0, fileURL: part0URL))
        XCTAssertEqual(coordinator.sessionParts.count, 1)

        coordinator.handleEscape(source: "global_escape")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(coordinator.sessionParts.isEmpty)

        // Timer expiry also confirms discard.
        scheduledWork.removeAll()
        coordinator.beginSimulatedRecordingForTesting(startedAgo: 35.0)
        coordinator.handleEscape(source: "global_escape")
        XCTAssertEqual(scheduledWork.count, 1)
        scheduledWork.first?()
        XCTAssertEqual(coordinator.state, .idle)
    }

    // MARK: - Helpers

    private func makeDummyFile(_ name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data("RIFF\0\0\0\0WAVEfmt data".utf8).write(to: url)
        return url
    }

    // MARK: A mic that sends only silence (docs/no-sound.md)

    @MainActor
    func testStopOnATakeWithoutSoundUploadsNothingAndNamesTheMicEvenWithoutAKey() async {
        let calls = RecordedCalls()
        var shown: [(String, WaveformView.NoticeTone)] = []
        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                return GroqTranscript(text: "Thank you.", segments: [], duration: 37)
            },
            loadConfig: { nil },
            writeClipboard: { _ in true },
            onNotice: { shown.append(($0, $1)) }
        )

        coordinator.beginSimulatedRecordingForTesting(startedAgo: 37, hadSound: false)
        coordinator.toggle(source: "right_command")

        XCTAssertEqual(coordinator.state, .error(.noSound))
        let uploads = await calls.count()
        XCTAssertEqual(uploads, 0)
        XCTAssertEqual(shown.count, 1)
        XCTAssertTrue(shown[0].0.hasPrefix("No sound from "), shown[0].0)
        XCTAssertEqual(shown[0].1, .attention, "stays until Esc, with nothing to retry")
        XCTAssertEqual(DictationWorkflowCoordinator.toggleAction(for: coordinator.state), .handleError(.noSound), "Right ⌘ starts a new take")

        coordinator.handleEscape(source: "global_escape")
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testEscapeOnALongTakeWithoutSoundDropsItWithoutUndo() {
        var shownDiscarded: [TimeInterval] = []
        let coordinator = makeCoordinator(
            transcribeAudio: { _, _, _ in GroqTranscript(text: "", segments: [], duration: 0) },
            writeClipboard: { _ in true },
            onDiscarded: { shownDiscarded.append($0) }
        )

        coordinator.beginSimulatedRecordingForTesting(startedAgo: 19, hadSound: false)
        coordinator.handleEscape(source: "global_escape")

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(shownDiscarded.isEmpty, "nothing was heard, so there is nothing to undo")
    }

    @MainActor
    func testATakeWhoseOnlyPartHadNoSoundEndsAsNoSoundNotNoSpeech() async {
        let calls = RecordedCalls()
        var errors: [String] = []
        var notices: [String] = []
        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                return GroqTranscript(text: "", segments: [], duration: 0)
            },
            writeClipboard: { _ in true },
            onError: { message, _ in errors.append(message) },
            onNotice: { message, _ in notices.append(message) }
        )

        // The recorder hands over no part when the final one had no sound.
        coordinator.beginSimulatedRecordingForTesting(hadSound: false)
        coordinator.finishSimulatedRecordingForTesting(finalPart: nil)

        XCTAssertEqual(coordinator.state, .error(.noSound))
        let uploads = await calls.count()
        XCTAssertEqual(uploads, 0)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].hasPrefix("No sound from "), "not No speech detected")
    }

    @MainActor
    func testASilentFinalPartAfterSpeechStillPastesTheSpeech() async throws {
        let part0URL = try makeDummyFile("part-00.wav")
        var pastedText: String?
        let pastedExp = expectation(description: "first part pasted")
        let calls = RecordedCalls()
        let coordinator = makeCoordinator(
            transcribeAudio: { url, _, prompt in
                await calls.record(file: url.lastPathComponent, prompt: prompt)
                return GroqTranscript(text: "Five minutes of speech.", segments: [], duration: 300)
            },
            writeClipboard: { text in
                pastedText = text
                pastedExp.fulfill()
                return true
            }
        )

        coordinator.beginSimulatedRecordingForTesting(startedAgo: 302)
        coordinator.receiveRolledPartForTesting(.init(index: 0, fileURL: part0URL))
        coordinator.finishSimulatedRecordingForTesting(finalPart: nil)
        await fulfillment(of: [pastedExp], timeout: 3.0)

        XCTAssertEqual(pastedText, "Five minutes of speech.")
        let recorded = await calls.snapshot()
        XCTAssertEqual(recorded.map(\.file), ["part-00.wav"], "the silent final part is never uploaded")
    }

    func testTheRecorderFindsSoundAndTheLongestGapAcrossBuffers() {
        func buffer(_ samples: [Int16]) -> AudioRecorder.BufferDiagnostics {
            var diagnostics = AudioRecorder.BufferDiagnostics()
            samples.forEach { diagnostics.observe($0) }
            return diagnostics
        }
        let zeros = [Int16](repeating: 0, count: 2048)
        var take = AudioRecorder.RecordingDiagnostics()

        take.merge(buffer(zeros))
        XCTAssertNil(take.firstNonzeroSample)
        XCTAssertFalse(take.partHadSound)
        XCTAssertEqual(take.zerosSinceSound, 0, "zeros before the first sound are a waking mic, not a gap")

        take.merge(buffer([Int16](repeating: 0, count: 100) + [5, 0, 0, 0, 7] + [Int16](repeating: 0, count: 1943)))
        XCTAssertEqual(take.firstNonzeroSample, 2148)
        XCTAssertTrue(take.partHadSound)
        XCTAssertEqual(take.longestZeroGap, 3)
        XCTAssertEqual(take.zerosSinceSound, 1943)

        take.merge(buffer(zeros))
        take.merge(buffer(zeros))
        take.merge(buffer([Int16](repeating: 0, count: 10) + [1] + [Int16](repeating: 0, count: 2037)))
        XCTAssertEqual(take.longestZeroGap, 1943 + 2048 * 2 + 10, "a gap spanning buffers is one gap")
        XCTAssertEqual(take.zerosSinceSound, 2037)
        XCTAssertEqual(take.samples, 2048 * 5)
    }

    private func makeCoordinator(
        transcribeAudio: @escaping DictationWorkflowCoordinator.TranscribeAudio,
        transcribeWithGemini: @escaping DictationWorkflowCoordinator.TranscribeWithGemini = { _, _, _ in
            XCTFail("Gemini is used only when it is the chosen engine")
            return ""
        },
        loadConfig: @escaping () -> Config? = {
            Config(apiKey: "gsk_test", micUID: nil)
        },
        loadSpellingFixes: @escaping () -> String = { "" },
        showSettings: @escaping () -> Void = {},
        writeClipboard: @escaping (String) -> Bool,
        onError: @escaping (String, WaveformView.ErrorAction) -> Void = { _, _ in },
        onNotice: @escaping (String, WaveformView.NoticeTone) -> Void = { _, _ in },
        onDiscarded: @escaping (TimeInterval) -> Void = { _ in },
        onCompletedParts: @escaping (Int) -> Void = { _ in },
        dispatchAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { _, _ in }
    ) -> DictationWorkflowCoordinator {
        DictationWorkflowCoordinator(
            recorder: AudioRecorder(),
            focusTracker: FocusTracker(),
            transcribeAudio: transcribeAudio,
            transcribeWithGemini: transcribeWithGemini,
            loadConfig: loadConfig,
            loadSpellingFixes: loadSpellingFixes,
            writeClipboard: writeClipboard,
            postPasteShortcut: {},
            openMicrophoneSettings: {},
            showSettings: showSettings,
            ui: .init(
                dismissPanel: {},
                orderFrontPanel: {},
                showError: onError,
                showNotice: onNotice,
                showDiscarded: onDiscarded,
                showProcessing: {},
                showRecording: { _ in },
                updateCompletedParts: onCompletedParts
            ),
            dispatchAfter: dispatchAfter
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Timed out waiting for condition")
    }
}

private actor RecordedCalls {
    struct Entry {
        let file: String
        let prompt: String
    }

    private var entries: [Entry] = []

    func record(file: String, prompt: String) {
        entries.append(Entry(file: file, prompt: prompt))
    }

    func count() -> Int { entries.count }
    func snapshot() -> [Entry] { entries }
}

private actor AtomicFlag {
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    func takeIfTrue() -> Bool {
        guard value else { return false }
        value = false
        return true
    }
}
