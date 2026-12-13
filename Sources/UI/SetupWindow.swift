import AudioToolbox
import Cocoa
import CoreAudio
import GroqDictateCore
import SwiftUI

/// AudioQueue input sampler behind Settings' Test button. It opens the mic, so it
/// runs only after a tap on Test, never just because the window is open.
private final class SettingsMicPreview {
    var onLevel: ((CGFloat) -> Void)?

    private var audioQueue: AudioQueueRef?
    private var retainedOwner: Unmanaged<SettingsMicPreview>?

    deinit {
        stop()
    }

    @discardableResult
    func start(deviceUID: String?) -> Bool {
        stop()

        var format = AudioStreamBasicDescription(
            mSampleRate: 16000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let owner = Unmanaged.passRetained(self)
        var queue: AudioQueueRef?
        let status = AudioQueueNewInput(
            &format,
            Self.inputCallback,
            owner.toOpaque(),
            nil,
            nil,
            0,
            &queue
        )
        guard status == noErr, let queue else {
            owner.release()
            return false
        }

        audioQueue = queue
        retainedOwner = owner

        if let deviceUID, !deviceUID.isEmpty {
            var cfUID: CFString? = deviceUID as CFString
            withUnsafeMutablePointer(to: &cfUID) { pointer in
                _ = AudioQueueSetProperty(
                    queue,
                    kAudioQueueProperty_CurrentDevice,
                    pointer,
                    UInt32(MemoryLayout<CFString?>.size)
                )
            }
        }

        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(queue, 2048, &buffer) == noErr, let buffer else { continue }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }

        if AudioQueueStart(queue, nil) != noErr {
            stop()
            return false
        }
        return true
    }

    func stop() {
        guard let queue = audioQueue else { return }
        audioQueue = nil
        AudioQueueStop(queue, true)
        AudioQueueDispose(queue, true)
        retainedOwner?.release()
        retainedOwner = nil
    }

    private func handleBuffer(_ buffer: AudioQueueBufferRef, on queue: AudioQueueRef) {
        let byteCount = Int(buffer.pointee.mAudioDataByteSize)
        if byteCount >= 2 {
            let sampleCount = byteCount / 2
            let samples = buffer.pointee.mAudioData.bindMemory(to: Int16.self, capacity: sampleCount)
            var sumSq: Float = 0
            for i in 0..<sampleCount {
                let value = Float(samples[i]) / 32768.0
                sumSq += value * value
            }
            let level = CGFloat(LoudnessScale.mic.level(rms: sqrt(sumSq / Float(sampleCount))))
            DispatchQueue.main.async { [weak self] in
                self?.onLevel?(level)
            }
        }
        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
    }

    private static let inputCallback: AudioQueueInputCallback = { userData, queue, buffer, _, _, _ in
        guard let userData else { return }
        let preview = Unmanaged<SettingsMicPreview>.fromOpaque(userData).takeUnretainedValue()
        preview.handleBuffer(buffer, on: queue)
    }
}

/// What the Settings form shows and edits. The window owns it; the form only
/// reads and writes it.
final class SetupFormModel: ObservableObject {
    struct Option: Identifiable, Hashable {
        let id: String
        let title: String
    }

    struct PermissionNeed: Identifiable, Equatable {
        enum Kind { case microphone, accessibility, inputMonitoring }

        let kind: Kind
        let name: String
        let status: String
        let buttonTitle: String
        var id: Kind { kind }
    }

    /// The picker's tag for "follow the system's input".
    static let systemDefaultMicrophone = ""

    let initial: SetupConfigurationState
    let microphoneOptions: [Option]

    @Published var apiKey: String
    @Published var microphoneID: String
    @Published var retention: AudioRetentionPolicy
    @Published var spellingFixes: String
    @Published var engine: TranscriptionEngine
    @Published var geminiAPIKey: String
    /// A saved key shows masked with Change…; a missing or changing one shows its field.
    @Published var editingAPIKey: Bool
    @Published var editingGeminiAPIKey: Bool
    @Published var level: Double = 0
    @Published var isTestingMic = false
    @Published var canTestMic = false
    @Published var permissionNeeds: [PermissionNeed] = []
    @Published var saveError: String?

    init(initial: SetupConfigurationState) {
        self.initial = initial
        microphoneOptions = [Option(id: Self.systemDefaultMicrophone, title: AppStrings.Setup.systemDefaultMic)]
            + initial.microphoneOptions.compactMap { option in
                option.id.map { Option(id: $0, title: option.title) }
            }
        apiKey = ""
        microphoneID = initial.selectedMicrophoneID ?? Self.systemDefaultMicrophone
        retention = initial.audioRetention
        spellingFixes = initial.spellingFixes
        engine = initial.transcriptionEngine
        geminiAPIKey = ""
        editingAPIKey = initial.existingAPIKey.isEmpty
        editingGeminiAPIKey = initial.existingGeminiAPIKey.isEmpty
    }

    /// The key Save would keep: what was typed, else the saved one.
    var effectiveAPIKey: String {
        let typed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? initial.existingAPIKey : typed
    }

    var effectiveGeminiAPIKey: String {
        let typed = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? initial.existingGeminiAPIKey : typed
    }

    var selectedMicrophoneUID: String? {
        microphoneID == Self.systemDefaultMicrophone ? nil : microphoneID
    }

    var hasChanges: Bool {
        let key = effectiveAPIKey
        if initial.existingAPIKey.isEmpty { return !key.isEmpty }
        return key != initial.existingAPIKey
            || selectedMicrophoneUID != initial.selectedMicrophoneID
            || retention != initial.audioRetention
            || engine != initial.transcriptionEngine
            || effectiveGeminiAPIKey != initial.existingGeminiAPIKey
            || spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)
                != initial.spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var saveRequest: SetupSaveRequest {
        SetupSaveRequest(
            apiKey: effectiveAPIKey,
            selectedMicrophoneID: selectedMicrophoneUID,
            spellingFixes: spellingFixes,
            audioRetention: retention,
            transcriptionEngine: engine,
            geminiAPIKey: effectiveGeminiAPIKey
        )
    }
}

/// The Settings form: the system's grouped form, so cards, rows, pop-ups and
/// fields are macOS's own and match System Settings. The only drawn parts are
/// the level bar and the amber dot. The bar moves only while Test is on. It draws in the current macOS style only
/// when the binary is built with the current SDK (`docs/verification.md`).
private struct SetupForm: View {
    @ObservedObject var model: SetupFormModel
    let buildSummary: String
    let save: () -> Void
    let openDiagnostics: () -> Void
    let resolve: (SetupFormModel.PermissionNeed.Kind) -> Void
    let toggleMicTest: () -> Void

    private enum KeyField { case groq, gemini }
    @FocusState private var focusedKey: KeyField?

    private static let width: CGFloat = 440
    private static let trackWidth: CGFloat = 170

    private static let need = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 178.0 / 255.0, blue: 36.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 224.0 / 255.0, green: 142.0 / 255.0, blue: 0, alpha: 1)
    })

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(AppStrings.Setup.engineLabel, selection: $model.engine) {
                        ForEach(TranscriptionEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if model.engine == .gemini {
                        keyRow(
                            AppStrings.Setup.geminiKeyLabel, note: nil,
                            saved: model.initial.existingGeminiAPIKey, editing: model.editingGeminiAPIKey,
                            text: $model.geminiAPIKey, prompt: AppStrings.Setup.geminiKeyPrompt, field: .gemini
                        ) { model.editingGeminiAPIKey = true }
                    }
                    keyRow(
                        AppStrings.Setup.apiKeyLabel, note: model.engine == .gemini ? AppStrings.Setup.groqFallback : nil,
                        saved: model.initial.existingAPIKey, editing: model.editingAPIKey,
                        text: $model.apiKey, prompt: AppStrings.Setup.keyPrompt, field: .groq
                    ) { model.editingAPIKey = true }
                }

                Section {
                    Picker(AppStrings.Setup.micLabel, selection: $model.microphoneID) {
                        ForEach(model.microphoneOptions) { Text($0.title).tag($0.id) }
                    }
                    LabeledContent(AppStrings.Setup.levelLabel) {
                        HStack(spacing: 10) {
                            LevelBar(level: model.level)
                                .frame(width: Self.trackWidth, height: 4)
                            Button(action: toggleMicTest) {
                                // As wide as the wider title, so the bar doesn't shift on a tap.
                                ZStack {
                                    Text(AppStrings.Setup.testMic).hidden()
                                    Text(AppStrings.Setup.stopMicTest).hidden()
                                    Text(model.isTestingMic ? AppStrings.Setup.stopMicTest : AppStrings.Setup.testMic)
                                }
                            }
                            .disabled(!model.canTestMic)
                        }
                    }
                    Picker(AppStrings.Setup.keepAudioLabel, selection: $model.retention) {
                        ForEach(AudioRetentionPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(AppStrings.Setup.spellingFixesLabel)
                            Spacer()
                            Text(AppStrings.Setup.spellingFixesSublabel)
                                .foregroundStyle(.secondary)
                        }
                        TextEditor(text: $model.spellingFixes)
                            .font(.body)
                            .scrollContentBackground(.hidden)
                            // With a mouse attached macOS keeps a scrollbar track in view.
                            .scrollIndicators(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel(AppStrings.Setup.spellingFixesLabel)
                            .frame(height: 74)
                            // TextEditor insets its text 5 pt; pull it back onto the row's edge.
                            .padding(.horizontal, -5)
                    }
                }

                if !model.permissionNeeds.isEmpty {
                    Section {
                        ForEach(model.permissionNeeds) { need in
                            LabeledContent {
                                Text(need.status)
                                Button(need.buttonTitle) { resolve(need.kind) }
                            } label: {
                                HStack(spacing: 8) {
                                    Circle().fill(Self.need).frame(width: 8, height: 8)
                                    Text(need.name)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            VStack(alignment: .leading, spacing: 12) {
                if let error = model.saveError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Self.need)
                        Text(error)
                    }
                    .font(.callout)
                }
                HStack(spacing: 10) {
                    Button(AppStrings.Setup.diagnostics, action: openDiagnostics)
                    Text(buildSummary)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(AppStrings.Setup.save, action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.hasChanges)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A saved key as its two ends and Change…; a missing key, or one being
    /// changed, as an empty field (left empty, the saved key stays).
    @ViewBuilder
    private func keyRow(
        _ label: String, note: String?, saved: String, editing: Bool,
        text: Binding<String>, prompt: String, field: KeyField, change: @escaping () -> Void
    ) -> some View {
        if editing {
            SecureField(text: text, prompt: Text(prompt)) {
                Text(label)
                if let note { Text(note) }
            }
            .focused($focusedKey, equals: field)
        } else {
            LabeledContent {
                Text(SavedKey.masked(saved))
                    .foregroundStyle(.secondary)
                Button(AppStrings.Setup.changeKey) {
                    change()
                    DispatchQueue.main.async { focusedKey = field }
                }
            } label: {
                Text(label)
                if let note { Text(note) }
            }
        }
    }
}

/// Continuous input level, in ink: a 4 pt track with its filled part.
private struct LevelBar: View {
    let level: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.12))
                Capsule()
                    .fill(.primary.opacity(0.85))
                    .frame(width: max(proxy.size.height, proxy.size.width * min(1, max(0, level))))
                    .opacity(level > 0.01 ? 1 : 0)
            }
        }
        .accessibilityHidden(true)
    }
}

final class SetupWindow: NSWindow, NSWindowDelegate {
    private let configurationController: SetupConfigurationController
    private let permissionService: PermissionService
    private let enableLiveMicPreview: Bool
    private let form: SetupFormModel
    #if DEBUG
    private var qaPermissionSnapshot: PermissionService.Snapshot?
    private var qaMeterLevel: CGFloat?
    #endif

    private var micPreview: SettingsMicPreview?
    private var previewedMicrophone: String?
    private var observation: Any?
    private var didSave = false

    var onSave: (() -> Void)?
    var onClose: ((Bool) -> Void)?

    init(
        configurationController: SetupConfigurationController = SetupConfigurationController(),
        permissionService: PermissionService = .shared,
        enableLiveMicPreview: Bool = true
    ) {
        self.configurationController = configurationController
        self.permissionService = permissionService
        self.enableLiveMicPreview = enableLiveMicPreview
        form = SetupFormModel(initial: configurationController.makeState())

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = AppStrings.Setup.title
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.moveToActiveSpace]
        delegate = self

        let host = NSHostingController(rootView: SetupForm(
            model: form,
            buildSummary: Self.buildSummary,
            save: { [weak self] in self?.save() },
            openDiagnostics: { [weak self] in self?.openDiagnostics() },
            resolve: { [weak self] kind in self?.resolve(kind) },
            toggleMicTest: { [weak self] in self?.toggleMicTest() }
        ))
        // The window follows the form's height as permission rows come and go.
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host

        // Runs before the change lands, so read the new values on the next turn.
        observation = form.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.followAudioEdits() }
        }
        refreshPermissions()
        layoutIfNeeded()
        center()
    }

    #if DEBUG
    func applyQAOverrides(permissions: PermissionService.Snapshot?, meterLevel: CGFloat?) {
        qaPermissionSnapshot = permissions
        qaMeterLevel = meterLevel
        refreshPermissions()
    }
    #endif

    deinit {
        micPreview?.stop()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        level = .floating
        super.makeKeyAndOrderFront(sender)
        refreshPermissions()
        clearInitialFocusIfKeySaved()
    }

    /// A saved key isn't something to type over by accident: leave nothing focused.
    func clearInitialFocusIfKeySaved() {
        if !form.initial.existingAPIKey.isEmpty {
            makeFirstResponder(nil)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        level = .floating
        refreshPermissions()
    }

    /// A test left running in a window he walked away from keeps the mic on.
    func windowDidResignKey(_ notification: Notification) {
        stopLiveMicPreview()
    }

    func refreshPermissions() {
        #if DEBUG
        let snapshot = qaPermissionSnapshot ?? permissionService.preflight()
        #else
        let snapshot = permissionService.preflight()
        #endif

        var needs: [SetupFormModel.PermissionNeed] = []
        if snapshot.microphone != .authorized {
            needs.append(.init(
                kind: .microphone,
                name: AppStrings.Setup.permissionMicrophone,
                status: AppStrings.Setup.permissionNeeded,
                buttonTitle: snapshot.microphone == .notDetermined
                    ? AppStrings.Setup.grantButton
                    : AppStrings.Setup.privacySettingsButton
            ))
        }
        let axTrusted = snapshot.accessibility == .trusted
        let postGranted = snapshot.postEvent != .denied
        if !axTrusted || !postGranted {
            needs.append(.init(
                kind: .accessibility,
                name: AppStrings.Setup.permissionAccessibility,
                status: axTrusted ? AppStrings.Setup.permissionRetoggleNeeded : AppStrings.Setup.permissionNeeded,
                buttonTitle: AppStrings.Setup.privacySettingsButton
            ))
        }
        if snapshot.listenEvent == .denied {
            needs.append(.init(
                kind: .inputMonitoring,
                name: AppStrings.Setup.permissionInputMonitoring,
                status: AppStrings.Setup.permissionNeeded,
                buttonTitle: AppStrings.Setup.privacySettingsButton
            ))
        }
        if needs != form.permissionNeeds { form.permissionNeeds = needs }

        #if DEBUG
        // QA renders show the Level row as he'd see it, testing when given a level, without a mic.
        if qaPermissionSnapshot != nil {
            form.canTestMic = snapshot.microphone == .authorized
            form.isTestingMic = qaMeterLevel != nil
            form.level = Double(qaMeterLevel ?? 0)
            return
        }
        #endif
        let canTest = snapshot.microphone == .authorized && enableLiveMicPreview
        if form.canTestMic != canTest { form.canTestMic = canTest }
        if !canTest { stopLiveMicPreview() }
    }

    private func followAudioEdits() {
        if form.microphoneID != previewedMicrophone, micPreview != nil {
            startLiveMicPreviewIfAllowed()
        }
    }

    private func toggleMicTest() {
        if micPreview != nil {
            stopLiveMicPreview()
        } else {
            startLiveMicPreviewIfAllowed()
        }
    }

    private func startLiveMicPreviewIfAllowed() {
        #if DEBUG
        if qaPermissionSnapshot != nil { return }
        #endif
        guard enableLiveMicPreview else { return }
        guard permissionService.preflight().microphone == .authorized else {
            stopLiveMicPreview()
            return
        }

        let preview = micPreview ?? SettingsMicPreview()
        preview.onLevel = { [weak self] level in
            guard let form = self?.form, form.isTestingMic, abs(Double(level) - form.level) > 0.015 else { return }
            form.level = Double(level)
        }
        previewedMicrophone = form.microphoneID
        guard preview.start(deviceUID: form.selectedMicrophoneUID) else {
            AppLog.error("settings mic test failed to start", category: .audio)
            stopLiveMicPreview()
            return
        }
        micPreview = preview
        if !form.isTestingMic { form.isTestingMic = true }
        AppLog.metric("settings_mic_test", category: .audio, level: .event, values: ["action": "start"])
    }

    private func stopLiveMicPreview() {
        let wasRunning = micPreview != nil
        micPreview?.stop()
        micPreview = nil
        if form.isTestingMic { form.isTestingMic = false }
        if form.level != 0 { form.level = 0 }
        if wasRunning {
            AppLog.metric("settings_mic_test", category: .audio, level: .event, values: ["action": "stop"])
        }
    }

    private func resolve(_ kind: SetupFormModel.PermissionNeed.Kind) {
        switch kind {
        case .microphone:
            if permissionService.preflightMicrophone() == .notDetermined {
                permissionService.requestMicrophoneAccess { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.refreshPermissions()
                    }
                }
            } else {
                openExternalURL(AppConstants.URLs.microphonePrivacySettings)
            }
        case .accessibility:
            openExternalURL(AppConstants.URLs.accessibilityPrivacySettings)
        case .inputMonitoring:
            openExternalURL(AppConstants.URLs.inputMonitoringPrivacySettings)
        }
    }

    private func openDiagnostics() {
        let journal = AppConstants.Diagnostics.journalFile
        let directory = AppConstants.Diagnostics.diagnosticsDirectory
        level = .normal
        if FileManager.default.fileExists(atPath: journal.path) {
            NSWorkspace.shared.activateFileViewerSelecting([journal])
        } else {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        }
    }

    private func openExternalURL(_ url: URL) {
        level = .normal
        NSWorkspace.shared.open(url)
    }

    private func save() {
        switch configurationController.save(form.saveRequest) {
        case .success:
            didSave = true
            close()
        case .failure(.emptyAPIKey):
            form.saveError = AppStrings.Setup.keyEmpty
        case .failure(.invalidAPIKey):
            form.saveError = AppStrings.Setup.keyInvalid
        case .failure(.emptyGeminiAPIKey):
            form.saveError = AppStrings.Setup.geminiKeyEmpty
        case .failure(.keychainFailure(let message)):
            form.saveError = AppStrings.Setup.keychainError(message)
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopLiveMicPreview()
        if didSave { onSave?() }
        onClose?(didSave)
    }

    private static let buildSummary: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let commit = (info["GitCommit"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !version.isEmpty && !commit.isEmpty && !commit.hasPrefix("$(") {
            return "v\(version) (\(commit))"
        }
        if !version.isEmpty {
            return "v\(version)"
        }
        return ""
    }()
}
