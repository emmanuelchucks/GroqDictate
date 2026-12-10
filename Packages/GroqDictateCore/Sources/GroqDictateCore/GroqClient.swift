import Foundation

public struct GroqClient: Sendable {
    public enum SessionMode: Equatable, Sendable {
        /// Fresh ephemeral session per attempt — avoids stale pooled sockets after Mac sleep.
        case ephemeralPerAttempt
        /// Reuses one shared session across segments/retries and flushes on transport error.
        case sharedWithFlushOnTransportError
    }

    public struct Policy: Equatable, Sendable {
        public let requestTimeout: TimeInterval
        public let resourceTimeout: TimeInterval
        public let maxBytes: Int
        public let maxAttempts: Int
        public let maxRateLimitWait: TimeInterval
        public let sessionMode: SessionMode

        public init(
            requestTimeout: TimeInterval,
            resourceTimeout: TimeInterval,
            maxBytes: Int,
            maxAttempts: Int = 3,
            maxRateLimitWait: TimeInterval = 20,
            sessionMode: SessionMode
        ) {
            self.requestTimeout = requestTimeout
            self.resourceTimeout = resourceTimeout
            self.maxBytes = maxBytes
            self.maxAttempts = maxAttempts
            self.maxRateLimitWait = maxRateLimitWait
            self.sessionMode = sessionMode
        }

        public static let macOS = Policy(
            requestTimeout: 20,
            resourceTimeout: 45,
            maxBytes: 25 * 1024 * 1024,
            maxAttempts: 3,
            maxRateLimitWait: 20,
            sessionMode: .ephemeralPerAttempt
        )

        public static let iOS = Policy(
            requestTimeout: 45,
            resourceTimeout: 45,
            maxBytes: 24 * 1024 * 1024,
            maxAttempts: 3,
            maxRateLimitWait: 20,
            sessionMode: .sharedWithFlushOnTransportError
        )
    }

    public enum Event: Sendable {
        case attemptStarted(requestID: UUID, attempt: Int)
        case responseReceived(requestID: UUID, attempt: Int, elapsedSeconds: Double, statusCode: Int?, groqRequestID: String?)
        case attemptSucceeded(requestID: UUID, attempt: Int, elapsedSeconds: Double)
        case attemptFailed(requestID: UUID, attempt: Int, elapsedSeconds: Double, error: GroqError, urlErrorCode: Int?)
        case retryScheduled(requestID: UUID, attempt: Int, delaySeconds: Double)
    }

    public typealias EventHandler = @Sendable (Event) -> Void
    public typealias TaskDelegateFactory = @Sendable (UUID, Int) -> URLSessionTaskDelegate?

    public static let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    /// Large v3 everywhere: on real dictations Turbo changed about one word in
    /// ten, mostly wrongly, and answered no faster, since the upload dominates.
    public static let model = "whisper-large-v3"
    public static let warmupURL = URL(string: "https://api.groq.com")!

    public let policy: Policy
    private let sharedSession: URLSession?

    public init(policy: Policy) {
        self.policy = policy
        if policy.sessionMode == .sharedWithFlushOnTransportError {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = policy.requestTimeout
            config.timeoutIntervalForResource = policy.resourceTimeout
            self.sharedSession = URLSession(configuration: config)
        } else {
            self.sharedSession = nil
        }
    }

    /// Best-effort TLS/DNS warm-up on macOS startup.
    public static func warmConnection() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        var request = URLRequest(url: warmupURL)
        request.httpMethod = "HEAD"
        let task = session.dataTask(with: request) { _, _, _ in
            session.finishTasksAndInvalidate()
        }
        task.resume()
    }

    /// Uploads an audio file to Groq Whisper and returns the parsed transcript.
    /// Empty text is returned as a valid `GroqTranscript(text: "", ...)` so iOS
    /// silent parts complete cleanly while macOS can map empty text to "No speech".
    public func transcribe(
        fileURL: URL,
        apiKey: String,
        prompt: String = "",
        onEvent: EventHandler? = nil,
        makeTaskDelegate: TaskDelegateFactory? = nil
    ) async throws -> GroqTranscript {
        try Task.checkCancellation()
        let uploadURL = try await Self.uploadableFile(for: fileURL)
        defer { if uploadURL != fileURL { try? FileManager.default.removeItem(at: uploadURL) } }

        let size = (try? uploadURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= policy.maxBytes else { throw GroqError.fileTooLarge }

        let requestID = UUID()
        var lastError: GroqError = .networkUnavailable

        for attempt in 1...max(1, policy.maxAttempts) {
            try Task.checkCancellation()
            let started = ProcessInfo.processInfo.systemUptime
            onEvent?(.attemptStarted(requestID: requestID, attempt: attempt))

            do {
                let transcript = try await performAttempt(
                    fileURL: uploadURL,
                    apiKey: apiKey,
                    prompt: prompt,
                    requestID: requestID,
                    attempt: attempt,
                    onEvent: onEvent,
                    makeTaskDelegate: makeTaskDelegate
                )
                onEvent?(.attemptSucceeded(
                    requestID: requestID,
                    attempt: attempt,
                    elapsedSeconds: ProcessInfo.processInfo.systemUptime - started
                ))
                return transcript
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch let error as GroqError {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                onEvent?(.attemptFailed(
                    requestID: requestID,
                    attempt: attempt,
                    elapsedSeconds: elapsed,
                    error: error,
                    urlErrorCode: nil
                ))
                lastError = error
                guard attempt < policy.maxAttempts,
                      let delay = Self.retryDelay(after: error, attempt: attempt, policy: policy)
                else {
                    throw error
                }
                onEvent?(.retryScheduled(requestID: requestID, attempt: attempt, delaySeconds: delay))
                try await Task.sleep(for: .seconds(delay))
            } catch {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let urlError = error as? URLError
                let mapped = Self.mapTransportError(urlError)
                onEvent?(.attemptFailed(
                    requestID: requestID,
                    attempt: attempt,
                    elapsedSeconds: elapsed,
                    error: mapped,
                    urlErrorCode: urlError?.code.rawValue
                ))
                lastError = mapped
                guard attempt < policy.maxAttempts,
                      Self.shouldRetryTransportError(urlError, policy: policy)
                else {
                    throw mapped
                }
                if let sharedSession {
                    await sharedSession.flush()
                }
                let delay = Self.backoff(attempt: attempt)
                onEvent?(.retryScheduled(requestID: requestID, attempt: attempt, delaySeconds: delay))
                try await Task.sleep(for: .seconds(delay))
            }
        }

        throw lastError
    }

    private func performAttempt(
        fileURL: URL,
        apiKey: String,
        prompt: String,
        requestID: UUID,
        attempt: Int,
        onEvent: EventHandler?,
        makeTaskDelegate: TaskDelegateFactory?
    ) async throws -> GroqTranscript {
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("groqdictate-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let fileInfo = Self.uploadMetadata(for: fileURL)
        let body = Self.makeMultipartBody(
            fileData: try Data(contentsOf: fileURL, options: .mappedIfSafe),
            filename: fileInfo.filename,
            mimeType: fileInfo.mimeType,
            prompt: prompt,
            boundary: boundary
        )
        try body.write(to: bodyURL, options: .atomic)

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = policy.requestTimeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let session: URLSession
        let ephemeral: URLSession?
        if let sharedSession {
            session = sharedSession
            ephemeral = nil
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.timeoutIntervalForRequest = policy.requestTimeout
            config.timeoutIntervalForResource = policy.resourceTimeout
            config.waitsForConnectivity = false
            let created = URLSession(configuration: config)
            session = created
            ephemeral = created
        }
        defer { ephemeral?.finishTasksAndInvalidate() }

        let uploadStarted = ProcessInfo.processInfo.systemUptime
        let delegate = makeTaskDelegate?(requestID, attempt)
        let (data, response) = try await session.upload(for: request, fromFile: bodyURL, delegate: delegate)

        let http = response as? HTTPURLResponse
        let groqRequestID = http?.value(forHTTPHeaderField: "x-request-id")
        onEvent?(.responseReceived(
            requestID: requestID,
            attempt: attempt,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - uploadStarted,
            statusCode: http?.statusCode,
            groqRequestID: groqRequestID
        ))

        guard let http else { throw GroqError.networkUnavailable }
        guard http.statusCode == 200 else {
            throw Self.mapHTTPError(status: http.statusCode, response: http, body: data)
        }

        return try Self.extractTranscript(from: data)
    }

    // MARK: - Pure helpers (tested directly in GroqDictateCoreTests)

    public static func uploadMetadata(for fileURL: URL) -> (filename: String, mimeType: String) {
        switch fileURL.pathExtension.lowercased() {
        case "flac": return ("audio.flac", "audio/flac")
        case "m4a", "mp4": return ("audio.m4a", "audio/mp4")
        default: return ("audio.wav", "audio/wav")
        }
    }

    public static func makeMultipartBody(
        fileData: Data,
        filename: String,
        mimeType: String,
        prompt: String = "",
        boundary: String
    ) -> Data {
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.append("\(value)\r\n")
        }
        addField("model", model)
        addField("language", "en")
        addField("response_format", "verbose_json")
        addField("temperature", "0")
        if !prompt.isEmpty {
            addField("prompt", prompt)
        }
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        body.append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n")
        return body
    }

    /// Parses Groq's `verbose_json` payload, falling back to segment concatenation
    /// when top-level `text` is absent. Throws `GroqError.decodingFailed` (non-retryable)
    /// when the response is neither valid JSON nor usable text.
    public static func extractTranscript(from data: Data) throws -> GroqTranscript {
        struct Response: Decodable {
            let text: String?
            let segments: [TranscriptSegment]?
            let duration: Double?
        }

        if let response = try? JSONDecoder().decode(Response.self, from: data) {
            let segments = response.segments ?? []
            let rawText: String
            if let topLevel = response.text {
                rawText = topLevel
            } else {
                rawText = segments.map(\.text).joined()
            }
            return GroqTranscript(
                text: rawText.trimmingCharacters(in: .whitespacesAndNewlines),
                segments: segments,
                duration: response.duration ?? 0
            )
        }

        throw GroqError.decodingFailed
    }

    public static func mapHTTPError(status: Int, response: HTTPURLResponse, body: Data) -> GroqError {
        let message = parseAPIErrorMessage(from: body)
        let code = parseAPIErrorCode(from: body)

        switch status {
        case 400:
            if code == "invalid_media_file" {
                return .unreadableAudio
            }
            return .badRequest(message ?? "")
        case 401:
            return .invalidKey
        case 403:
            let lowered = (message ?? "").lowercased()
            if lowered.contains("organization") || lowered.contains("restricted") {
                return .accountRestricted
            }
            return .forbidden(message ?? "")
        case 404:
            return .notFound
        case 413:
            return .fileTooLarge
        case 422:
            return .unprocessable(message ?? "")
        case 424:
            return .failedDependency(message ?? "")
        case 429:
            return .rateLimited(retryAfter: seconds(fromRetryAfter: response.value(forHTTPHeaderField: "Retry-After")))
        case 498:
            return .capacityExceeded
        case 500...599:
            return .serverUnavailable
        default:
            return .other(message ?? "HTTP \(status)")
        }
    }

    public static func retryDelay(after error: GroqError, attempt: Int, policy: Policy) -> TimeInterval? {
        guard attempt < policy.maxAttempts else { return nil }
        switch error {
        case .rateLimited(let retryAfter?):
            return retryAfter <= policy.maxRateLimitWait ? retryAfter : nil
        case .rateLimited(nil):
            return backoff(attempt: attempt)
        case .capacityExceeded, .serverUnavailable:
            return backoff(attempt: attempt)
        case .failedDependency(let message):
            let lowered = message.lowercased()
            let transient = lowered.isEmpty || lowered.contains("temporary") || lowered.contains("retry") || lowered.contains("try again")
            return transient ? backoff(attempt: attempt) : nil
        default:
            return nil
        }
    }

    public static func mapTransportError(_ urlError: URLError?) -> GroqError {
        guard let urlError else { return .networkUnavailable }
        if urlError.code == .timedOut {
            return .timedOut
        }
        return .networkUnavailable
    }

    public static func shouldRetryTransportError(_ urlError: URLError?, policy: Policy) -> Bool {
        guard let urlError else { return policy.sessionMode == .sharedWithFlushOnTransportError }
        switch policy.sessionMode {
        case .sharedWithFlushOnTransportError:
            return urlError.code != .cancelled
        case .ephemeralPerAttempt:
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed:
                return true
            default:
                return false
            }
        }
    }

    public static func seconds(fromRetryAfter value: String?) -> TimeInterval? {
        guard let value, let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) else { return nil }
        return max(0, seconds)
    }

    public static func parseAPIErrorCode(from data: Data) -> String? {
        struct ErrorResponse: Decodable {
            struct Detail: Decodable { let code: String? }
            let error: Detail
        }
        return try? JSONDecoder().decode(ErrorResponse.self, from: data).error.code
    }

    public static func parseAPIErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        struct ErrorResponse: Decodable {
            struct Detail: Decodable { let message: String? }
            let error: Detail
        }
        let raw: String?
        if let decoded = try? JSONDecoder().decode(ErrorResponse.self, from: data),
           let msg = decoded.error.message {
            raw = msg
        } else {
            raw = String(data: data, encoding: .utf8)
        }
        guard let raw else { return nil }
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(80))
    }

    private static func backoff(attempt: Int) -> TimeInterval {
        attempt == 1 ? 1.0 : 3.0
    }

    /// Every surface uploads 32 kbps AAC in an M4A (`UploadAudio`): an ADTS take
    /// is rewrapped without re-encoding, an M4A goes as it is, and anything else
    /// is encoded. If encoding fails, the original goes up instead.
    private static func uploadableFile(for fileURL: URL) async throws -> URL {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("groqdictate-upload-\(UUID().uuidString).m4a")
        switch fileURL.pathExtension.lowercased() {
        case "m4a", "mp4":
            return fileURL
        case "aac":
            do {
                try await AudioClip.rewrapToM4A(from: fileURL, to: output)
                return output
            } catch {
                throw GroqError.unreadableAudio
            }
        default:
            do {
                try UploadAudio.encode(fileURL, to: output)
                return output
            } catch {
                try? FileManager.default.removeItem(at: output)
                return fileURL
            }
        }
    }
}

private extension Data {
    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }
}
