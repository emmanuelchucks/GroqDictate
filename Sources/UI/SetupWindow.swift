import AudioToolbox
import Cocoa
import CoreAudio
import GroqDictateCore
import os

private enum EmberSettingsPalette {
    static func needColor(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return NSColor(srgbRed: 255.0 / 255.0, green: 178.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 224.0 / 255.0, green: 142.0 / 255.0, blue: 0.0 / 255.0, alpha: 1.0)
    }
}

/// Monochrome 4pt continuous input level bar matching macOS grouped settings.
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
        NSSize(width: NSView.noIntrinsicMetric, height: 4)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = rect.height / 2.0

        ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.12).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()

        if level > 0.01 {
            let fillW = max(rect.height, rect.width * level)
            let fillRect = CGRect(x: 0, y: 0, width: min(rect.width, fillW), height: rect.height)
            ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.85).cgColor)
            ctx.addPath(CGPath(roundedRect: fillRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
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

/// Adaptive rounded group card matching standard macOS System Settings sections.
private final class SettingsGroupCard: NSView {
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        layer?.masksToBounds = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    func addRow(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    func addDivider() -> NSView {
        let divider = AdaptiveSeparatorView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return divider
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

private final class AdaptiveSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        updateColor()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Adaptive amber dot used only on permission rows that need attention.
private final class AttentionDotView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        updateColor()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        layer?.backgroundColor = EmberSettingsPalette.needColor(for: effectiveAppearance).cgColor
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
    private static let contentWidth: CGFloat = 440
    private static let innerWidth: CGFloat = 408
    private static let labelColumnWidth: CGFloat = 114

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
    private let retentionPopup = NSPopUpButton()
    private let spellingFixesScroll = NSTextView.scrollableTextView()
    private var spellingFixesView: NSTextView { spellingFixesScroll.documentView as! NSTextView }

    private let permissionsCard = SettingsGroupCard()
    private var micPermRow: NSView!
    private var micAxDivider: NSView!
    private let micPermStatus = NSTextField(labelWithString: "")
    private let micPermButton = NSButton(title: AppStrings.Setup.grantButton, target: nil, action: nil)

    private var axPermRow: NSView!
    private var axInputDivider: NSView!
    private let axPermStatus = NSTextField(labelWithString: "")
    private let axPermButton = NSButton(title: AppStrings.Setup.privacySettingsButton, target: nil, action: nil)

    private var inputPermRow: NSView!
    private let inputPermStatus = NSTextField(labelWithString: "")
    private let inputPermButton = NSButton(title: AppStrings.Setup.privacySettingsButton, target: nil, action: nil)

    private let statusRow = NSStackView()
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let diagButton = NSButton(title: AppStrings.Setup.diagnostics, target: nil, action: nil)
    private var saveButton: NSButton?

    private var micPreview: SettingsMicPreview?
    private var didSave = false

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
            root.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: Self.innerWidth)
        ])

        // Group 1: API Key & Model
        apiKeyField.bezelStyle = .roundedBezel
        apiKeyField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        apiKeyField.placeholderString = "gsk_…"
        apiKeyField.usesSingleLineMode = true
        apiKeyField.lineBreakMode = .byTruncatingTail
        apiKeyField.cell?.wraps = false
        apiKeyField.cell?.isScrollable = true
        apiKeyField.stringValue = initialState.existingAPIKey
        apiKeyField.delegate = self

        for (index, model) in initialState.modelOptions.enumerated() {
            modelPopup.addItem(withTitle: model.title)
            modelPopup.item(at: index)?.representedObject = model.id
            if model.id == initialState.selectedModelID { modelPopup.selectItem(at: index) }
        }
        modelPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        modelPopup.target = self
        modelPopup.action = #selector(modelChanged)

        let apiCard = SettingsGroupCard()
        apiCard.addRow(makeLabeledRow(
            title: AppStrings.Setup.apiKeyLabel,
            control: apiKeyField,
            subtitle: AppStrings.Setup.keyHint
        ))
        _ = apiCard.addDivider()
        apiCard.addRow(makeLabeledRow(title: AppStrings.Setup.modelLabel, control: modelPopup))
        root.addArrangedSubview(apiCard)

        // Group 2: Microphone, Level & Input Gain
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
        micPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        micPopup.target = self
        micPopup.action = #selector(microphoneChanged)

        micMeter.translatesAutoresizingMaskIntoConstraints = false
        micMeter.heightAnchor.constraint(equalToConstant: 4).isActive = true

        let currentGain = initialState.inputGain
        gainSlider.controlSize = .small
        gainSlider.isContinuous = true
        gainSlider.minValue = 1.0
        gainSlider.maxValue = 5.0
        gainSlider.doubleValue = Double(currentGain)
        gainSlider.target = self
        gainSlider.action = #selector(gainChanged)

        gainLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        gainLabel.textColor = .secondaryLabelColor
        gainLabel.alignment = .right
        gainLabel.stringValue = String(format: "%.1f×", currentGain)
        gainLabel.translatesAutoresizingMaskIntoConstraints = false
        gainLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        let gainControl = NSStackView(views: [gainSlider, gainLabel])
        gainControl.orientation = .horizontal
        gainControl.alignment = .centerY
        gainControl.spacing = 8
        gainControl.translatesAutoresizingMaskIntoConstraints = false

        for (index, policy) in AudioRetentionPolicy.allCases.enumerated() {
            retentionPopup.addItem(withTitle: policy.title)
            retentionPopup.item(at: index)?.representedObject = policy.rawValue
            if policy == initialState.audioRetention { retentionPopup.selectItem(at: index) }
        }
        retentionPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        retentionPopup.target = self
        retentionPopup.action = #selector(retentionChanged)

        let audioCard = SettingsGroupCard()
        audioCard.addRow(makeLabeledRow(title: AppStrings.Setup.micLabel, control: micPopup))
        _ = audioCard.addDivider()
        audioCard.addRow(makeLabeledRow(title: AppStrings.Setup.levelLabel, control: micMeter))
        _ = audioCard.addDivider()
        audioCard.addRow(makeLabeledRow(title: AppStrings.Setup.inputGainLabel, control: gainControl))
        _ = audioCard.addDivider()
        audioCard.addRow(makeLabeledRow(title: AppStrings.Setup.keepAudioLabel, control: retentionPopup))
        root.addArrangedSubview(audioCard)

        // Group 3: Spelling Fixes
        spellingFixesView.font = .systemFont(ofSize: 12.5)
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
            spellingFixesBox.heightAnchor.constraint(equalToConstant: 78),
            spellingFixesScroll.topAnchor.constraint(equalTo: spellingFixesBox.topAnchor),
            spellingFixesScroll.leadingAnchor.constraint(equalTo: spellingFixesBox.leadingAnchor),
            spellingFixesScroll.trailingAnchor.constraint(equalTo: spellingFixesBox.trailingAnchor),
            spellingFixesScroll.bottomAnchor.constraint(equalTo: spellingFixesBox.bottomAnchor)
        ])

        let fixesTitle = NSTextField(labelWithString: AppStrings.Setup.spellingFixesLabel)
        fixesTitle.font = .systemFont(ofSize: 13)
        fixesTitle.textColor = .labelColor

        let fixesSub = NSTextField(labelWithString: AppStrings.Setup.spellingFixesSublabel)
        fixesSub.font = .systemFont(ofSize: 12)
        fixesSub.textColor = .secondaryLabelColor

        let fixesHeaderSpacer = NSView()
        fixesHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let fixesHeader = NSStackView(views: [fixesTitle, fixesHeaderSpacer, fixesSub])
        fixesHeader.orientation = .horizontal
        fixesHeader.alignment = .centerY
        fixesHeader.translatesAutoresizingMaskIntoConstraints = false

        let fixesRow = NSView()
        let fixesStack = NSStackView(views: [fixesHeader, spellingFixesBox])
        fixesStack.orientation = .vertical
        fixesStack.alignment = .leading
        fixesStack.spacing = 7
        fixesStack.translatesAutoresizingMaskIntoConstraints = false
        fixesRow.addSubview(fixesStack)
        NSLayoutConstraint.activate([
            fixesStack.topAnchor.constraint(equalTo: fixesRow.topAnchor, constant: 9),
            fixesStack.leadingAnchor.constraint(equalTo: fixesRow.leadingAnchor, constant: 12),
            fixesStack.trailingAnchor.constraint(equalTo: fixesRow.trailingAnchor, constant: -12),
            fixesStack.bottomAnchor.constraint(equalTo: fixesRow.bottomAnchor, constant: -10),
            fixesHeader.widthAnchor.constraint(equalTo: fixesStack.widthAnchor),
            spellingFixesBox.widthAnchor.constraint(equalTo: fixesStack.widthAnchor)
        ])

        let fixesCard = SettingsGroupCard()
        fixesCard.addRow(fixesRow)
        root.addArrangedSubview(fixesCard)

        // Group 4: Permissions — shown ONLY when a permission is missing or needs re-toggling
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

        micPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionMicrophone,
            status: micPermStatus,
            button: micPermButton
        )
        axPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionAccessibility,
            status: axPermStatus,
            button: axPermButton
        )
        inputPermRow = makePermissionRow(
            name: AppStrings.Setup.permissionInputMonitoring,
            status: inputPermStatus,
            button: inputPermButton
        )

        permissionsCard.addRow(micPermRow)
        micAxDivider = permissionsCard.addDivider()
        permissionsCard.addRow(axPermRow)
        axInputDivider = permissionsCard.addDivider()
        permissionsCard.addRow(inputPermRow)
        root.addArrangedSubview(permissionsCard)

        // Inline validation feedback (amber symbol + label text; hidden until needed)
        if let warnImg = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            statusIcon.image = warnImg.withSymbolConfiguration(cfg)
        }
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusIcon.widthAnchor.constraint(equalToConstant: 14),
            statusIcon.heightAnchor.constraint(equalToConstant: 14)
        ])

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .labelColor

        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 6
        statusRow.addArrangedSubview(statusIcon)
        statusRow.addArrangedSubview(statusLabel)
        statusRow.isHidden = true
        root.addArrangedSubview(statusRow)

        // Footer bar — Diagnostics + Build version on left, primary Save on right
        diagButton.bezelStyle = .rounded
        diagButton.target = self
        diagButton.action = #selector(openDiagnosticsTapped)

        let buildLabel = NSTextField(labelWithString: Self.buildSummary)
        buildLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        buildLabel.textColor = .secondaryLabelColor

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

    private func makeLabeledRow(title: String, control: NSView, subtitle: String? = nil) -> NSView {
        let row = NSView()
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: Self.labelColumnWidth).isActive = true

        control.translatesAutoresizingMaskIntoConstraints = false

        let topLine = NSStackView(views: [label, control])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.spacing = 10
        topLine.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 5
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addArrangedSubview(topLine)
        topLine.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true

        if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = .systemFont(ofSize: 11.5)
            sub.textColor = .secondaryLabelColor
            wrapper.addArrangedSubview(sub)
        }

        row.addSubview(wrapper)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 38),
            wrapper.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
            wrapper.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            wrapper.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            wrapper.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8)
        ])
        return row
    }

    private func makePermissionRow(
        name: String,
        status: NSTextField,
        button: NSButton
    ) -> NSView {
        let row = NSView()
        let dot = AttentionDotView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13)
        nameLabel.textColor = .labelColor

        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [dot, nameLabel, spacer, status, button])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 38),
            stack.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -7)
        ])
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
        let selectedRetention = selectedAudioRetention()
        let trimmedFixes = spellingFixesView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialFixes = initialState.spellingFixes.trimmingCharacters(in: .whitespacesAndNewlines)

        return trimmedKey != initialState.existingAPIKey
            || selectedModel != initialState.selectedModelID
            || selectedMic != initialState.selectedMicrophoneID
            || abs(currentGain - initialState.inputGain) >= 0.05
            || selectedRetention != initialState.audioRetention
            || trimmedFixes != initialFixes
    }

    private func updateSaveButtonEnabled() {
        saveButton?.isEnabled = hasChanges
    }

    func refreshPermissions() {
        #if DEBUG
        let snapshot = qaPermissionSnapshot ?? permissionService.preflight()
        #else
        let snapshot = permissionService.preflight()
        #endif

        let micOK = snapshot.microphone == .authorized
        micPermStatus.stringValue = AppStrings.Setup.permissionNeeded
        micPermButton.title = snapshot.microphone == .notDetermined
            ? AppStrings.Setup.grantButton
            : AppStrings.Setup.privacySettingsButton
        micPermRow.isHidden = micOK

        let axTrusted = snapshot.accessibility == .trusted
        let postGranted = snapshot.postEvent != .denied
        let axOK = axTrusted && postGranted
        axPermStatus.stringValue = (axTrusted && !postGranted)
            ? AppStrings.Setup.permissionRetoggleNeeded
            : AppStrings.Setup.permissionNeeded
        axPermRow.isHidden = axOK

        let inputOK = snapshot.listenEvent != .denied
        inputPermStatus.stringValue = AppStrings.Setup.permissionNeeded
        inputPermRow.isHidden = inputOK

        micAxDivider.isHidden = micOK || (axOK && inputOK)
        axInputDivider.isHidden = axOK || inputOK

        let anyMissing = !micOK || !axOK || !inputOK
        permissionsCard.isHidden = !anyMissing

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

    private func selectedAudioRetention() -> AudioRetentionPolicy {
        AudioRetentionPolicy.resolved(retentionPopup.selectedItem?.representedObject as? String)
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

    @objc private func retentionChanged() {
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
        let request = SetupSaveRequest(
            apiKey: apiKeyField.stringValue,
            selectedModelID: (modelPopup.selectedItem?.representedObject as? String) ?? Config.DefaultValue.model,
            selectedMicrophoneID: selectedMicrophoneUID(),
            inputGain: Float(gainSlider.doubleValue),
            spellingFixes: spellingFixesView.string,
            audioRetention: selectedAudioRetention()
        )

        switch configurationController.save(request) {
        case .success:
            didSave = true
            close()
        case .failure(.emptyAPIKey):
            showStatus(AppStrings.Setup.keyEmpty, isError: true)
        case .failure(.invalidAPIKey):
            showStatus(AppStrings.Setup.keyInvalid, isError: true)
        case .failure(.keychainFailure(let message)):
            showStatus(AppStrings.Setup.keychainError(message), isError: true)
        }
    }

    private func showStatus(_ text: String, isError: Bool) {
        statusIcon.contentTintColor = EmberSettingsPalette.needColor(for: effectiveAppearance)
        statusIcon.isHidden = !isError
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .labelColor : .secondaryLabelColor
        statusRow.isHidden = text.isEmpty
        fitWindowToContent()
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
