import Foundation
import XCTest
@testable import GroqDictateCore

final class GroqClientTests: XCTestCase {
    func testUploadMetadata_mapsExtensionToFilenameAndMIME() {
        let wav = GroqClient.uploadMetadata(for: URL(fileURLWithPath: "/tmp/clip.wav"))
        XCTAssertEqual(wav.filename, "audio.wav")
        XCTAssertEqual(wav.mimeType, "audio/wav")

        let flac = GroqClient.uploadMetadata(for: URL(fileURLWithPath: "/tmp/clip.FLAC"))
        XCTAssertEqual(flac.filename, "audio.flac")
        XCTAssertEqual(flac.mimeType, "audio/flac")

        let m4a = GroqClient.uploadMetadata(for: URL(fileURLWithPath: "/tmp/clip.m4a"))
        XCTAssertEqual(m4a.filename, "audio.m4a")
        XCTAssertEqual(m4a.mimeType, "audio/mp4")
    }

    func testMakeMultipartBody_usesEnglishVerboseJSONAndOptionalPrompt() {
        let body = GroqClient.makeMultipartBody(
            fileData: Data("RIFF".utf8),
            filename: "audio.wav",
            mimeType: "audio/wav",
            prompt: "previous words",
            boundary: "test-boundary"
        )
        let text = String(decoding: body, as: UTF8.self)

        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\nwhisper-large-v3"))
        XCTAssertTrue(text.contains("name=\"language\"\r\n\r\nen"))
        XCTAssertTrue(text.contains("name=\"response_format\"\r\n\r\nverbose_json"))
        XCTAssertTrue(text.contains("name=\"temperature\"\r\n\r\n0"))
        XCTAssertTrue(text.contains("name=\"prompt\"\r\n\r\nprevious words"))
        XCTAssertEqual(text.components(separatedBy: "name=\"prompt\"").count - 1, 1)
        XCTAssertTrue(text.contains("name=\"file\"; filename=\"audio.wav\""))
        XCTAssertTrue(text.contains("Content-Type: audio/wav"))

        let withoutPrompt = GroqClient.makeMultipartBody(
            fileData: Data("fLaC".utf8),
            filename: "audio.flac",
            mimeType: "audio/flac",
            boundary: "test-boundary"
        )
        let textNoPrompt = String(decoding: withoutPrompt, as: UTF8.self)
        XCTAssertFalse(textNoPrompt.contains("name=\"prompt\""))
        XCTAssertTrue(textNoPrompt.contains("name=\"file\"; filename=\"audio.flac\""))
        XCTAssertTrue(textNoPrompt.contains("Content-Type: audio/flac"))
    }

    func testExtractTranscript_prefersTopLevelTextAndFallsBackToSegments() throws {
        let withText = Data("""
        {
          "text": "first words after a pause should stay",
          "duration": 11.2,
          "segments": [
            {"start": 0.0, "end": 1.0, "text": " first words"},
            {"start": 10.5, "end": 11.0, "text": " after a pause should stay"}
          ]
        }
        """.utf8)
        let parsed = try GroqClient.extractTranscript(from: withText)
        XCTAssertEqual(parsed.text, "first words after a pause should stay")
        XCTAssertEqual(parsed.duration, 11.2, accuracy: 0.001)
        XCTAssertEqual(parsed.segments.count, 2)

        let segmentsOnly = Data("""
        {
          "segments": [
            {"start": 0.0, "end": 1.0, "text": " first words"},
            {"start": 10.5, "end": 11.0, "text": " after a pause should stay"}
          ]
        }
        """.utf8)
        let fallback = try GroqClient.extractTranscript(from: segmentsOnly)
        XCTAssertEqual(fallback.text, "first words after a pause should stay")

        let emptyText = Data("{\"text\": \"   \", \"segments\": []}".utf8)
        XCTAssertEqual(try GroqClient.extractTranscript(from: emptyText).text, "")
    }

    func testExtractTranscript_throwsDecodingFailedWithNoRetryOnInvalidJSON() {
        XCTAssertThrowsError(try GroqClient.extractTranscript(from: Data("not-json".utf8))) { error in
            XCTAssertEqual(error as? GroqError, .decodingFailed)
            XCTAssertEqual(GroqError.decodingFailed.presentation.remedy, .nothing)
        }
    }

    func testMapHTTPError_knownStatusMappings() {
        XCTAssertEqual(GroqClient.mapHTTPError(status: 401, response: makeResponse(status: 401), body: Data()), .invalidKey)
        XCTAssertEqual(GroqClient.mapHTTPError(status: 404, response: makeResponse(status: 404), body: Data()), .notFound)
        XCTAssertEqual(GroqClient.mapHTTPError(status: 413, response: makeResponse(status: 413), body: Data()), .fileTooLarge)
        XCTAssertEqual(GroqClient.mapHTTPError(status: 498, response: makeResponse(status: 498), body: Data()), .capacityExceeded)
        XCTAssertEqual(GroqClient.mapHTTPError(status: 500, response: makeResponse(status: 500), body: Data()), .serverUnavailable)
        XCTAssertEqual(GroqClient.mapHTTPError(status: 503, response: makeResponse(status: 503), body: Data()), .serverUnavailable)
    }

    func testMapHTTPError_invalidMediaFileBecomesUnreadableAudio() {
        let body = Data("{\"error\":{\"code\":\"invalid_media_file\",\"message\":\"Could not decode audio\"}}".utf8)
        let result = GroqClient.mapHTTPError(status: 400, response: makeResponse(status: 400), body: body)
        XCTAssertEqual(result, .unreadableAudio)
        XCTAssertEqual(result.presentation, ErrorPresentation(message: "Couldn't read the audio", remedy: .nothing))
    }

    func testMapHTTPError_forbiddenRestrictedBecomesAccountRestricted() {
        let body = Data("{\"error\":{\"message\":\"Organization restricted for this model\"}}".utf8)
        let result = GroqClient.mapHTTPError(status: 403, response: makeResponse(status: 403), body: body)
        XCTAssertEqual(result, .accountRestricted)
    }

    func testMapHTTPError_rateLimitedUsesRetryAfterHeader() {
        let explicit = GroqClient.mapHTTPError(
            status: 429,
            response: makeResponse(status: 429, headers: ["Retry-After": "42"]),
            body: Data()
        )
        let missing = GroqClient.mapHTTPError(status: 429, response: makeResponse(status: 429), body: Data())

        XCTAssertEqual(explicit, .rateLimited(retryAfter: 42))
        XCTAssertEqual(missing, .rateLimited(retryAfter: nil))
    }

    func testMapHTTPError_defaultUsesMessageThenStatusCode() {
        let body = Data("{\"error\":{\"message\":\"Custom API error\"}}".utf8)
        XCTAssertEqual(
            GroqClient.mapHTTPError(status: 418, response: makeResponse(status: 418), body: body),
            .other("Custom API error")
        )
        XCTAssertEqual(
            GroqClient.mapHTTPError(status: 418, response: makeResponse(status: 418), body: Data()),
            .other("HTTP 418")
        )
    }

    func testRetryDelay_respectsRetryAfterAndPolicyBoundaries() {
        guard let retryAfter = GroqClient.retryDelay(after: .rateLimited(retryAfter: 1.5), attempt: 1, policy: .macOS) else {
            return XCTFail("Expected retry delay for 1.5s Retry-After")
        }
        XCTAssertEqual(retryAfter, 1.5, accuracy: 0.001)
        XCTAssertNil(GroqClient.retryDelay(after: .rateLimited(retryAfter: 25), attempt: 1, policy: .macOS))
        XCTAssertNotNil(GroqClient.retryDelay(after: .serverUnavailable, attempt: 1, policy: .macOS))
        XCTAssertNil(GroqClient.retryDelay(after: .badRequest("bad"), attempt: 1, policy: .macOS))
        XCTAssertNil(GroqClient.retryDelay(after: .decodingFailed, attempt: 1, policy: .iOS))
        XCTAssertNil(GroqClient.retryDelay(after: .serverUnavailable, attempt: 3, policy: .macOS))
    }

    func testShouldRetryTransportError_respectsMacOSAndIOSPolicies() {
        XCTAssertTrue(GroqClient.shouldRetryTransportError(URLError(.timedOut), policy: .macOS))
        XCTAssertTrue(GroqClient.shouldRetryTransportError(URLError(.networkConnectionLost), policy: .macOS))
        XCTAssertTrue(GroqClient.shouldRetryTransportError(URLError(.secureConnectionFailed), policy: .macOS))
        XCTAssertFalse(GroqClient.shouldRetryTransportError(URLError(.notConnectedToInternet), policy: .macOS))

        XCTAssertTrue(GroqClient.shouldRetryTransportError(URLError(.notConnectedToInternet), policy: .iOS))
        XCTAssertFalse(GroqClient.shouldRetryTransportError(URLError(.cancelled), policy: .iOS))
    }

    func testMapTransportError_distinguishesTimeoutFromOffline() {
        XCTAssertEqual(GroqClient.mapTransportError(URLError(.notConnectedToInternet)), .networkUnavailable)
        XCTAssertEqual(GroqClient.mapTransportError(URLError(.dnsLookupFailed)), .networkUnavailable)
        XCTAssertEqual(GroqClient.mapTransportError(URLError(.timedOut)), .timedOut)
    }

    func testParseAPIErrorMessage_extractsSanitizesAndTruncates() throws {
        let payload = try JSONSerialization.data(
            withJSONObject: ["error": ["message": "  Too\n many\t spaces   here  "]]
        )
        XCTAssertEqual(GroqClient.parseAPIErrorMessage(from: payload), "Too many spaces here")

        let raw = Data("   raw\nmessage\twith    spacing   ".utf8)
        XCTAssertEqual(GroqClient.parseAPIErrorMessage(from: raw), "raw message with spacing")

        let long = String(repeating: "a", count: 120)
        XCTAssertEqual(GroqClient.parseAPIErrorMessage(from: Data(long.utf8)), String(repeating: "a", count: 80))

        XCTAssertNil(GroqClient.parseAPIErrorMessage(from: Data()))
        XCTAssertNil(GroqClient.parseAPIErrorMessage(from: Data([0xFF, 0xFE, 0xFD])))
    }

    func testPolicies_preservePlatformTimeoutsAndSessionModes() {
        XCTAssertEqual(GroqClient.Policy.macOS.requestTimeout, 20, accuracy: 0.001)
        XCTAssertEqual(GroqClient.Policy.macOS.resourceTimeout, 45, accuracy: 0.001)
        XCTAssertEqual(GroqClient.Policy.macOS.sessionMode, .ephemeralPerAttempt)

        XCTAssertEqual(GroqClient.Policy.iOS.requestTimeout, 45, accuracy: 0.001)
        XCTAssertEqual(GroqClient.Policy.iOS.resourceTimeout, 45, accuracy: 0.001)
        XCTAssertEqual(GroqClient.Policy.iOS.sessionMode, .sharedWithFlushOnTransportError)
    }

    func testTranscriptionPrompt_keepsWholeWordsFromEndOfLongText() {
        XCTAssertEqual(TranscriptionPrompt.make(previousText: nil), "")
        XCTAssertEqual(TranscriptionPrompt.make(previousText: "  hello world  "), "hello world")

        let words = (1...200).map { "word\($0)" }.joined(separator: " ")
        let prompt = TranscriptionPrompt.make(previousText: words)
        XCTAssertLessThanOrEqual(prompt.count, TranscriptionPrompt.previousTextCharacters)
        XCTAssertTrue(prompt.hasSuffix("word200"))
        XCTAssertTrue(prompt.hasPrefix("word"))
    }

    func testDurationFormatting() {
        XCTAssertEqual(DurationFormatting.format(0), "0:00")
        XCTAssertEqual(DurationFormatting.format(5), "0:05")
        XCTAssertEqual(DurationFormatting.format(65), "1:05")
        XCTAssertEqual(DurationFormatting.format(3661), "1:01:01")
    }

    private func makeResponse(status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        guard let response = HTTPURLResponse(
            url: GroqClient.endpoint,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            fatalError("Failed to create HTTPURLResponse")
        }
        return response
    }
}
