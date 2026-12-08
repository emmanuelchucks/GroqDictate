import AudioToolbox
import Cocoa
import CoreAudio
import GroqDictateCore
import os
import SwiftUI

/// Lightweight AudioQueue input sampler used only while Settings is open.
private final class SettingsMicPreview {
    var onLevel: ((CGFloat) -> Void)?

    private let gainLock = OSAllocatedUnfairLock(initialState: Float(1.0))
    private var audioQueue: AudioQueueRef?
    private var retainedOwner: Unmanaged<SettingsMicPreview>?

    var inputGain: Float {
        get { gainLock.withLock { $0 } }
        set { gainLock.withLock { $0 = max(1.0, newValue) } }
    }

    deinit {
        stop()
    }

    func start(deviceUID: String?, inputGain: Float) {
        stop()
        self.inputGain = inputGain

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
            return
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
        }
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
            let gain = inputGain
            var sumSq: Float = 0
            for i in 0..<sampleCount {
                let raw = Float(samples[i]) / 32768.0
                let scaled = max(-1, min(1, gain > 1.0 ? raw * gain : raw))
                sumSq += scaled * scaled
            }
            let rms = sqrt(sumSq / Float(sampleCount))
            let db = rms > 1e-6 ? 20.0 * log10(Double(rms)) : -100.0
            let level = CGFloat(max(0.0, min(1.0, (db + 52.0) / 46.0)))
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
    let modelOptions: [Option]
    let microphoneOptions: [Option]

    @Published var apiKey: String
    @Published var modelID: String
    @Published var microphoneID: String
    @Published var inputGain: Double
    @Published var retention: AudioRetentionPolicy
    @Published var spellingFixes: String
    @Published var level: Double = 0
    @Published var permissionNeeds: [PermissionNeed] = []
    @Published var saveError: String?

    init(initial: SetupConfigurationState) {
        self.initial = initial
        modelOptions = initial.modelOptions.map { Option(id: $0.id, title: $0.title) }
        microphoneOptions = [Option(id: Self.systemDefaultMicrophone, title: AppStrings.Setup.systemDefaultMic)]
            + initial.microphoneOptions.compactMap { option in
                option.id.map { Option(id: $0, title: option.title) }
            }
        apiKey = initial.existingAPIKey
        modelID = initial.selectedModelID
        microphoneID = initial.selectedMicrophoneID ?? Self.systemDefaultMicrophone
        inputGain = Double(initial.inputGain)
        retention = initial.audioRetention
        spellingFixes = initial.spellingFixes
    }

    var selectedMicrophoneUID: String? {
        microphoneID == Self.systemDefaultMicrophone ? nil : microphoneID
    }

    var hasChanges: Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if initial.existingAPIKey.isEmpty { return !key.isEmpty }
        return key != initial.existingAPIKey
            || modelID != initial.selectedModelID
            || selectedMicrophoneUID != initial.selectedMicrophoneID
            || abs(Float(inputGain) - initial.inputGain) >= 0.05
            || retention != initial.audioRetention
            || spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)
                != initial.spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var saveRequest: SetupSaveRequest {
        SetupSaveRequest(
            apiKey: apiKey,
            selectedModelID: modelID,
            selectedMicrophoneID: selectedMicrophoneUID,
            inputGain: Float(inputGain),
            spellingFixes: spellingFixes,
            audioRetention: retention
        )
    }
}

/// A Settings section: rows on a plain filled card. Not the system's grouped
/// Form, whose section outline is a half-point line that at standard
/// resolution (the Mac mini's 1080p monitor, dark mode) draws on only the
/// bottom and right edges. A fill has no such failure at any display scale.
/// Same card as Call Assist's Settings, so the two windows stay siblings.
private struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, 10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct SettingsRow<Label: View, Value: View>: View {
    @ViewBuilder var label: Label
    @ViewBuilder var value: Value

    init(@ViewBuilder label: () -> Label, @ViewBuilder value: () -> Value) {
        self.label = label()
        self.value = value()
    }

    var body: some View {
        HStack(spacing: 12) {
            label
            Spacer(minLength: 0)
            value
        }
        .frame(minHeight: 36)
    }
}

extension SettingsRow where Label == Text {
    init(_ title: String, @ViewBuilder value: () -> Value) {
        self.init(label: { Text(title) }, value: value)
    }
}

/// The Settings form: stock controls in rows, one level of grouping. The only
/// drawn parts are the cards, the level bar and the amber dot.
private struct SetupForm: View {
    @ObservedObject var model: SetupFormModel
    let buildSummary: String
    let save: () -> Void
    let openDiagnostics: () -> Void
    let resolve: (SetupFormModel.PermissionNeed.Kind) -> Void

    private static let width: CGFloat = 440
    private static let trackWidth: CGFloat = 170
    private static let valueWidth: CGFloat = 36

    private static let need = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 178.0 / 255.0, blue: 36.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 224.0 / 255.0, green: 142.0 / 255.0, blue: 0, alpha: 1)
    })

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                SettingsGroup {
                    SettingsRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppStrings.Setup.apiKeyLabel)
                            Text(AppStrings.Setup.keyHint)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .padding(.vertical, 7)
                    } value: {
                        SecureField("", text: $model.apiKey, prompt: Text(AppStrings.Setup.keyPrompt))
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel(AppStrings.Setup.apiKeyLabel)
                    }
                    Divider()
                    SettingsRow(AppStrings.Setup.modelLabel) {
                        menu(AppStrings.Setup.modelLabel, selection: $model.modelID) {
                            ForEach(model.modelOptions) { Text($0.title).tag($0.id) }
                        }
                    }
                }

                SettingsGroup {
                    SettingsRow(AppStrings.Setup.micLabel) {
                        menu(AppStrings.Setup.micLabel, selection: $model.microphoneID) {
                            ForEach(model.microphoneOptions) { Text($0.title).tag($0.id) }
                        }
                    }
                    Divider()
                    SettingsRow(AppStrings.Setup.levelLabel) {
                        LevelBar(level: model.level)
                            .frame(width: Self.trackWidth + 8 + Self.valueWidth, height: 4)
                    }
                    Divider()
                    SettingsRow(AppStrings.Setup.inputGainLabel) {
                        HStack(spacing: 8) {
                            Slider(value: $model.inputGain, in: 1...5)
                                .labelsHidden()
                                .frame(width: Self.trackWidth)
                            Text(String(format: "%.1f×", model.inputGain))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: Self.valueWidth, alignment: .trailing)
                        }
                    }
                    Divider()
                    SettingsRow(AppStrings.Setup.keepAudioLabel) {
                        menu(AppStrings.Setup.keepAudioLabel, selection: $model.retention) {
                            ForEach(AudioRetentionPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                }

                SettingsGroup {
                    SettingsRow(AppStrings.Setup.spellingFixesLabel) {
                        Text(AppStrings.Setup.spellingFixesSublabel)
                            .foregroundStyle(.secondary)
                    }
                    TextEditor(text: $model.spellingFixes)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel(AppStrings.Setup.spellingFixesLabel)
                        .frame(height: 74)
                        // TextEditor insets its text 5 pt; pull it back onto the row's edge.
                        .padding(.horizontal, -5)
                        .padding(.bottom, 8)
                }

                if !model.permissionNeeds.isEmpty {
                    SettingsGroup {
                        ForEach(Array(model.permissionNeeds.enumerated()), id: \.element.id) { index, need in
                            if index > 0 { Divider() }
                            SettingsRow {
                                HStack(spacing: 8) {
                                    Circle().fill(Self.need).frame(width: 8, height: 8)
                                    Text(need.name)
                                }
                            } value: {
                                HStack(spacing: 10) {
                                    Text(need.status).foregroundStyle(.secondary)
                                    Button(need.buttonTitle) { resolve(need.kind) }
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)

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

    /// A pop-up showing its value as plain text with the system's chevron.
    private func menu<Value: Hashable, Options: View>(
        _ title: String,
        selection: Binding<Value>,
        @ViewBuilder options: () -> Options
    ) -> some View {
        Picker(title, selection: selection, content: options)
            .labelsHidden()
            .pickerStyle(.menu)
            .buttonStyle(.borderless)
            .fixedSize()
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
    private var previewedGain: Double?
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
            resolve: { [weak self] kind in self?.resolve(kind) }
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
        startLiveMicPreviewIfAllowed()
        // A saved key isn't something to type over by accident: leave nothing focused.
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
        if let qaMeterLevel {
            stopLiveMicPreview()
            form.level = Double(qaMeterLevel)
        }
        #endif
    }

    private func followAudioEdits() {
        if form.inputGain != previewedGain {
            previewedGain = form.inputGain
            micPreview?.inputGain = Float(form.inputGain)
        }
        if form.microphoneID != previewedMicrophone, micPreview != nil {
            startLiveMicPreviewIfAllowed()
        }
    }

    private func startLiveMicPreviewIfAllowed() {
        #if DEBUG
        if qaMeterLevel != nil { return }
        #endif
        guard enableLiveMicPreview else { return }
        guard permissionService.preflight().microphone == .authorized else {
            stopLiveMicPreview()
            return
        }

        let preview = micPreview ?? SettingsMicPreview()
        preview.onLevel = { [weak self] level in
            guard let form = self?.form, abs(Double(level) - form.level) > 0.015 else { return }
            form.level = Double(level)
        }
        previewedMicrophone = form.microphoneID
        previewedGain = form.inputGain
        preview.start(deviceUID: form.selectedMicrophoneUID, inputGain: Float(form.inputGain))
        micPreview = preview
    }

    private func stopLiveMicPreview() {
        micPreview?.stop()
        micPreview = nil
        if form.level != 0 { form.level = 0 }
    }

    private func resolve(_ kind: SetupFormModel.PermissionNeed.Kind) {
        switch kind {
        case .microphone:
            if permissionService.preflightMicrophone() == .notDetermined {
                permissionService.requestMicrophoneAccess { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.refreshPermissions()
                        self?.startLiveMicPreviewIfAllowed()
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
