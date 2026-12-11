import Foundation

/// Gemini Transcribe (batch) for one recording (`docs/gemini.md`). One attempt:
/// the caller falls back to Groq on any failure, so retries here would only
/// make the wait longer.
public struct GeminiClient: Sendable {
    public static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!
    public static let model = "gemini-transcribe-1"

    public let requestTimeout: TimeInterval
    public let resourceTimeout: TimeInterval

    public init(requestTimeout: TimeInterval = 20, resourceTimeout: TimeInterval = 45) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
    }

    /// The recording's text. Empty when Gemini heard no speech.
    public func transcribe(fileURL: URL, apiKey: String, vocabulary: [String]) async throws -> String {
        try Task.checkCancellation()
        let uploadURL = try await UploadAudio.prepared(fileURL)
        defer { if uploadURL != fileURL { try? FileManager.default.removeItem(at: uploadURL) } }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try Self.requestBody(
            audio: Data(contentsOf: uploadURL, options: .mappedIfSafe),
            mimeType: Self.mimeType(for: uploadURL),
            vocabulary: vocabulary
        )

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: body)
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let urlError as URLError {
            throw GroqClient.mapTransportError(urlError)
        }
        guard let http = response as? HTTPURLResponse else { throw GroqError.networkUnavailable }
        guard http.statusCode == 200 else {
            throw GroqClient.mapHTTPError(status: http.statusCode, response: http, body: data)
        }
        return try Self.extractText(from: data)
    }

    // MARK: - Pure helpers (tested directly in GroqDictateCoreTests)

    public static func requestBody(audio: Data, mimeType: String, vocabulary: [String]) throws -> Data {
        var transcription: [String: Any] = ["language_codes": ["en"]]
        if !vocabulary.isEmpty { transcription["custom_vocabulary"] = vocabulary }
        let body: [String: Any] = [
            "model": model,
            // Interactions are kept in the account's history unless this is false.
            "store": false,
            "input": [["type": "audio", "data": audio.base64EncodedString(), "mime_type": mimeType]],
            "generation_config": ["transcription_config": transcription],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    public static func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "m4a", "mp4": return "audio/m4a"
        case "flac": return "audio/flac"
        default: return "audio/wav"
        }
    }

    /// The text of every content item in the answer's steps, joined as sent.
    public static func extractText(from data: Data) throws -> String {
        struct Response: Decodable {
            struct Step: Decodable {
                struct Content: Decodable { let text: String? }
                let content: [Content]?
            }
            let status: String?
            let steps: [Step]?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.status != "failed",
              let steps = response.steps
        else {
            throw GroqError.decodingFailed
        }
        return steps
            .flatMap { $0.content ?? [] }
            .compactMap(\.text)
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
