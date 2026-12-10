import AVFoundation
import GroqDictateCore
import WebKit

/// Records the microphone through WebKit, the one path iOS leaves open to a
/// keyboard, and writes it as 16 kHz mono FLAC.
@MainActor
final class WebMicrophone: NSObject {
    enum MicError: Error {
        case unavailable
    }

    /// Kept in the keyboard's view: WebKit pauses pages that aren't in a window.
    let webView: WKWebView
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    /// Loudness of each chunk as it arrives, 0 (silence) to 1.
    var onLevel: (Float) -> Void = { _ in }

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.01
        webView.accessibilityElementsHidden = true
        super.init()
        configuration.userContentController.add(MessageRelay(self), name: "mic")
        webView.uiDelegate = self
        if let page = Bundle.main.url(forResource: "microphone", withExtension: "html"),
           let html = try? String(contentsOf: page, encoding: .utf8) {
            // getUserMedia needs a secure origin.
            webView.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))
        }
    }

    func start(writingTo url: URL) async throws {
        let sampleRate = try await webView.callAsyncJavaScript(
            "return await start()", arguments: [:], in: nil, contentWorld: .page
        ) as? Double
        guard let sampleRate,
              let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: false)
        else {
            try? await stop()
            throw MicError.unavailable
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
        ]
        do {
            file = try AVAudioFile(forWriting: url, settings: settings)
        } catch {
            try? await stop()
            throw error
        }
        inputFormat = input
        converter = AVAudioConverter(from: input, to: outputFormat)
    }

    /// Ends the take and closes the file; chunks WebKit sent before stopping
    /// arrive before its reply, so they are all written.
    func stop() async throws {
        defer {
            file = nil
            converter = nil
            inputFormat = nil
        }
        _ = try await webView.callAsyncJavaScript("await stop()", arguments: [:], in: nil, contentWorld: .page)
        convert(nil)
    }

    fileprivate func receive(_ base64: String) {
        guard let data = Data(base64Encoded: base64), let inputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(data.count / 2))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        data.withUnsafeBytes { raw in
            buffer.int16ChannelData![0].update(from: raw.bindMemory(to: Int16.self).baseAddress!, count: Int(buffer.frameLength))
        }
        onLevel(Self.level(of: buffer))
        convert(buffer)
    }

    /// WebKit hands over the raw mic with no gain control: on the XR a quiet
    /// room reads about -74 dBFS and speech from a speaker on the desk -60 to
    /// -53, which the app's scale drew flat, hence `LoudnessScale.webKitMic`.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        let samples = UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength))
        guard !samples.isEmpty else { return 0 }
        let meanSquare = samples.reduce(Float(0)) { sum, sample in
            let value = Float(sample) / 32768
            return sum + value * value
        } / Float(samples.count)
        return LoudnessScale.webKitMic.level(rms: meanSquare.squareRoot())
    }

    /// Resamples to 16 kHz; nil drains what the converter still holds.
    private func convert(_ input: AVAudioPCMBuffer?) {
        guard let converter, let file else { return }
        let ratio = outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input?.frameLength ?? 4096) * ratio) + 64
        var supplied = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if let input, !supplied {
                    supplied = true
                    outStatus.pointee = .haveData
                    return input
                }
                outStatus.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            if output.frameLength > 0 { try? file.write(from: output) }
            guard status == .haveData else { return }
        }
    }
}

extension WebMicrophone: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }
}

/// WKUserContentController holds its handlers strongly.
private final class MessageRelay: NSObject, WKScriptMessageHandler {
    weak var microphone: WebMicrophone?

    init(_ microphone: WebMicrophone) {
        self.microphone = microphone
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let base64 = message.body as? String else { return }
        MainActor.assumeIsolated { microphone?.receive(base64) }
    }
}
