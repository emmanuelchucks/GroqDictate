import AudioToolbox
import CoreAudio
import Foundation
import GroqDictateCore

struct AudioDevice {
    let uid: String
    let name: String
    let deviceID: AudioDeviceID
}

final class AudioRecorder {
    struct RecordedPart: Equatable {
        let index: Int
        let fileURL: URL
    }

    static var defaultSegmentDurationSeconds: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "part-seconds")
        return override > 0 ? max(10, override) : 5 * 60
    }
    struct BufferDiagnostics {
        var totalSamples = 0
        var inputPeak: Float = 0
        var inputSumSquares: Double = 0
        /// Samples at full scale: the mic itself clipping.
        var clippedSamples = 0
        /// Exact zeros before the first non-zero sample; all of them when there is none.
        var leadingZeros = 0
        /// The longest run of exact zeros between two non-zero samples.
        var longestInnerZeros = 0
        /// Exact zeros after the last non-zero sample (the run still open).
        var trailingZeros = 0
        var hasSound = false

        mutating func observe(_ sample: Int16) {
            let value = Float(sample) / 32768.0
            totalSamples += 1
            inputPeak = max(inputPeak, abs(value))
            inputSumSquares += Double(value * value)
            if sample == .max || sample == .min {
                clippedSamples += 1
            }
            if sample == 0 {
                trailingZeros += 1
            } else {
                if hasSound {
                    longestInnerZeros = max(longestInnerZeros, trailingZeros)
                } else {
                    leadingZeros = trailingZeros
                    hasSound = true
                }
                trailingZeros = 0
            }
        }
    }

    /// The take so far: loudness, and where it had sound.
    struct RecordingDiagnostics {
        var samples = 0
        var inputPeak: Float = 0
        var inputSumSquares: Double = 0
        var clippedSamples = 0
        var firstNonzeroSample: Int?
        /// Exact zeros since the last non-zero sample, once the take has had sound.
        var zerosSinceSound = 0
        var longestZeroGap = 0
        /// Whether the part being written has had a non-zero sample.
        var partHadSound = false
        var partsWithoutSound = 0

        mutating func merge(_ buffer: BufferDiagnostics) {
            if buffer.hasSound {
                if firstNonzeroSample == nil {
                    firstNonzeroSample = samples + buffer.leadingZeros
                } else {
                    longestZeroGap = max(longestZeroGap, zerosSinceSound + buffer.leadingZeros)
                }
                longestZeroGap = max(longestZeroGap, buffer.longestInnerZeros)
                zerosSinceSound = buffer.trailingZeros
                partHadSound = true
            } else if firstNonzeroSample != nil {
                zerosSinceSound += buffer.totalSamples
            }
            samples += buffer.totalSamples
            inputPeak = max(inputPeak, buffer.inputPeak)
            inputSumSquares += buffer.inputSumSquares
            clippedSamples += buffer.clippedSamples
        }
    }

    var selectedDeviceUID: String?
    private(set) var isRecording = false
    private let audioPreprocessor: any AudioPreprocessor
    private let segmentMaxBytes: UInt32
    private let stateLock = NSRecursiveLock()

    init(
        audioPreprocessor: any AudioPreprocessor = DefaultAudioPreprocessor(),
        segmentDurationSeconds: TimeInterval = AudioRecorder.defaultSegmentDurationSeconds
    ) {
        self.audioPreprocessor = audioPreprocessor
        self.segmentMaxBytes = UInt32(max(1.0, segmentDurationSeconds) * Self.sampleRate * 2.0)
    }

    deinit {
        teardownAudioQueue()
        cleanup()
    }

    /// The take's recent loudness, written as each buffer arrives; the panel
    /// reads a copy every frame and glides through it.
    var liveReadings: WaveformReadings {
        levelLock.withLock { _liveReadings }
    }

    /// When the take last had sound; `MicCue` reads it to tell a dead mic from a waking one.
    var micInput: MicInput {
        levelLock.withLock { _micInput }
    }

    private var _liveReadings = WaveformReadings()
    private var _micInput = MicInput()
    /// The take `_liveReadings` and `_micInput` belong to, so a buffer from one that ended can't write to the next.
    private var levelSessionID: UUID?
    private let levelLock = NSLock()

    private struct RecordingSession {
        let id: UUID
        let directoryURL: URL

        func wavURL(forPart index: Int) -> URL {
            directoryURL.appendingPathComponent(String(format: "part-%02d.wav", index), isDirectory: false)
        }

        func uploadURL(forPart index: Int) -> URL {
            directoryURL.appendingPathComponent(String(format: "part-%02d.m4a", index), isDirectory: false)
        }
    }

    private struct RolledPart {
        let session: RecordingSession
        let index: Int
        let wavURL: URL
        let uploadURL: URL
        let group: DispatchGroup
    }

    private var audioQueue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []
    private var fileHandle: FileHandle?
    private var bytesWritten: UInt32 = 0
    private var currentPartIndex = 0
    private var currentSession: RecordingSession?
    private var pendingPartPostProcessGroup = DispatchGroup()
    private var queueOwnerRetain: Unmanaged<AudioRecorder>?
    private var preparedDeviceUID: String?
    /// The device the queue was set to; nil when it follows the system's default input,
    /// including when setting the picked device failed.
    private var inputDeviceUID: String?
    private var isInputQueueStopping = false
    private var isInputQueueIdleStopped = false
    private var isInputQueueWarm = false
    private var warmStartRequestedAt: CFAbsoluteTime?
    private var warmFirstBufferObserved = false
    private var warmFirstNonzeroObserved = false
    private var recordingDiagnostics = RecordingDiagnostics()
    private var isStopping = false
    private var stopShouldProcessRecording = true
    private var stopCompletion: ((RecordedPart?) -> Void)?
    private var firstBufferObserved = false
    private var recordingRequestedAt: CFAbsoluteTime?
    private var stopRequestedAt: CFAbsoluteTime?
    private var stopDrainBuffersRemaining = 0
    private var stopDrainCompletionScheduled = false
    private var partReadyHandler: ((RecordedPart) -> Void)?

    private let sessionRootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("groqdictate-recordings", isDirectory: true)

    private static let sampleRate: Float64 = 16000
    private static let bufferSize: UInt32 = 4096
    private static let bufferCount = 3
    private static let stopDrainTimeoutSeconds: TimeInterval = 1.0

    func setPartReadyHandler(_ handler: ((RecordedPart) -> Void)?) {
        stateLock.withLock { partReadyHandler = handler }
    }

    func prepareInput() {
        do {
            try prepareInputIfNeeded()
        } catch {
            AppLog.error("failed to warm audio input (\(error.localizedDescription))", category: .audio)
        }
    }

    func start() throws {
        let requestedAt = CFAbsoluteTimeGetCurrent()

        if currentSession != nil || fileHandle != nil || isRecording || isStopping {
            cleanup()
        }

        try prepareInputIfNeeded()

        let session = try makeSession()
        let firstWavURL = session.wavURL(forPart: 0)
        FileManager.default.createFile(atPath: firstWavURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: firstWavURL)
        let inputWasStopped = stateLock.withLock { isInputQueueIdleStopped }

        stateLock.lock()
        currentSession = session
        fileHandle = handle
        bytesWritten = 0
        currentPartIndex = 0
        pendingPartPostProcessGroup = DispatchGroup()
        recordingDiagnostics = RecordingDiagnostics()
        isStopping = false
        stopShouldProcessRecording = true
        stopCompletion = nil
        firstBufferObserved = false
        recordingRequestedAt = requestedAt
        stopRequestedAt = nil
        stopDrainBuffersRemaining = 0
        stopDrainCompletionScheduled = false
        levelLock.withLock {
            _liveReadings = WaveformReadings(endingAt: ProcessInfo.processInfo.systemUptime)
            _micInput = MicInput()
            levelSessionID = session.id
        }
        writeWAVHeader(dataSize: 0)
        isRecording = true
        stateLock.unlock()

        if inputWasStopped {
            do {
                try restartStoppedInputForRecording()
            } catch {
                cleanup()
                throw error
            }
        }

        AppLog.metric(
            "audio_recording_session_started",
            category: .audio,
            level: .debug,
            values: [
                "device_uid": preparedDeviceUID ?? "default",
                "input_warm": isInputQueueWarm ? "true" : "false"
            ]
        )
    }

    func stop(processRecording: Bool = true, completion: @escaping (RecordedPart?) -> Void) {
        var completeNow = false

        stateLock.lock()
        if isStopping {
            guard !processRecording else {
                stateLock.unlock()
                return
            }

            isRecording = false
            stopShouldProcessRecording = false
            stopCompletion = completion
            stopDrainBuffersRemaining = 0
            stopDrainCompletionScheduled = true
            AppLog.debug("recording session cancel requested while stop drain is pending", category: .audio)
            completeNow = true
            stateLock.unlock()
            completeStoppedRecording()
            return
        }

        guard currentSession != nil else {
            stateLock.unlock()
            return
        }

        isRecording = false
        stopShouldProcessRecording = processRecording
        stopCompletion = completion
        stopRequestedAt = CFAbsoluteTimeGetCurrent()

        if processRecording {
            isStopping = true
            stopDrainBuffersRemaining = max(1, buffers.count)
            stopDrainCompletionScheduled = false
            AppLog.debug("recording session drain requested buffers=\(stopDrainBuffersRemaining)", category: .audio)
        } else {
            isStopping = false
            stopDrainBuffersRemaining = 0
            stopDrainCompletionScheduled = true
            AppLog.debug("recording session immediate cancel requested", category: .audio)
            completeNow = true
        }
        stateLock.unlock()

        if completeNow {
            completeStoppedRecording()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopDrainTimeoutSeconds) { [weak self] in
            self?.completeStopDrainIfStillPending(reason: "timeout")
        }
    }

    /// `audioResolved`: the take was transcribed or deliberately discarded, so
    /// its saved audio may be pruned once it is old enough. Otherwise (a failed
    /// take, or one replaced before it was dealt with) the audio is kept.
    func cleanup(audioResolved: Bool = false) {
        let sessionToCleanup: RecordingSession?

        stateLock.lock()
        isRecording = false
        isStopping = false
        stopShouldProcessRecording = true
        stopCompletion = nil
        stopRequestedAt = nil
        stopDrainBuffersRemaining = 0
        stopDrainCompletionScheduled = false
        firstBufferObserved = false
        recordingRequestedAt = nil
        try? fileHandle?.close()
        fileHandle = nil
        bytesWritten = 0
        currentPartIndex = 0
        pendingPartPostProcessGroup = DispatchGroup()
        recordingDiagnostics = RecordingDiagnostics()
        sessionToCleanup = currentSession
        currentSession = nil
        stateLock.unlock()
        levelLock.withLock {
            _micInput = MicInput()
            levelSessionID = nil
        }

        if let sessionToCleanup {
            cleanupSession(sessionToCleanup)
            if audioResolved {
                Self.markAudioCapturesResolved(sessionID: sessionToCleanup.id)
            }
        }
    }

    fileprivate func processBuffer(_ buffer: AudioQueueBufferRef, from queue: AudioQueueRef) {
        let byteCount = Int(buffer.pointee.mAudioDataByteSize)
        guard byteCount > 0 else {
            reenqueueIfNeeded(buffer, on: queue)
            return
        }

        var shouldWrite = false
        var shouldReenqueue = false
        var needsWarmNonzeroScan = false
        var firstWarmBufferElapsedMs: Double?
        var shouldPauseAfterIdleWarmup = false
        var sessionID: UUID?

        stateLock.lock()
        sessionID = currentSession?.id
        shouldReenqueue = audioQueue == queue && !isInputQueueStopping && !isInputQueueIdleStopped
        shouldWrite = fileHandle != nil && (isRecording || (isStopping && stopShouldProcessRecording && stopDrainBuffersRemaining > 0))
        needsWarmNonzeroScan = !warmFirstNonzeroObserved
        if !warmFirstBufferObserved {
            warmFirstBufferObserved = true
            firstWarmBufferElapsedMs = elapsedMs(since: warmStartRequestedAt)
            shouldPauseAfterIdleWarmup = !shouldWrite
            markInputWarmLocked(reason: "first_buffer")
        }
        stateLock.unlock()

        guard shouldWrite else {
            let rawPCMData = Data(bytes: buffer.pointee.mAudioData, count: byteCount)
            observeIdleBuffer(queue: queue, hasNonzero: needsWarmNonzeroScan ? Self.containsNonzeroPCM(rawPCMData) : false)
            logFirstWarmBufferIfNeeded(firstWarmBufferElapsedMs)
            if shouldReenqueue {
                reenqueueIfNeeded(buffer, on: queue)
            }
            if shouldPauseAfterIdleWarmup {
                DispatchQueue.main.async { [weak self] in
                    self?.stopInputQueueIfIdle(reason: "warmup_ready")
                }
            }
            return
        }

        let sampleCount = byteCount / 2
        let samples = buffer.pointee.mAudioData.bindMemory(to: Int16.self, capacity: sampleCount)

        var diagnostics = BufferDiagnostics()
        for index in 0..<sampleCount {
            diagnostics.observe(samples[index])
        }
        let hasNonzeroOutput = diagnostics.hasSound

        let arrivedAt = ProcessInfo.processInfo.systemUptime
        levelLock.withLock {
            guard levelSessionID == sessionID else { return }
            if hasNonzeroOutput {
                _micInput.heard(at: arrivedAt)
            }
            _liveReadings.append(
                samples: UnsafeBufferPointer(start: UnsafePointer(samples), count: sampleCount),
                sampleRate: Self.sampleRate,
                endingAt: arrivedAt,
                scale: .mic
            )
        }

        let processedPCMData = Data(bytes: buffer.pointee.mAudioData, count: byteCount)
        var shouldCompleteStopDrain = false
        var rolledPart: RolledPart?
        var firstWarmNonzeroElapsedMs: Double?
        var firstLiveBufferElapsedMs: Double?

        stateLock.lock()
        if hasNonzeroOutput, !warmFirstNonzeroObserved {
            warmFirstNonzeroObserved = true
            firstWarmNonzeroElapsedMs = elapsedMs(since: warmStartRequestedAt)
        }
        if !firstBufferObserved {
            firstBufferObserved = true
            firstLiveBufferElapsedMs = elapsedMs(since: recordingRequestedAt)
        }

        writePCMDataToCurrentFileLocked(processedPCMData, diagnostics: diagnostics)

        if isRecording && !isStopping && bytesWritten >= segmentMaxBytes {
            rolledPart = rollOverCurrentPartLocked()
        }

        if isStopping && stopShouldProcessRecording {
            stopDrainBuffersRemaining = max(0, stopDrainBuffersRemaining - 1)
            if stopDrainBuffersRemaining == 0 && !stopDrainCompletionScheduled {
                stopDrainCompletionScheduled = true
                shouldCompleteStopDrain = true
            }
        }
        stateLock.unlock()

        if let rolledPart {
            postProcessRolledPart(rolledPart)
        }

        logFirstWarmBufferIfNeeded(firstWarmBufferElapsedMs)

        if let firstWarmNonzeroElapsedMs {
            AppLog.metric(
                "audio_input_first_nonzero",
                category: .audio,
                level: .debug,
                values: [
                    "elapsed_ms": String(format: "%.1f", firstWarmNonzeroElapsedMs)
                ]
            )
        }

        if let firstLiveBufferElapsedMs {
            AppLog.metric(
                "audio_recording_first_live_buffer",
                category: .audio,
                level: .debug,
                values: [
                    "elapsed_ms": String(format: "%.1f", firstLiveBufferElapsedMs)
                ]
            )
        }

        if shouldCompleteStopDrain {
            DispatchQueue.main.async { [weak self] in
                self?.completeStopDrainIfStillPending(reason: "buffers_drained")
            }
        }

        if shouldReenqueue {
            reenqueueIfNeeded(buffer, on: queue)
        }
    }

    private func observeIdleBuffer(queue: AudioQueueRef, hasNonzero: Bool) {
        var firstWarmNonzeroElapsedMs: Double?

        stateLock.lock()
        guard audioQueue == queue && !isInputQueueStopping && !isInputQueueIdleStopped else {
            stateLock.unlock()
            return
        }

        if hasNonzero, !warmFirstNonzeroObserved {
            warmFirstNonzeroObserved = true
            firstWarmNonzeroElapsedMs = elapsedMs(since: warmStartRequestedAt)
        }
        stateLock.unlock()

        if let firstWarmNonzeroElapsedMs {
            AppLog.metric(
                "audio_input_first_nonzero",
                category: .audio,
                level: .debug,
                values: [
                    "elapsed_ms": String(format: "%.1f", firstWarmNonzeroElapsedMs)
                ]
            )
        }
    }

    private func logFirstWarmBufferIfNeeded(_ elapsedMs: Double?) {
        guard let elapsedMs else { return }
        AppLog.metric(
            "audio_input_first_buffer",
            category: .audio,
            level: .debug,
            values: [
                "elapsed_ms": String(format: "%.1f", elapsedMs)
            ]
        )
    }

    private static func containsNonzeroPCM(_ data: Data) -> Bool {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return false }
        return data.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            return samples.prefix(sampleCount).contains { $0 != 0 }
        }
    }

    /// Ends the part being written and starts the next. A part without sound is
    /// deleted rather than handed over: there's nothing in it to transcribe.
    private func rollOverCurrentPartLocked() -> RolledPart? {
        guard let session = currentSession else { return nil }
        let completedIndex = currentPartIndex
        let completedWavURL = session.wavURL(forPart: completedIndex)
        let completedUploadURL = session.uploadURL(forPart: completedIndex)
        let completedHadSound = recordingDiagnostics.partHadSound

        finalizeWAVHeader()
        try? fileHandle?.close()
        fileHandle = nil
        recordingDiagnostics.partHadSound = false

        let group = pendingPartPostProcessGroup
        if completedHadSound {
            group.enter()
        } else {
            recordingDiagnostics.partsWithoutSound += 1
            try? FileManager.default.removeItem(at: completedWavURL)
            AppLog.metric(
                "audio_part_without_sound_skipped",
                category: .audio,
                level: .audit,
                values: ["part_index": String(completedIndex)]
            )
        }

        let nextIndex = completedIndex + 1
        currentPartIndex = nextIndex
        bytesWritten = 0

        let nextWavURL = session.wavURL(forPart: nextIndex)
        FileManager.default.createFile(atPath: nextWavURL.path, contents: nil)
        do {
            let nextHandle = try FileHandle(forWritingTo: nextWavURL)
            fileHandle = nextHandle
            writeWAVHeader(dataSize: 0)
        } catch {
            AppLog.error("failed to open rollover part \(nextIndex) (\(error.localizedDescription))", category: .audio)
        }

        guard completedHadSound else { return nil }
        return RolledPart(
            session: session,
            index: completedIndex,
            wavURL: completedWavURL,
            uploadURL: completedUploadURL,
            group: group
        )
    }

    private func postProcessRolledPart(_ part: RolledPart) {
        AppLog.metric(
            "audio_part_rolled_over",
            category: .audio,
            level: .debug,
            values: ["part_index": String(part.index)]
        )
        DispatchQueue.global(qos: .userInitiated).async {
            let outputURL = self.audioPreprocessor.processRecording(
                wavURL: part.wavURL,
                compressedOutputURL: part.uploadURL
            )
            self.preserveCompressedAudio(session: part.session, sourceURL: outputURL, phase: "upload-\(part.index)")
            DispatchQueue.main.async {
                let handler: ((RecordedPart) -> Void)? = self.stateLock.withLock {
                    guard self.currentSession?.id == part.session.id else { return nil }
                    return self.partReadyHandler
                }
                handler?(RecordedPart(index: part.index, fileURL: outputURL))
                part.group.leave()
            }
        }
    }

    private func postProcessFinalPart(
        for session: RecordingSession,
        index: Int,
        group: DispatchGroup,
        completion: @escaping (RecordedPart?) -> Void
    ) {
        let wavURL = session.wavURL(forPart: index)
        let uploadURL = session.uploadURL(forPart: index)
        DispatchQueue.global(qos: .userInitiated).async {
            let outputURL = self.audioPreprocessor.processRecording(
                wavURL: wavURL,
                compressedOutputURL: uploadURL
            )
            self.preserveCompressedAudio(session: session, sourceURL: outputURL, phase: "upload-\(index)")
            group.notify(queue: .main) {
                completion(RecordedPart(index: index, fileURL: outputURL))
            }
        }
    }

    private func prepareInputIfNeeded() throws {
        let targetDeviceUID = selectedDeviceUID

        if audioQueue != nil, preparedDeviceUID == targetDeviceUID {
            return
        }

        if audioQueue != nil {
            if isRecording || isStopping {
                AppLog.debug("audio input reconfiguration deferred while recording is active", category: .audio)
                return
            }
            teardownAudioQueue()
        }

        var format = Self.monoInt16Format()
        var queue: AudioQueueRef?
        let ownerRetain = Unmanaged.passRetained(self)
        let userData = UnsafeMutableRawPointer(ownerRetain.toOpaque())
        let requestedAt = CFAbsoluteTimeGetCurrent()

        do {
            try osCheck(AudioQueueNewInput(&format, Self.inputCallback, userData, nil, nil, 0, &queue))
            guard let queue else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(unimpErr)) }

            audioQueue = queue
            queueOwnerRetain = ownerRetain
            preparedDeviceUID = targetDeviceUID
            isInputQueueStopping = false
            isInputQueueIdleStopped = false
            isInputQueueWarm = false
            warmStartRequestedAt = requestedAt
            warmFirstBufferObserved = false
            warmFirstNonzeroObserved = false

            try osCheck(AudioQueueAddPropertyListener(queue, kAudioQueueProperty_IsRunning, Self.runningPropertyCallback, userData))
            inputDeviceUID = setInputDevice(on: queue) ? targetDeviceUID : nil
            try allocateAndEnqueueBuffers(on: queue)

            AppLog.metric(
                "audio_input_warm_start_requested",
                category: .audio,
                level: .debug,
                values: [
                    "buffer_ms": String(format: "%.1f", durationMs(forByteCount: Int(Self.bufferSize))),
                    "device_uid": targetDeviceUID ?? "default",
                    "sample_rate": String(format: "%.0f", Self.sampleRate)
                ]
            )

            try osCheck(AudioQueueStart(queue, nil))
            AppLog.debug(
                String(format: "audio input warm start returned elapsed=%.1fms", elapsedMs(since: requestedAt) ?? 0),
                category: .audio
            )
            handleQueueRunningPropertyChanged(queue)
        } catch {
            if let queue {
                AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_IsRunning, Self.runningPropertyCallback, userData)
                AudioQueueDispose(queue, true)
            }
            audioQueue = nil
            buffers.removeAll()
            preparedDeviceUID = nil
            isInputQueueWarm = false
            isInputQueueStopping = false
            isInputQueueIdleStopped = false
            if queueOwnerRetain != nil {
                releaseQueueOwnerRetain()
            } else {
                ownerRetain.release()
            }
            throw error
        }
    }

    private func restartStoppedInputForRecording() throws {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let queueAndBuffers: (AudioQueueRef, [AudioQueueBufferRef])? = stateLock.withLock {
            guard let audioQueue, isInputQueueIdleStopped else { return nil }
            isInputQueueIdleStopped = false
            isInputQueueStopping = false
            isInputQueueWarm = false
            warmStartRequestedAt = startedAt
            warmFirstBufferObserved = false
            warmFirstNonzeroObserved = false
            return (audioQueue, buffers)
        }
        guard let (queue, buffersToEnqueue) = queueAndBuffers else { return }

        for buffer in buffersToEnqueue {
            let enqueueStatus = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            if enqueueStatus != noErr {
                AppLog.error("failed to enqueue stopped input buffer (status \(enqueueStatus))", category: .audio)
            }
        }

        let startCallAt = CFAbsoluteTimeGetCurrent()
        let status = AudioQueueStart(queue, nil)
        let startReturnMs = (CFAbsoluteTimeGetCurrent() - startCallAt) * 1000
        guard status == noErr else {
            stateLock.withLock {
                if audioQueue == queue {
                    isInputQueueIdleStopped = true
                    isInputQueueWarm = false
                }
            }
            AppLog.error("failed to restart stopped audio input (status \(status))", category: .audio)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }

        AppLog.metric(
            "audio_input_restart_requested",
            category: .audio,
            level: .debug,
            values: [
                "elapsed_ms": String(format: "%.1f", startReturnMs)
            ]
        )
        handleQueueRunningPropertyChanged(queue)
    }

    private func stopInputQueueIfIdle(reason: String) {
        let queue = stateLock.withLock { () -> AudioQueueRef? in
            guard let audioQueue, !isInputQueueIdleStopped, !isInputQueueStopping, !isRecording, !isStopping else {
                return nil
            }
            isInputQueueStopping = true
            isInputQueueIdleStopped = true
            return audioQueue
        }

        guard let queue else { return }

        let stoppedAt = CFAbsoluteTimeGetCurrent()
        let status = AudioQueueStop(queue, true)
        let stopReturnMs = (CFAbsoluteTimeGetCurrent() - stoppedAt) * 1000

        stateLock.withLock {
            if audioQueue == queue {
                isInputQueueStopping = false
                isInputQueueWarm = false
                if status != noErr {
                    isInputQueueIdleStopped = false
                }
            }
        }

        guard status == noErr else {
            AppLog.error("failed to stop idle audio input (status \(status))", category: .audio)
            return
        }

        AppLog.metric(
            "audio_input_idle_stopped",
            category: .audio,
            level: .debug,
            values: [
                "elapsed_ms": String(format: "%.1f", stopReturnMs),
                "reason": reason
            ]
        )
    }

    private func teardownAudioQueue() {
        let queue = audioQueue
        let userData = queueOwnerRetain.map { UnsafeMutableRawPointer($0.toOpaque()) }

        isInputQueueStopping = true
        audioQueue = nil
        buffers.removeAll()
        preparedDeviceUID = nil
        inputDeviceUID = nil
        isInputQueueIdleStopped = false
        isInputQueueWarm = false
        warmStartRequestedAt = nil
        warmFirstBufferObserved = false
        warmFirstNonzeroObserved = false

        if let queue {
            if let userData {
                AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_IsRunning, Self.runningPropertyCallback, userData)
            }
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
        }

        releaseQueueOwnerRetain()
        isInputQueueStopping = false
    }

    private func completeStopDrainIfStillPending(reason: String) {
        var shouldComplete = false

        stateLock.lock()
        if isStopping && stopShouldProcessRecording && !stopDrainCompletionScheduled {
            stopDrainCompletionScheduled = true
            stopDrainBuffersRemaining = 0
            shouldComplete = true
        } else if isStopping && stopShouldProcessRecording && stopDrainCompletionScheduled && stopDrainBuffersRemaining == 0 {
            shouldComplete = true
        }
        stateLock.unlock()

        guard shouldComplete else { return }
        AppLog.debug("recording session drain completed reason=\(reason)", category: .audio)
        completeStoppedRecording()
    }

    private func completeStoppedRecording() {
        let session: RecordingSession?
        let shouldProcess: Bool
        let completion: ((RecordedPart?) -> Void)?
        let finalPartIndex: Int
        let finalBytesWritten: UInt32
        let finalPartHadSound: Bool
        let group: DispatchGroup

        stateLock.lock()
        guard let activeSession = currentSession else {
            try? fileHandle?.close()
            fileHandle = nil
            isRecording = false
            isStopping = false
            stopCompletion = nil
            recordingRequestedAt = nil
            stopRequestedAt = nil
            stopDrainBuffersRemaining = 0
            stopDrainCompletionScheduled = false
            stateLock.unlock()
            return
        }

        finalPartIndex = currentPartIndex
        finalBytesWritten = bytesWritten
        finalPartHadSound = recordingDiagnostics.partHadSound
        if !finalPartHadSound && finalBytesWritten > 0 {
            recordingDiagnostics.partsWithoutSound += 1
        }
        group = pendingPartPostProcessGroup

        finalizeWAVHeader()
        try? fileHandle?.close()
        fileHandle = nil
        isRecording = false
        logRecordingDiagnostics()
        logStopLatencyIfAvailable()

        shouldProcess = stopShouldProcessRecording
        completion = stopCompletion
        session = activeSession
        isStopping = false
        stopCompletion = nil
        recordingRequestedAt = nil
        stopRequestedAt = nil
        stopDrainBuffersRemaining = 0
        stopDrainCompletionScheduled = false
        stateLock.unlock()

        guard let session else { return }

        if shouldProcess {
            stopInputQueueIfIdle(reason: "recording_completed")
            if !finalPartHadSound {
                if finalBytesWritten > 0 {
                    AppLog.metric(
                        "audio_part_without_sound_skipped",
                        category: .audio,
                        level: .audit,
                        values: ["part_index": String(finalPartIndex)]
                    )
                }
                try? FileManager.default.removeItem(at: session.wavURL(forPart: finalPartIndex))
                if let completion {
                    group.notify(queue: .main) { completion(nil) }
                }
                return
            }
            if let completion {
                postProcessFinalPart(for: session, index: finalPartIndex, group: group, completion: completion)
            }
        } else {
            cleanup()
            stopInputQueueIfIdle(reason: "recording_cancelled")
            DispatchQueue.main.async { completion?(nil) }
        }
    }

    private func handleQueueRunningPropertyChanged(_ queue: AudioQueueRef) {
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &isRunning, &size)
        guard status == noErr else {
            AppLog.error("failed to read audio queue running state (status \(status))", category: .audio)
            return
        }

        stateLock.lock()
        guard audioQueue == queue else {
            stateLock.unlock()
            return
        }

        if isRunning == 1 {
            markInputWarmLocked(reason: "is_running")
        } else {
            isInputQueueWarm = false
        }
        stateLock.unlock()
    }

    private func markInputWarmLocked(reason: String) {
        guard !isInputQueueWarm else { return }
        isInputQueueWarm = true

        AppLog.metric(
            "audio_input_warm_ready",
            category: .audio,
            level: .debug,
            values: [
                "device_uid": preparedDeviceUID ?? "default",
                "elapsed_ms": String(format: "%.1f", elapsedMs(since: warmStartRequestedAt) ?? 0),
                "reason": reason
            ]
        )
    }

    private func reenqueueIfNeeded(_ buffer: AudioQueueBufferRef, on queue: AudioQueueRef) {
        stateLock.lock()
        let shouldReenqueue = audioQueue == queue && !isInputQueueStopping && !isInputQueueIdleStopped
        stateLock.unlock()

        if shouldReenqueue {
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
    }

    private func writePCMDataToCurrentFileLocked(_ data: Data, diagnostics: BufferDiagnostics) {
        guard !data.isEmpty else { return }
        fileHandle?.write(data)
        bytesWritten += UInt32(data.count)
        recordingDiagnostics.merge(diagnostics)
    }

    private func logStopLatencyIfAvailable() {
        guard let stopRequestedAt else { return }
        AppLog.debug(
            String(format: "recording session stop completed elapsed=%.1fms", (CFAbsoluteTimeGetCurrent() - stopRequestedAt) * 1000),
            category: .audio
        )
    }

    private func preserveCompressedAudio(session: RecordingSession, sourceURL: URL, phase: String) {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }

        let capturesDirectory = AppConstants.Diagnostics.audioCapturesDirectory
        let fileExtension = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension
        let destinationURL = capturesDirectory
            .appendingPathComponent("\(session.id.uuidString)-\(phase).\(fileExtension)", isDirectory: false)

        do {
            try FileManager.default.createDirectory(at: capturesDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            FileManager.default.createFile(
                atPath: Self.pendingMarkerURL(sessionID: session.id, directory: capturesDirectory).path,
                contents: nil
            )
            let bytes = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int) ?? 0
            AppLog.metric(
                "audio_diagnostic_capture",
                category: .audio,
                level: .debug,
                values: [
                    "bytes": String(bytes),
                    "filename": destinationURL.lastPathComponent,
                    "phase": phase
                ]
            )
        } catch {
            AppLog.error("failed to preserve compressed audio (\(error.localizedDescription))", category: .audio)
        }
    }

    /// Present beside a take's saved audio from its first part until the take
    /// is transcribed or discarded: while it is there, the audio isn't pruned.
    static func pendingMarkerURL(sessionID: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("\(sessionID.uuidString).pending", isDirectory: false)
    }

    static func markAudioCapturesResolved(
        sessionID: UUID,
        directory: URL = AppConstants.Diagnostics.audioCapturesDirectory
    ) {
        try? FileManager.default.removeItem(at: pendingMarkerURL(sessionID: sessionID, directory: directory))
    }

    /// Removes saved audio older than the retention window, but only for takes
    /// that were transcribed or discarded. A failed or cut-off take keeps its
    /// audio (its `.pending` marker is still there).
    @discardableResult
    static func pruneExpiredAudioCaptures(
        policy: AudioRetentionPolicy = Config.loadAudioRetention(),
        directory: URL = AppConstants.Diagnostics.audioCapturesDirectory,
        now: Date = Date()
    ) -> Int {
        guard let cutoff = policy.cutoffDate(relativeTo: now) else { return 0 }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let pending = Set(urls.filter { $0.pathExtension == "pending" }.map { $0.deletingPathExtension().lastPathComponent })
        var removed = 0
        for url in urls {
            // Saved audio is named "<take id>-<part>.<ext>".
            guard url.pathExtension != "pending",
                  !pending.contains(String(url.lastPathComponent.prefix(36))),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff
            else { continue }
            try? fm.removeItem(at: url)
            if !fm.fileExists(atPath: url.path) {
                removed += 1
            }
        }
        if removed > 0 {
            AppLog.audit("pruned \(removed) expired audio capture(s)", category: .audio)
        }
        return removed
    }

    private func releaseQueueOwnerRetain() {
        queueOwnerRetain?.release()
        queueOwnerRetain = nil
    }

    private static let inputCallback: AudioQueueInputCallback = { userData, queue, buffer, _, _, _ in
        guard let userData else { return }
        Unmanaged<AudioRecorder>.fromOpaque(userData).takeUnretainedValue().processBuffer(buffer, from: queue)
    }

    private static let runningPropertyCallback: AudioQueuePropertyListenerProc = { userData, queue, propertyID in
        guard propertyID == kAudioQueueProperty_IsRunning, let userData else { return }
        Unmanaged<AudioRecorder>.fromOpaque(userData).takeUnretainedValue().handleQueueRunningPropertyChanged(queue)
    }

    /// Whether the queue now records from the picked device rather than the default input.
    private func setInputDevice(on queue: AudioQueueRef) -> Bool {
        guard let uid = selectedDeviceUID, !uid.isEmpty else { return false }
        var cfUID: CFString? = uid as CFString
        let status = withUnsafeMutablePointer(to: &cfUID) { pointer in
            AudioQueueSetProperty(
                queue,
                kAudioQueueProperty_CurrentDevice,
                pointer,
                UInt32(MemoryLayout<CFString?>.size)
            )
        }
        if status != noErr {
            AppLog.error("failed to set input device '\(uid)' (status \(status))", category: .audio)
        }
        return status == noErr
    }

    private func makeSession() throws -> RecordingSession {
        try FileManager.default.createDirectory(at: sessionRootURL, withIntermediateDirectories: true)

        let id = UUID()
        let directoryURL = sessionRootURL.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)

        return RecordingSession(
            id: id,
            directoryURL: directoryURL
        )
    }

    private func cleanupSession(_ session: RecordingSession) {
        try? FileManager.default.removeItem(at: session.directoryURL)
    }

    private func writeWAVHeader(dataSize: UInt32) {
        fileHandle?.write(Self.wavHeader(dataSize: dataSize))
    }

    private func finalizeWAVHeader() {
        guard let fileHandle else { return }
        fileHandle.seek(toFileOffset: 0)
        fileHandle.write(Self.wavHeader(dataSize: bytesWritten))
    }

    private func logRecordingDiagnostics() {
        let diagnostics = recordingDiagnostics
        func ms(_ samples: Int) -> String { String(format: "%.0f", Double(samples) / Self.sampleRate * 1000) }
        let inputRMS = diagnostics.samples > 0 ? sqrt(diagnostics.inputSumSquares / Double(diagnostics.samples)) : 0
        let clippedRatio = diagnostics.samples > 0 ? Double(diagnostics.clippedSamples) / Double(diagnostics.samples) * 100 : 0
        let hadSound = diagnostics.firstNonzeroSample != nil

        AppLog.metric(
            "audio_capture_quality",
            category: .audio,
            level: .debug,
            values: [
                "clipped": diagnostics.clippedSamples > 0 ? "true" : "false",
                "clipped_ratio_pct": String(format: "%.3f", clippedRatio),
                "clipped_samples": String(diagnostics.clippedSamples),
                "duration_ms": ms(diagnostics.samples),
                "had_sound": hadSound ? "true" : "false",
                "input_peak_dbfs": Self.formatDBFS(diagnostics.inputPeak),
                "input_rms_dbfs": Self.formatDBFS(Float(inputRMS)),
                "leading_exact_zero_ms": ms(diagnostics.firstNonzeroSample ?? diagnostics.samples),
                // After the first sound, so a mic waking slowly isn't counted as a dropout.
                "longest_zero_gap_ms": ms(max(diagnostics.longestZeroGap, diagnostics.zerosSinceSound)),
                "parts_without_sound": String(diagnostics.partsWithoutSound),
                "samples": String(diagnostics.samples),
                "trailing_exact_zero_ms": ms(hadSound ? diagnostics.zerosSinceSound : diagnostics.samples)
            ]
        )
    }

    private func elapsedMs(since start: CFAbsoluteTime?) -> Double? {
        guard let start else { return nil }
        return (CFAbsoluteTimeGetCurrent() - start) * 1000
    }

    private func durationMs(forByteCount byteCount: Int) -> Double {
        Double(byteCount / 2) / Self.sampleRate * 1000
    }

    private static func formatDBFS(_ value: Float) -> String {
        let floored = max(Double(abs(value)), 0.000_001)
        return String(format: "%.1f", 20 * log10(floored))
    }

    private static func wavHeader(dataSize: UInt32) -> Data {
        var data = Data(capacity: 44)
        data.append(ascii: "RIFF")
        data.append(uint32: 36 + dataSize)
        data.append(ascii: "WAVE")
        data.append(ascii: "fmt ")
        data.append(uint32: 16)
        data.append(uint16: 1)
        data.append(uint16: 1)
        data.append(uint32: 16000)
        data.append(uint32: 32000)
        data.append(uint16: 2)
        data.append(uint16: 16)
        data.append(ascii: "data")
        data.append(uint32: dataSize)
        return data
    }

    private static func monoInt16Format() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    private func allocateAndEnqueueBuffers(on queue: AudioQueueRef) throws {
        buffers.removeAll()
        for _ in 0..<Self.bufferCount {
            var buffer: AudioQueueBufferRef?
            try osCheck(AudioQueueAllocateBuffer(queue, Self.bufferSize, &buffer))
            guard let buffer else { continue }
            buffers.append(buffer)
            try osCheck(AudioQueueEnqueueBuffer(queue, buffer, 0, nil))
        }
    }

    private func osCheck(_ status: OSStatus) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    /// Input devices as System Settings lists them: devices a driver marks hidden
    /// (`kAudioDevicePropertyIsHidden`) are left out, though one stored by UID still records.
    static func availableInputDevices() -> [AudioDevice] {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size)
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &ids)

        return ids.compactMap { id in
            guard inputChannelCount(for: id) > 0, !isHidden(id) else { return nil }
            let name = stringProperty(kAudioDevicePropertyDeviceNameCFString, of: id)
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id)
            return AudioDevice(uid: uid, name: name, deviceID: id)
        }
    }

    /// The name of the mic the take records from: the picked device, or the
    /// system's default input, read from CoreAudio each time so it follows a switch.
    func inputName() -> String? {
        let deviceID = inputDeviceUID.flatMap(Self.deviceID(forUID:)) ?? Self.defaultInputDeviceID()
        guard let deviceID else { return nil }
        let name = Self.stringProperty(kAudioDevicePropertyDeviceNameCFString, of: deviceID)
        return name.isEmpty ? nil : name
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                qualifier,
                &size,
                &deviceID
            )
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    private static func isHidden(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIsHidden,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var hidden: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &hidden) == noErr && hidden != 0
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }

        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { pointer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer) == noErr else {
            return 0
        }

        return UnsafeMutableAudioBufferListPointer(pointer.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return "" }
        return value as String
    }
}

private extension NSLocking {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private extension Data {
    mutating func append(ascii: String) {
        append(contentsOf: ascii.utf8)
    }

    mutating func append(uint16: UInt16) {
        var value = uint16.littleEndian
        append(Data(bytes: &value, count: 2))
    }

    mutating func append(uint32: UInt32) {
        var value = uint32.littleEndian
        append(Data(bytes: &value, count: 4))
    }
}
