import AVFoundation
import Foundation
import XCTest
@testable import GroqDictateCore

final class GeminiTests: XCTestCase {
    func testRequestBodyIsUnstoredBatchTranscriptionWithVocabulary() throws {
        let body = try GeminiClient.requestBody(audio: Data([1, 2, 3]), mimeType: "audio/m4a", vocabulary: ["XcodeGen", "GroqDictate"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])

        XCTAssertEqual(json["model"] as? String, "gemini-transcribe-1")
        XCTAssertEqual(json["store"] as? Bool, false)
        let input = try XCTUnwrap((json["input"] as? [[String: Any]])?.first)
        XCTAssertEqual(input["type"] as? String, "audio")
        XCTAssertEqual(input["data"] as? String, "AQID")
        XCTAssertEqual(input["mime_type"] as? String, "audio/m4a")
        let config = try XCTUnwrap((json["generation_config"] as? [String: Any])?["transcription_config"] as? [String: Any])
        XCTAssertEqual(config["language_codes"] as? [String], ["en"])
        XCTAssertEqual(config["custom_vocabulary"] as? [String], ["XcodeGen", "GroqDictate"])
    }

    func testRequestBodyLeavesOutAnEmptyVocabulary() throws {
        let body = try GeminiClient.requestBody(audio: Data(), mimeType: "audio/m4a", vocabulary: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let config = try XCTUnwrap((json["generation_config"] as? [String: Any])?["transcription_config"] as? [String: Any])
        XCTAssertNil(config["custom_vocabulary"])
    }

    func testAnswerTextIsEveryContentItemJoined() throws {
        let answer = Data("""
        {"status": "completed", "steps": [{"type": "model_output", "content": [{"type": "text", "text": "Hello, "}, {"type": "text", "text": "XcodeGen.\\n"}]}]}
        """.utf8)
        XCTAssertEqual(try GeminiClient.extractText(from: answer), "Hello, XcodeGen.")
        XCTAssertEqual(try GeminiClient.extractText(from: Data(#"{"steps": []}"#.utf8)), "")
        XCTAssertThrowsError(try GeminiClient.extractText(from: Data(#"{"status": "failed", "steps": []}"#.utf8)))
        XCTAssertThrowsError(try GeminiClient.extractText(from: Data(#"{"status": "completed"}"#.utf8)))
        XCTAssertThrowsError(try GeminiClient.extractText(from: Data("<html>".utf8)))
    }

    func testGuardSendsTextOverSilenceAndSkippedSpeechToGroq() {
        // Voiced seconds as the app's SpeechCheck measured the bench parts.
        XCTAssertEqual(GeminiOutcome.judging(words: 7, voicedSeconds: 0), .tooDense, "a sentence over no voice")
        XCTAssertEqual(GeminiOutcome.judging(words: 10, voicedSeconds: 1.28), .tooDense)
        XCTAssertEqual(GeminiOutcome.judging(words: 0, voicedSeconds: 0), .kept)
        XCTAssertEqual(GeminiOutcome.judging(words: 0, voicedSeconds: 0.99), .kept)
        // His slowest and fastest replies.
        XCTAssertEqual(GeminiOutcome.judging(words: 1, voicedSeconds: 1.28), .kept)
        XCTAssertEqual(GeminiOutcome.judging(words: 3, voicedSeconds: 3.07), .kept)
        XCTAssertEqual(GeminiOutcome.judging(words: 14, voicedSeconds: 3.33), .kept)
        XCTAssertEqual(GeminiOutcome.judging(words: 15, voicedSeconds: 11.52), .kept)
        XCTAssertEqual(GeminiOutcome.judging(words: 0, voicedSeconds: 1.28), .tooSparse, "an empty answer over voice")
        XCTAssertEqual(GeminiOutcome.judging(words: 2, voicedSeconds: 30), .tooSparse)
    }

    func testVocabularyIsEveryNameInTheFixesIncludingNamesAlone() {
        let fixes = SpellingFixes("""
        XcodeGen: x code gen, xcode jen
        Mac
        Groq: grog
        : orphan
        XcodeGen: code gin
        """)
        XCTAssertEqual(fixes.names, ["XcodeGen", "Mac", "Groq"])
        XCTAssertEqual(fixes.apply(to: "mac on grog, mark"), "mac on Groq, mark")
    }

    func testGeminiTextIsKeptWhenItFitsTheVoice() async throws {
        let audio = try Self.silentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audio) }
        let groqCalls = Counter()
        let reports = Reports()

        let (transcript, text) = try await PartTranscription.run(
            audio,
            gemini: { _ in "" },
            transcribe: { _, _ in groqCalls.add(); return GroqTranscript(text: "Thank you.", segments: [], duration: 3) },
            onGemini: { reports.add($0) }
        )

        XCTAssertEqual(text, "")
        XCTAssertEqual(transcript.text, "")
        XCTAssertEqual(groqCalls.count, 0)
        XCTAssertEqual(reports.all.map(\.outcome), [.kept])
        XCTAssertEqual(reports.all.first?.voicedSeconds, 0)
    }

    func testPunctuationAloneOverSilenceIsKeptAsNoWords() async throws {
        let audio = try Self.silentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audio) }
        let reports = Reports()
        _ = try await PartTranscription.run(
            audio,
            gemini: { _ in "..." },
            transcribe: { _, _ in GroqTranscript(text: "", segments: [], duration: 3) },
            onGemini: { reports.add($0) }
        )
        XCTAssertEqual(reports.all.map(\.outcome), [.kept])
        XCTAssertEqual(reports.all.first?.words, 0)
    }

    func testWordsOverSilenceGoToGroqInstead() async throws {
        let audio = try Self.silentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audio) }
        let reports = Reports()

        let (_, text) = try await PartTranscription.run(
            audio,
            gemini: { _ in "One two three four five six seven." },
            transcribe: { _, _ in GroqTranscript(text: "", segments: [], duration: 3) },
            onGemini: { reports.add($0) }
        )

        XCTAssertEqual(text, "")
        XCTAssertEqual(reports.all.map(\.outcome), [.tooDense])
        XCTAssertEqual(reports.all.first?.words, 7)
    }

    func testAGeminiFailureGoesToGroq() async throws {
        let audio = try Self.silentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audio) }
        let reports = Reports()
        let prompts = Prompts()

        let (transcript, _) = try await PartTranscription.run(
            audio,
            prompt: "earlier words",
            gemini: { _ in throw GroqError.serverUnavailable },
            transcribe: { _, prompt in
                prompts.add(prompt)
                return GroqTranscript(text: "Groq's words.", segments: [TranscriptSegment(start: 0, end: 3, text: "Groq's words.")], duration: 3)
            },
            onGemini: { reports.add($0) }
        )

        XCTAssertEqual(transcript.text, "Groq's words.")
        XCTAssertEqual(prompts.all, ["earlier words"])
        XCTAssertEqual(reports.all.map(\.outcome), [.failed(.serverUnavailable)])
        XCTAssertEqual(reports.all.first?.outcome.diagnosticCode, "failed:server_error")
    }

    func testCancellingDuringGeminiDoesNotFallBackToGroq() async throws {
        let audio = try Self.silentAudio(seconds: 1)
        defer { try? FileManager.default.removeItem(at: audio) }
        let groqCalls = Counter()

        let task = Task {
            try await PartTranscription.run(
                audio,
                gemini: { _ in try await Task.sleep(for: .seconds(10)); return "late" },
                transcribe: { _, _ in groqCalls.add(); return GroqTranscript(text: "", segments: [], duration: 1) }
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(groqCalls.count, 0)
    }

    private static func silentAudio(seconds: Double) throws -> URL {
        let sampleRate = 16_000.0
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-\(UUID().uuidString).wav")
        let writer = try AVAudioFile(
            forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try writer.write(from: buffer)
        return url
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [GeminiReport] = []
    func add(_ report: GeminiReport) { lock.withLock { values.append(report) } }
    var all: [GeminiReport] { lock.withLock { values } }
}

private final class Prompts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ prompt: String) { lock.withLock { values.append(prompt) } }
    var all: [String] { lock.withLock { values } }
}

final class SavedKeyTests: XCTestCase {
    func testSavedKeyShowsOnlyItsEnds() {
        XCTAssertEqual(SavedKey.masked("gsk_abcdefghijklmnop1234"), "gsk_…1234")
        XCTAssertEqual(SavedKey.masked(" short "), "••••")
    }
}
