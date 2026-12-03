import AudioToolbox
import Cocoa
import CoreAudio
import os

/// Horizontal native macOS live input level meter matching CallAssist Settings
/// so the user can confirm microphone pickup and tune Input Gain directly.
final class SettingsMicMeterView: NSView {
    private var level: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func setLevel(_ value: CGFloat) {
        let clamped = max(0, min(1, value))
        guard abs(clamped - level) > 0.015 else { return }
        level = clamped
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let segments = 24
        let gap: CGFloat = 3
        let segW = (bounds.width - CGFloat(segments - 1) * gap) / CGFloat(segments)
        let activeCount = Int(round(level * CGFloat(segments)))

        for i in 0..<segments {
            let x = CGFloat(i) * (segW + gap)
            let rect = CGRect(x: x, y: 1, width: max(2, segW), height: bounds.height - 2)
            let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            if i < activeCount {
                let color: NSColor = i >= Int(Double(segments) * 0.85) ? .systemOrange : .systemGreen
                ctx.setFillColor(color.withAlphaComponent(0.88).cgColor)
            } else {
                ctx.setFillColor(NSColor.tertiaryLabelColor.withAlphaComponent(0.26).cgColor)
            }
            ctx.addPath(path)
            ctx.fillPath()
        }
    }
}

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
            // Perceptual dBFS mapping (-52 dB floor -> 0.0, -6 dB peak -> 1.0) so normal
            // desk-distance speech (~-33 dBFS) reads clearly in the green band.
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

/// Rounded native border wrapper for NSTextView scroll containers that adapts cleanly
/// to both Dark and Light Aqua appearance changes.
private final class RoundedTextBoxView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        updateBorderColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColors()
    }

    private func updateBorderColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

final class SetupWindow: NSWindow, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private static let systemDefaultMicToken = "__system_default__"
    private static let contentWidth: CGFloat = 420
    private static let innerWidth: CGFloat = 380

    private let configurationController: SetupConfigurationController
    private let initialState: SetupConfigurationState
    private let permissionService: PermissionService
    private let enableLiveMicPreview: Bool
    #if DEBUG
    private var qaPermissionSnapshot: PermissionService.Snapshot?
    private var qaMeterLevel: CGFloat?
    #endif

    private let apiKeyField = NSSecureTextField()
    private let modelPopup = NSPopUpButton()
    private let micPopup = NSPopUpButton()
    private let micMeter = SettingsMicMeterView()
    private let gainSlider = NSSlider()
    private let gainLabel = NSTextField(labelWithString: "1.0×")
    private let spellingFixesScroll = NSTextView.scrollableTextView()
    private var spellingFixesView: NSTextView { spellingFixesScroll.documentView as! NSTextView }

    private let permissionsDivider = NSBox()
    private let permissionsStack = NSStackView()
    private var micPermRow: NSStackView!
    private let micPermDot = NSView()
    private let micPermStatus = NSTextField(labelWithString: "")
    private let micPermButton = NSButton(title: AppStrings.Setup.grantButton, target: nil, action: nil)

    private var axPermRow: NSStackView!
    private let axPermDot = NSView()
    private let axPermStatus = NSTextField(labelWithString: "")
    private let axPermButton = NSButton(title: AppStrings.Setup.privacySettingsButton, target: nil, action: nil)

    private var inputPermRow: NSStackView!
    private let inputPermDot = NSView()
    private let inputPermStatus = NSTextField(labelWithString: "")
    private let inputPermButton = NSButton(title: AppStrings.Setup.privacySettingsButton, target: nil, action: nil)

    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let diagButton = NSButton(title: AppStrings.Setup.diagnostics, target: nil, action: nil)
    private var saveButton: NSButton?

    private var micPreview: SettingsMicPreview?
    private var didSave = false
    private var isSaving = false

    var onSave: (() -> Void)?
    var onClose: ((Bool) -> Void)?

    init(
        configurationController: SetupConfigurationController = SetupConfigurationController(),
        permissionService: PermissionService = .shared,
        enableLiveMicPreview: Bool = true
    ) {
        self.configurationController = configurationController
        self.initialState = configurationController.makeState()
        self.permissionService = permissionService
        self.enableLiveMicPreview = enableLiveMicPreview

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = AppStrings.Setup.title
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.moveToActiveSpace]
        delegate = self
        buildUI()
        refreshPermissions()
        updateSaveButtonEnabled()
        fitWindowToContent()
        center()
    }

    #if DEBUG
    func applyQAOverrides(permissions: PermissionService.Snapshot?, meterLevel: CGFloat?) {
        qaPermissionSnapshot = permissions
        qaMeterLevel = meterLevel
        refreshPermissions()
        updateSaveButtonEnabled()
        fitWindowToContent()
    }
    #endif

    deinit {
        stopLiveMicPreview()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        level = .floating
        super.makeKeyAndOrderFront(sender)
        refreshPermissions()
        startLiveMicPreviewIfAllowed()
        if initialState.existingAPIKey.isEmpty {
            makeFirstResponder(apiKeyField)
        } else {
            makeFirstResponder(nil)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard !isSaving else { return }
        close()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        level = .floating
        refreshPermissions()
    }

    func controlTextDidChange(_ obj: Notification) {
        updateSaveButtonEnabled()
    }

    func textDidChange(_ notification: Notification) {
        updateSaveButtonEnabled()
    }

    private func buildUI() {
        let container = NSView()
        contentView = container

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: Self.innerWidth)
        ])

        // 1. API Key & Model
        apiKeyField.bezelStyle = .roundedBezel
        apiKeyField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        apiKeyField.placeholderString = "gsk_…"
        apiKeyField.usesSingleLineMode = true
        apiKeyField.lineBreakMode = .byTruncatingTail
        apiKeyField.cell?.wraps = false
        apiKeyField.cell?.isScrollable = true
        apiKeyField.stringValue = initialState.existingAPIKey
        apiKeyField.delegate = self

        let keyHint = NSTextField(labelWithString: AppStrings.Setup.keyHint)
        keyHint.font = .systemFont(ofSize: 10.5)
        keyHint.textColor = .tertiaryLabelColor

        for (index, model) in initialState.modelOptions.enumerated() {
            modelPopup.addItem(withTitle: model.title)
            modelPopup.item(at: index)?.representedObject = model.id
            if model.id == initialState.selectedModelID { modelPopup.selectItem(at: index) }
        }
        modelPopup.target = self
        modelPopup.action = #selector(modelChanged)

        root.addArrangedSubview(makeFieldGroup(title: AppStrings.Setup.apiKeyLabel, views: [apiKeyField, keyHint]))
        root.addArrangedSubview(makeFieldGroup(title: AppStrings.Setup.modelLabel, views: [modelPopup]))

        // 2. Microphone, Live Level Meter & Input Gain
        micPopup.addItem(withTitle: AppStrings.Setup.systemDefaultMic)
        micPopup.item(at: 0)?.representedObject = Self.systemDefaultMicToken
        var selectedMicIndex = 0
        for option in initialState.microphoneOptions {
            let idx = micPopup.numberOfItems
            micPopup.addItem(withTitle: option.title)
            micPopup.item(at: idx)?.representedObject = option.id
            if option.id == initialState.selectedMicrophoneID { selectedMicIndex = idx }
        }
        micPopup.selectItem(at: selectedMicIndex)
        micPopup.target = self
        micPopup.action = #selector(microphoneChanged)

        micMeter.translatesAutoresizingMaskIntoConstraints = false
        micMeter.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let gainTitle = NSTextField(labelWithString: AppStrings.Setup.inputGainLabel)
        gainTitle.font = .systemFont(ofSize: 11.5, weight: .medium)
        gainTitle.textColor = .secondaryLabelColor
        gainTitle.translatesAutoresizingMaskIntoConstraints = false
        gainTitle.widthAnchor.constraint(equalToConstant: 66).isActive = true

        let currentGain = initialState.inputGain
        gainSlider.controlSize = .small
        gainSlider.isContinuous = true
        gainSlider.minValue = 1.0
        gainSlider.maxValue = 5.0
        gainSlider.doubleValue = Double(currentGain)
        gainSlider.target = self
        gainSlider.action = #selector(gainChanged)

        gainLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        gainLabel.textColor = .secondaryLabelColor
        gainLabel.alignment = .right
        gainLabel.stringValue = String(format: "%.1f×", currentGain)
        gainLabel.translatesAutoresizingMaskIntoConstraints = false
        gainLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        let gainRow = NSStackView(views: [gainTitle, gainSlider, gainLabel])
        gainRow.orientation = .horizontal
        gainRow.alignment = .centerY
        gainRow.spacing = 8
        gainRow.translatesAutoresizingMaskIntoConstraints = false

        let audioTuneStack = NSStackView(views: [micMeter, gainRow])
        audioTuneStack.orientation = .vertical
        audioTuneStack.alignment = .leading
        audioTuneStack.spacing = 6
        audioTuneStack.translatesAutoresizingMaskIntoConstraints = false
        micMeter.widthAnchor.constraint(equalTo: audioTuneStack.widthAnchor).isActive = true
        gainRow.widthAnchor.constraint(equalTo: audioTuneStack.widthAnchor).isActive = true

        root.addArrangedSubview(makeFieldGroup(title: AppStrings.Setup.micLabel, views: [micPopup, audioTuneStack]))

        // 3. Spelling Fixes
        spellingFixesView.font = .systemFont(ofSize: 12)
        spellingFixesView.string = initialState.spellingFixes
        spellingFixesView.isRichText = false
        spellingFixesView.isAutomaticSpellingCorrectionEnabled = false
        spellingFixesView.isAutomaticTextReplacementEnabled = false
        spellingFixesView.isAutomaticQuoteSubstitutionEnabled = false
        spellingFixesView.textColor = .labelColor
        spellingFixesView.insertionPointColor = .labelColor
        spellingFixesView.backgroundColor = .textBackgroundColor
        spellingFixesView.textContainerInset = NSSize(width: 6, height: 6)
        spellingFixesView.delegate = self
        spellingFixesScroll.borderType = .noBorder
        spellingFixesScroll.drawsBackground = false
        spellingFixesScroll.translatesAutoresizingMaskIntoConstraints = false

        let spellingFixesBox = RoundedTextBoxView()
        spellingFixesBox.translatesAutoresizingMaskIntoConstraints = false
        spellingFixesBox.addSubview(spellingFixesScroll)
        NSLayoutConstraint.activate([
            spellingFixesBox.heightAnchor.constraint(equalToConstant: 82),
            spellingFixesScroll.topAnchor.constraint(equalTo: spellingFixesBox.topAnchor),
            spellingFixesScroll.leadingAnchor.constraint(equalTo: spellingFixesBox.leadingAnchor),
            spellingFixesScroll.trailingAnchor.constraint(equalTo: spellingFixesBox.trailingAnchor),
            spellingFixesScroll.bottomAnchor.constraint(equalTo: spellingFixesBox.bottomAnchor)
        ])

        let spellingFixesHint = NSTextField(labelWithString: AppStrings.Setup.spellingFixesHint)
        spellingFixesHint.font = .systemFont(ofSize: 10.5)
        spellingFixesHint.textColor = .tertiaryLabelColor

        root.addArrangedSubview(
            makeFieldGroup(title: AppStrings.Setup.spellingFixesLabel, views: [spellingFixesBox, spellingFixesHint])
        )

        // 4. Permissions — shown ONLY when a permission is missing or needs re-toggling
        permissionsDivider.boxType = .separator
        permissionsDivider.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(permissionsDivider)

        micPermButton.bezelStyle = .rounded
        micPermButton.controlSize = .small
        micPermButton.target = self
        micPermButton.action = #selector(grantMicrophoneTapped)

        axPermButton.bezelStyle = .rounded
        axPermButton.controlSize = .small
        axPermButton.target = self
        axPermButton.action = #selector(openAccessibilityPrivacyTapped)

        inputPermButton.bezelStyle = .rounded
        inputPermButton.controlSize = .small
        inputPermButton.target = self
        inputPermButton.action = #selector(openInputMonitoringPrivacyTapped)

        permissionsStack.orientation = .vertical
        permissionsStack.alignment = .leading
        permissionsStack.spacing = 7
        permissionsStack.translatesAutoresizingMaskIntoConstraints = false

        micPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionMicrophone,
            dot: micPermDot,
            status: micPermStatus,
            button: micPermButton
        )
        axPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionAccessibility,
            dot: axPermDot,
            status: axPermStatus,
            button: axPermButton
        )
        inputPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionInputMonitoring,
            dot: inputPermDot,
            status: inputPermStatus,
            button: inputPermButton
        )
        for row in [micPermRow!, axPermRow!, inputPermRow!] {
            permissionsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: permissionsStack.widthAnchor).isActive = true
        }
        root.addArrangedSubview(permissionsStack)

        // 5. Inline validation feedback (hidden until needed)
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .systemOrange
        statusLabel.isHidden = true
        root.addArrangedSubview(statusLabel)

        // 6. Footer bar — Diagnostics + Build version on left, primary Save on right
        diagButton.bezelStyle = .rounded
        diagButton.target = self
        diagButton.action = #selector(openDiagnosticsTapped)

        let buildLabel = NSTextField(labelWithString: Self.buildSummary)
        buildLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        buildLabel.textColor = .tertiaryLabelColor

        let saveButton = NSButton(title: AppStrings.Setup.save, target: self, action: #selector(save))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.setContentHuggingPriority(.required, for: .horizontal)
        self.saveButton = saveButton

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let footerRow = NSStackView(views: [diagButton, buildLabel, spacer, saveButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10
        root.addArrangedSubview(footerRow)

        for view in root.arrangedSubviews {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
    }

    private func makeFieldGroup(title: String, views: [NSView]) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor

        let stack = NSStackView(views: [label] + views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5

        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func makePermissionRow(
        name: String,
        dot: NSView,
        status: NSTextField,
        button: NSButton
    ) -> NSStackView {
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.widthAnchor.constraint(equalToConstant: 108).isActive = true

        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [dot, nameLabel, status, spacer, button])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private var hasChanges: Bool {
        let trimmedKey = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if initialState.existingAPIKey.isEmpty {
            return !trimmedKey.isEmpty
        }
        let selectedModel = (modelPopup.selectedItem?.representedObject as? String) ?? Config.DefaultValue.model
        let selectedMic = selectedMicrophoneUID()
        let currentGain = Float(gainSlider.doubleValue)
        let trimmedFixes = spellingFixesView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialFixes = initialState.spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)

        return trimmedKey != initialState.existingAPIKey
            || selectedModel != initialState.selectedModelID
            || selectedMic != initialState.selectedMicrophoneID
            || abs(currentGain - initialState.inputGain) >= 0.05
            || trimmedFixes != initialFixes
    }

    private func updateSaveButtonEnabled() {
        saveButton?.isEnabled = !isSaving && hasChanges
    }

    func refreshPermissions() {
        #if DEBUG
        let snapshot = qaPermissionSnapshot ?? permissionService.preflight()
        #else
        let snapshot = permissionService.preflight()
        #endif

        let micOK = snapshot.microphone == .authorized
        micPermDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        micPermStatus.stringValue = AppStrings.Setup.permissionNeeded
        micPermButton.title = snapshot.microphone == .notDetermined
            ? AppStrings.Setup.grantButton
            : AppStrings.Setup.privacySettingsButton
        micPermRow.isHidden = micOK

        let axTrusted = snapshot.accessibility == .trusted
        let postGranted = snapshot.postEvent != .denied
        let axOK = axTrusted && postGranted
        axPermDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        axPermStatus.stringValue = (axTrusted && !postGranted)
            ? AppStrings.Setup.permissionRetoggleNeeded
            : AppStrings.Setup.permissionNeeded
        axPermRow.isHidden = axOK

        let inputOK = snapshot.listenEvent != .denied
        inputPermDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        inputPermStatus.stringValue = AppStrings.Setup.permissionNeeded
        inputPermRow.isHidden = inputOK

        let anyMissing = !micOK || !axOK || !inputOK
        permissionsDivider.isHidden = !anyMissing
        permissionsStack.isHidden = !anyMissing

        #if DEBUG
        if let qaMeterLevel {
            stopLiveMicPreview()
            micMeter.setLevel(qaMeterLevel)
        }
        #endif

        fitWindowToContent()
    }

    private func startLiveMicPreviewIfAllowed() {
        #if DEBUG
        if let qaMeterLevel {
            micMeter.setLevel(qaMeterLevel)
            return
        }
        #endif
        guard enableLiveMicPreview else { return }
        let snapshot = permissionService.preflight()
        guard snapshot.microphone == .authorized else {
            stopLiveMicPreview()
            micMeter.setLevel(0)
            return
        }

        let preview = micPreview ?? SettingsMicPreview()
        preview.onLevel = { [weak self] level in
            self?.micMeter.setLevel(level)
        }
        preview.start(deviceUID: selectedMicrophoneUID(), inputGain: Float(gainSlider.doubleValue))
        micPreview = preview
    }

    private func stopLiveMicPreview() {
        micPreview?.stop()
        micPreview = nil
        micMeter.setLevel(0)
    }

    private func selectedMicrophoneUID() -> String? {
        (micPopup.selectedItem?.representedObject as? String).flatMap {
            $0 == Self.systemDefaultMicToken ? nil : $0
        }
    }

    private func fitWindowToContent() {
        guard let content = contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fitH = ceil(content.fittingSize.height)
        if fitH > 200 {
            setContentSize(NSSize(width: Self.contentWidth, height: fitH))
        }
    }

    @objc private func modelChanged() {
        updateSaveButtonEnabled()
    }

    @objc private func microphoneChanged() {
        startLiveMicPreviewIfAllowed()
        updateSaveButtonEnabled()
    }

    @objc private func gainChanged() {
        let gain = Float(gainSlider.doubleValue)
        gainLabel.stringValue = String(format: "%.1f×", gain)
        micPreview?.inputGain = gain
        updateSaveButtonEnabled()
    }

    @objc private func grantMicrophoneTapped() {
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
    }

    @objc private func openAccessibilityPrivacyTapped() {
        openExternalURL(AppConstants.URLs.accessibilityPrivacySettings)
    }

    @objc private func openInputMonitoringPrivacyTapped() {
        openExternalURL(AppConstants.URLs.inputMonitoringPrivacySettings)
    }

    @objc private func openDiagnosticsTapped() {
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

    @objc private func save() {
        guard !isSaving else { return }
        let request = SetupSaveRequest(
            apiKey: apiKeyField.stringValue,
            selectedModelID: (modelPopup.selectedItem?.representedObject as? String) ?? Config.DefaultValue.model,
            selectedMicrophoneID: selectedMicrophoneUID(),
            inputGain: Float(gainSlider.doubleValue),
            spellingFixes: spellingFixesView.string
        )

        isSaving = true
        saveButton?.isEnabled = false
        saveButton?.title = AppStrings.Setup.checking
        showStatus(AppStrings.Setup.validating, isError: false)

        configurationController.save(request) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSaving = false
                self.saveButton?.title = AppStrings.Setup.save
                self.updateSaveButtonEnabled()

                switch result {
                case .success:
                    self.didSave = true
                    self.close()
                case .failure(.emptyAPIKey):
                    self.showStatus(AppStrings.Setup.keyEmpty, isError: true)
                case .failure(.invalidAPIKey):
                    self.showStatus(AppStrings.Setup.keyInvalid, isError: true)
                case .failure(.keychainFailure(let message)):
                    self.showStatus(AppStrings.Setup.keychainError(message), isError: true)
                case .failure(.remoteInvalidKey):
                    self.showStatus(AppStrings.Setup.keyRejected, isError: true)
                case .failure(.remoteAccountRestricted):
                    self.showStatus(AppStrings.Setup.accountRestricted, isError: true)
                case .failure(.remoteModelUnavailable):
                    self.showStatus(AppStrings.Setup.modelUnavailable, isError: true)
                case .failure(.remoteValidationFailed(let message)):
                    self.showStatus(AppStrings.Setup.validationFailed(message), isError: true)
                }
            }
        }
    }

    private func showStatus(_ text: String, isError: Bool) {
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .systemOrange : .secondaryLabelColor
        statusLabel.isHidden = text.isEmpty
        fitWindowToContent()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isSaving else { return true }
        showStatus(AppStrings.Setup.validating, isError: false)
        return false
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
