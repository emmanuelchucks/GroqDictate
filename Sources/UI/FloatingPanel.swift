import Cocoa
import GroqDictateCore
import QuartzCore

private enum EmberHUDPalette {
    static let background = NSColor(srgbRed: 16.0 / 255.0, green: 14.0 / 255.0, blue: 13.0 / 255.0, alpha: 0.97)
    static let ink = NSColor(srgbRed: 243.0 / 255.0, green: 239.0 / 255.0, blue: 234.0 / 255.0, alpha: 1.0)
    static let inkSecondary = ink.withAlphaComponent(0.62)
    static let inkTertiary = ink.withAlphaComponent(0.38)
    static let border = ink.withAlphaComponent(0.12)
    static let live = NSColor(srgbRed: 244.0 / 255.0, green: 76.0 / 255.0, blue: 0.0 / 255.0, alpha: 1.0)
    static let need = NSColor(srgbRed: 255.0 / 255.0, green: 178.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
    static let buttonHover = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
}

final class FloatingPanel: NSPanel {
    let waveformView: WaveformView

    private static let panelSize = NSSize(width: 320, height: 86)
    private static let topScreenInset: CGFloat = 40

    init() {
        waveformView = WaveformView(frame: NSRect(origin: .zero, size: Self.panelSize))
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        contentView = waveformView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show() {
        if !isVisible, let screen = NSScreen.main {
            let vis = screen.visibleFrame
            let x = round(vis.midX - Self.panelSize.width / 2)
            let y = round(vis.maxY - Self.topScreenInset - Self.panelSize.height)
            setFrame(NSRect(x: x, y: y, width: Self.panelSize.width, height: Self.panelSize.height), display: true)
        }
        alphaValue = 1
        orderFront(nil)
        AppLog.audit("floating panel shown", category: .ui)
    }

    func dismiss() {
        waveformView.stopAnimating()
        waveformView.setIdle()
        orderOut(nil)
        AppLog.audit("floating panel dismissed", category: .ui)
    }
}

/// The hairline waveform (`WaveformShape`): vermilion while live, ink with a
/// light passing over the held take while transcribing, dimmed ink when settled.
final class WaveformBarsView: NSView {
    enum Mode {
        case idle
        case startingMic
        case recording
        case processing
        case settled
    }

    private var readings = WaveformReadings()
    /// The moment drawn, on the system uptime clock: behind now while live, frozen once the take stops.
    private var time: TimeInterval = 0
    private var mode: Mode = .idle
    private var sweepElapsed: TimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func reset(mode: Mode) {
        self.mode = mode
        time = ProcessInfo.processInfo.systemUptime
        readings = WaveformReadings(endingAt: time)
        sweepElapsed = 0
        needsDisplay = true
    }

    func setModePreservingBars(_ mode: Mode) {
        if mode == .processing, self.mode != .processing { sweepElapsed = 0 }
        self.mode = mode
        needsDisplay = true
    }

    /// The recorder's latest readings, drawn at `time`; called every frame while live, so the bars glide.
    func show(_ readings: WaveformReadings, at time: TimeInterval) {
        self.readings = readings
        self.time = time
        needsDisplay = true
    }

    func advanceProcessing(dt: CFTimeInterval) {
        sweepElapsed += dt
        needsDisplay = true
    }

    #if DEBUG
    func setSnapshotBars(_ levels: [CGFloat], mode: Mode, sweepElapsed: TimeInterval = 0.85) {
        self.mode = mode
        self.sweepElapsed = sweepElapsed
        readings = WaveformReadings(endingAt: 0)
        for index in 0..<WaveformReadings.count where !levels.isEmpty {
            let level = Float(levels[index * levels.count / WaveformReadings.count])
            readings.append(level, at: Double(index + 1) * WaveformReadings.interval)
        }
        time = readings.newestAt
        needsDisplay = true
    }
    #endif

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds
        guard rect.width > 8, rect.height > 4 else { return }

        let stroke = CGFloat(WaveformShape.strokeWidth)
        // Whole device pixels: a gliding bar between pixels changes brightness as it moves.
        let scale = window?.backingScaleFactor ?? 1
        let bars = WaveformShape.bars(
            shapeMode, readings: readings, at: time, width: rect.width,
            pitch: WaveformShape.pitch(onScale: scale)
        )
        let midY = rect.midY
        let maxHalf = (rect.height - stroke) / 2

        ctx.setLineWidth(stroke)
        ctx.setLineCap(.round)
        for bar in bars {
            let x = rect.minX + (CGFloat(bar.x) * scale).rounded() / scale
            let color = (bar.isLive ? EmberHUDPalette.live : EmberHUDPalette.ink).withAlphaComponent(bar.opacity)
            if bar.height == 0 {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: x - stroke / 2, y: midY - stroke / 2, width: stroke, height: stroke))
            } else {
                let half = max(stroke / 2, CGFloat(bar.height) * maxHalf)
                ctx.setStrokeColor(color.cgColor)
                ctx.move(to: CGPoint(x: x, y: midY - half))
                ctx.addLine(to: CGPoint(x: x, y: midY + half))
                ctx.strokePath()
            }
        }
    }

    private var shapeMode: WaveformShape.Mode {
        switch mode {
        case .idle, .startingMic: return .rest
        case .recording: return .live
        case .processing: return .sweep(elapsed: sweepElapsed)
        case .settled: return .held
        }
    }
}

/// Inverted Ember pill button (#F3EFEA surface, #100E0D label) for error actions and Undo.
private final class HUDPillButton: NSButton {
    private var hoverArea: NSTrackingArea?

    override var title: String {
        didSet { updateStyledTitle() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = EmberHUDPalette.ink.cgColor
        font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    }

    required init?(coder: NSCoder) { nil }

    private func updateStyledTitle() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: EmberHUDPalette.background,
                .paragraphStyle: paragraph
            ]
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = EmberHUDPalette.buttonHover.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = EmberHUDPalette.ink.cgColor
    }
}

final class WaveformView: NSView {
    enum ErrorAction: Equatable {
        case retry
        case newRecording
        case settings
        case dismissOnly
    }

    enum NoticeTone: Equatable {
        case success
        case warning
        /// A warning that stays until Esc, such as a take whose mic sent no sound.
        case attention
        /// An outcome with nothing to act on, such as no speech: no symbol.
        case quiet
    }

    private enum DisplayState {
        case idle
        case recording
        case processing
        case notice(message: String, tone: NoticeTone)
        case discarded(duration: TimeInterval)
        case error(message: String, action: ErrorAction)
    }

    var onAction: (() -> Void)?
    /// Each change in what the status line says about the mic, for the journal.
    var onMicCueChange: ((MicCue.Change) -> Void)?

    private var displayState: DisplayState = .idle
    /// When the take's first sound arrived, on the system uptime clock; the timer counts from it.
    private var recordingStartedAt: TimeInterval?
    private var capturedDurationSeconds: TimeInterval = 0
    private var completedPartCount: Int = 0

    private var animationDisplayLink: CADisplayLink?
    private var lastTickTime: CFTimeInterval?
    private var lastRenderedSecond: Int = -1

    private var frameCount = 0
    private var lateFrameCount = 0
    private var maxFrameGapMs: Double = 0
    private var activeAnimationState: DisplayState = .idle
    private weak var levelSource: AudioRecorder?
    private var micCue: MicCue?
    /// What the status line shows about the mic: `micCue`'s state, or a QA snapshot's.
    private var shownMic: MicCue.State = .starting(captionShown: false)
    private var micName: String?
    private var micNameReadAt: TimeInterval?

    private let timerLabel = NSTextField(labelWithString: "0:00")
    private let partTickIcon = NSImageView()
    private let partTickCountLabel = NSTextField(labelWithString: "")
    private let barsView = WaveformBarsView()
    private let statusIconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let subStatusLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let actionButton = HUDPillButton(frame: .zero)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 22
        layer?.backgroundColor = EmberHUDPalette.background.cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = EmberHUDPalette.border.cgColor
        setupSubviews()
        applyDisplayState()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setRecording(levelSource: AudioRecorder) {
        self.levelSource = levelSource
        displayState = .recording
        micCue = MicCue(startedAt: ProcessInfo.processInfo.systemUptime)
        shownMic = .starting(captionShown: false)
        micName = nil
        micNameReadAt = nil
        recordingStartedAt = nil
        capturedDurationSeconds = 0
        completedPartCount = 0
        lastRenderedSecond = -1
        barsView.reset(mode: .startingMic)
        applyDisplayState()
        startAnimating()
    }

    func setCompletedParts(_ count: Int) {
        let clamped = max(0, count)
        guard clamped != completedPartCount else { return }
        completedPartCount = clamped
        if case .recording = displayState {
            applyDisplayState()
        }
    }

    func setProcessing() {
        if let started = recordingStartedAt {
            capturedDurationSeconds = max(0, ProcessInfo.processInfo.systemUptime - started)
        }
        recordingStartedAt = nil
        displayState = .processing
        barsView.setModePreservingBars(.processing)
        applyDisplayState()
        startAnimating()
    }

    func setIdle() {
        displayState = .idle
        recordingStartedAt = nil
        capturedDurationSeconds = 0
        completedPartCount = 0
        lastRenderedSecond = -1
        stopAnimating()
        barsView.reset(mode: .idle)
        applyDisplayState()
    }

    func showNotice(_ message: String, tone: NoticeTone = .success) {
        displayState = .notice(message: message, tone: tone)
        stopAnimating()
        barsView.setModePreservingBars(.settled)
        applyDisplayState()
    }

    func showDiscarded(duration: TimeInterval) {
        capturedDurationSeconds = duration
        recordingStartedAt = nil
        displayState = .discarded(duration: duration)
        stopAnimating()
        barsView.setModePreservingBars(.settled)
        applyDisplayState()
    }

    func showError(_ message: String, action: ErrorAction) {
        displayState = .error(message: message, action: action)
        stopAnimating()
        barsView.setModePreservingBars(.settled)
        applyDisplayState()
    }

    #if DEBUG
    func applyQASnapshot(
        mic: MicCue.State? = nil,
        micName: String? = nil,
        recordingLevels: [CGFloat]? = nil,
        processingLevels: [CGFloat]? = nil,
        settledLevels: [CGFloat]? = nil,
        durationSeconds: TimeInterval = 0,
        completedParts: Int = 0
    ) {
        stopAnimating()
        capturedDurationSeconds = durationSeconds
        completedPartCount = completedParts
        recordingStartedAt = nil
        micCue = nil
        self.micName = micName
        if let mic, !Self.drawsLive(mic) {
            displayState = .recording
            shownMic = mic
            barsView.reset(mode: .startingMic)
        } else if let levels = recordingLevels {
            displayState = .recording
            shownMic = mic ?? .live
            barsView.setSnapshotBars(levels, mode: .recording)
        } else if let levels = processingLevels {
            displayState = .processing
            barsView.setSnapshotBars(levels, mode: .processing)
        } else if let levels = settledLevels {
            barsView.setSnapshotBars(levels, mode: .settled)
        }
        applyDisplayState()
    }
    #endif

    func startAnimating() {
        stopAnimating()

        frameCount = 0
        lateFrameCount = 0
        maxFrameGapMs = 0
        lastTickTime = nil
        activeAnimationState = displayState

        let link = displayLink(target: self, selector: #selector(handleDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        animationDisplayLink = link
    }

    func stopAnimating() {
        if frameCount > 0 {
            AppLog.debug(
                String(
                    format: "animation summary state=%@ frames=%d late=%d max_gap=%.1fms",
                    describe(activeAnimationState),
                    frameCount,
                    lateFrameCount,
                    maxFrameGapMs
                ),
                category: .animation
            )
        }

        animationDisplayLink?.invalidate()
        animationDisplayLink = nil
        lastTickTime = nil
        frameCount = 0
        lateFrameCount = 0
        maxFrameGapMs = 0
        activeAnimationState = .idle
    }

    @objc private func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt: CFTimeInterval
        if let lastTickTime {
            dt = max(0, min(now - lastTickTime, 0.2))
        } else {
            dt = 1.0 / 60.0
        }

        self.lastTickTime = now
        frameCount += 1

        let dtMs = dt * 1000
        maxFrameGapMs = max(maxFrameGapMs, dtMs)
        if dtMs > 40 {
            lateFrameCount += 1
        }
        if dtMs > 120 {
            AppLog.debug(
                String(format: "animation gap state=%@ dt=%.1fms", describe(displayState), dtMs),
                category: .animation
            )
        }

        switch displayState {
        case .recording:
            showLiveReadings()
            updateMic()
        case .processing:
            barsView.advanceProcessing(dt: dt)
        case .idle, .notice, .discarded, .error:
            break
        }
    }

    /// Advances the take's `MicCue` and shows what it says: Starting, Recording, or no sound from the mic.
    private func updateMic() {
        guard var cue = micCue, let levelSource else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let input = levelSource.micInput
        let changes = cue.update(now: now, input: input)
        micCue = cue
        changes.forEach { onMicCueChange?($0) }

        var changed = false
        if cue.state != shownMic {
            if Self.drawsLive(cue.state), !Self.drawsLive(shownMic) {
                barsView.setModePreservingBars(.recording)
            }
            shownMic = cue.state
            changed = true
        }
        if case .noSound = shownMic {
            // Read again each second, so a switch to another silent mic names that one.
            if micNameReadAt.map({ now - $0 >= 1 }) ?? true {
                micNameReadAt = now
                let name = levelSource.inputName()
                if name != micName {
                    micName = name
                    changed = true
                }
            }
        } else {
            micNameReadAt = nil
        }
        if Self.drawsLive(shownMic), recordingStartedAt == nil {
            recordingStartedAt = input.firstSoundAt ?? now
            lastRenderedSecond = -1
            changed = true
        }
        if changed {
            applyDisplayState()
        }

        if let started = recordingStartedAt, Self.drawsLive(shownMic) {
            let elapsed = max(0, now - started)
            let wholeSec = Int(elapsed)
            if wholeSec != lastRenderedSecond {
                lastRenderedSecond = wholeSec
                timerLabel.stringValue = Self.formatDuration(elapsed)
                needsLayout = true
            }
        }
    }

    /// Once the mic has had sound the take runs: timer, live bars and part ticks.
    private static func drawsLive(_ state: MicCue.State) -> Bool {
        switch state {
        case .live, .noSound(.mid): return true
        case .starting, .noSound(.start): return false
        }
    }

    private func showLiveReadings() {
        guard let levelSource else { return }
        barsView.show(levelSource.liveReadings, at: ProcessInfo.processInfo.systemUptime - WaveformReadings.displayLag)
    }

    private func setupSubviews() {
        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 31, weight: .semibold)
        timerLabel.textColor = EmberHUDPalette.ink
        timerLabel.lineBreakMode = .byClipping

        if let checkImg = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
            partTickIcon.image = checkImg.withSymbolConfiguration(config)
        }
        partTickIcon.contentTintColor = EmberHUDPalette.inkSecondary
        partTickIcon.imageScaling = .scaleNone

        partTickCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        partTickCountLabel.textColor = EmberHUDPalette.inkSecondary

        statusIconView.imageScaling = .scaleNone

        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = EmberHUDPalette.inkSecondary
        statusLabel.lineBreakMode = .byTruncatingTail

        subStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        subStatusLabel.textColor = EmberHUDPalette.inkSecondary
        subStatusLabel.lineBreakMode = .byTruncatingTail

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        hintLabel.textColor = EmberHUDPalette.inkTertiary
        hintLabel.alignment = .right
        hintLabel.stringValue = AppStrings.Panel.escHint

        actionButton.target = self
        actionButton.action = #selector(actionTapped)

        for view: NSView in [
            timerLabel,
            partTickIcon,
            partTickCountLabel,
            barsView,
            statusIconView,
            statusLabel,
            subStatusLabel,
            hintLabel,
            actionButton
        ] {
            addSubview(view)
        }
    }

    private func applyDisplayState() {
        timerLabel.isHidden = true
        partTickIcon.isHidden = true
        partTickCountLabel.isHidden = true
        barsView.isHidden = true
        statusIconView.isHidden = true
        statusLabel.isHidden = true
        subStatusLabel.isHidden = true
        hintLabel.isHidden = true
        actionButton.isHidden = true

        timerLabel.textColor = EmberHUDPalette.ink
        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = EmberHUDPalette.inkSecondary

        switch displayState {
        case .idle:
            break

        case .recording:
            timerLabel.isHidden = false
            barsView.isHidden = false
            hintLabel.isHidden = false
            if Self.drawsLive(shownMic) {
                timerLabel.stringValue = Self.formatDuration(
                    recordingStartedAt.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? capturedDurationSeconds
                )
                if completedPartCount > 0 {
                    partTickIcon.isHidden = false
                    if completedPartCount > 1 {
                        partTickCountLabel.isHidden = false
                        partTickCountLabel.stringValue = "\(completedPartCount)"
                    }
                }
            } else {
                timerLabel.textColor = EmberHUDPalette.inkTertiary
                timerLabel.stringValue = Self.formatDuration(0)
            }
            switch shownMic {
            case .starting(let captionShown):
                // Shown only if the mic is slow to open (`StartingCue`), so a quick start doesn't flicker.
                statusLabel.isHidden = !captionShown
                statusLabel.stringValue = SharedStrings.starting
            case .live:
                statusLabel.isHidden = false
                statusLabel.stringValue = AppStrings.Panel.recording
            case .noSound:
                statusIconView.isHidden = false
                configureStatusIcon(symbolName: "exclamationmark.triangle.fill", pointSize: 12, weight: .semibold, tint: EmberHUDPalette.need)
                statusLabel.isHidden = false
                statusLabel.textColor = EmberHUDPalette.ink
                statusLabel.stringValue = SharedStrings.noSound(from: micName)
            }

        case .processing:
            timerLabel.isHidden = false
            timerLabel.stringValue = Self.formatDuration(capturedDurationSeconds)
            barsView.isHidden = false
            statusLabel.isHidden = false
            statusLabel.stringValue = AppStrings.Panel.transcribing
            hintLabel.isHidden = false

        case .notice(let message, let tone):
            timerLabel.isHidden = false
            timerLabel.stringValue = Self.formatDuration(capturedDurationSeconds)
            barsView.isHidden = false
            switch tone {
            case .success:
                statusIconView.isHidden = false
                configureStatusIcon(symbolName: "checkmark", pointSize: 11.5, weight: .bold, tint: EmberHUDPalette.ink)
            case .warning, .attention:
                statusIconView.isHidden = false
                configureStatusIcon(symbolName: "exclamationmark.triangle.fill", pointSize: 12, weight: .semibold, tint: EmberHUDPalette.need)
            case .quiet:
                break
            }
            hintLabel.isHidden = tone != .attention
            statusLabel.isHidden = false
            statusLabel.textColor = EmberHUDPalette.ink
            statusLabel.stringValue = message

        case .discarded(let duration):
            statusLabel.isHidden = false
            statusLabel.font = NSFont.systemFont(ofSize: 15.5, weight: .semibold)
            statusLabel.textColor = EmberHUDPalette.ink
            statusLabel.stringValue = AppStrings.Panel.discarded(Self.formatDuration(duration))

            subStatusLabel.isHidden = false
            subStatusLabel.stringValue = AppStrings.Panel.undoHint

            actionButton.isHidden = false
            actionButton.title = AppStrings.Panel.undo
            actionButton.toolTip = AppStrings.Panel.undoHint

        case .error(let message, let action):
            statusIconView.isHidden = false
            configureStatusIcon(symbolName: "exclamationmark.triangle.fill", pointSize: 15, weight: .semibold, tint: EmberHUDPalette.need)

            statusLabel.isHidden = false
            statusLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
            statusLabel.textColor = EmberHUDPalette.ink
            statusLabel.stringValue = message

            let buttonTitle: String? = switch action {
            case .retry: AppStrings.Panel.retry
            case .newRecording: AppStrings.Panel.newRecording
            case .settings: AppStrings.Panel.settings
            case .dismissOnly: nil
            }

            if let buttonTitle {
                actionButton.isHidden = false
                actionButton.title = buttonTitle
                actionButton.toolTip = "\(buttonTitle) (Right ⌘)"
            } else {
                hintLabel.isHidden = false
            }
        }

        needsLayout = true
    }

    private func configureStatusIcon(symbolName: String, pointSize: CGFloat, weight: NSFont.Weight, tint: NSColor) {
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            statusIconView.image = image.withSymbolConfiguration(config)
        }
        statusIconView.contentTintColor = tint
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let leftPad: CGFloat = 20
        let rightPad: CGFloat = 18

        switch displayState {
        case .error:
            var rightEdge = w - rightPad
            if !actionButton.isHidden {
                let btnW = buttonWidth(for: actionButton.title)
                let btnH: CGFloat = 31
                actionButton.frame = NSRect(x: w - 16 - btnW, y: round((h - btnH) / 2), width: btnW, height: btnH)
                rightEdge = actionButton.frame.minX - 12
            } else if !hintLabel.isHidden {
                let hintW = ceil(measuredWidth(of: hintLabel))
                hintLabel.frame = NSRect(x: w - rightPad - hintW, y: round((h - 15) / 2), width: hintW, height: 15)
                rightEdge = hintLabel.frame.minX - 10
            }

            let iconSize: CGFloat = 17
            statusIconView.frame = NSRect(x: leftPad, y: round((h - iconSize) / 2), width: iconSize, height: iconSize)
            let textX = statusIconView.frame.maxX + 7
            let textH: CGFloat = 21
            statusLabel.frame = NSRect(x: textX, y: round((h - textH) / 2) + 0.5, width: max(40, rightEdge - textX), height: textH)

        case .discarded:
            let btnW = buttonWidth(for: actionButton.title)
            let btnH: CGFloat = 31
            actionButton.frame = NSRect(x: w - 16 - btnW, y: round((h - btnH) / 2), width: btnW, height: btnH)
            let textW = max(60, actionButton.frame.minX - leftPad - 12)
            let titleH: CGFloat = 20
            let subH: CGFloat = 16
            let gap: CGFloat = 3
            let totalH = titleH + gap + subH
            let bottomY = round((h - totalH) / 2)
            subStatusLabel.frame = NSRect(x: leftPad, y: bottomY, width: textW, height: subH)
            statusLabel.frame = NSRect(x: leftPad, y: bottomY + subH + gap, width: textW, height: titleH)

        case .idle, .recording, .processing, .notice:
            // Top row: 31pt timer on left (+ optional part-done tick), 40pt hairline wave on right.
            let topRowY: CGFloat = 33
            let topRowH: CGFloat = 40

            let timerW = max(64, ceil(measuredWidth(of: timerLabel, padding: 2)))
            let timerH: CGFloat = 36
            timerLabel.frame = NSRect(
                x: leftPad,
                y: topRowY + round((topRowH - timerH) / 2) - 1,
                width: timerW,
                height: timerH
            )

            var waveLeft = timerLabel.frame.maxX + 12
            if !partTickIcon.isHidden {
                let tickX = timerLabel.frame.maxX + 5
                let tickSize: CGFloat = 12
                partTickIcon.frame = NSRect(
                    x: tickX,
                    y: topRowY + round((topRowH - tickSize) / 2),
                    width: tickSize,
                    height: tickSize
                )
                waveLeft = partTickIcon.frame.maxX + 10
                if !partTickCountLabel.isHidden {
                    let countW = ceil(measuredWidth(of: partTickCountLabel, padding: 2))
                    partTickCountLabel.frame = NSRect(
                        x: partTickIcon.frame.maxX + 1,
                        y: topRowY + round((topRowH - 14) / 2),
                        width: countW,
                        height: 14
                    )
                    waveLeft = partTickCountLabel.frame.maxX + 10
                }
            }

            let waveW = max(40, w - rightPad - waveLeft)
            barsView.frame = NSRect(x: waveLeft, y: topRowY, width: waveW, height: topRowH)

            // Bottom row: status icon + label on left, "esc" hint on right.
            let bottomY: CGFloat = 12
            var rightEdge = w - rightPad
            if !hintLabel.isHidden {
                let hintW = ceil(measuredWidth(of: hintLabel))
                hintLabel.frame = NSRect(x: w - rightPad - hintW, y: bottomY, width: hintW, height: 15)
                rightEdge = hintLabel.frame.minX - 10
            }

            var leftX = leftPad
            if !statusIconView.isHidden {
                let iconSize: CGFloat = 13
                statusIconView.frame = NSRect(x: leftX, y: bottomY + 1.5, width: iconSize, height: iconSize)
                leftX += iconSize + 5
            }
            if !statusLabel.isHidden {
                statusLabel.frame = NSRect(x: leftX, y: bottomY, width: max(40, rightEdge - leftX), height: 16)
            }
        }
    }

    private func buttonWidth(for title: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let titleW = (title as NSString).size(withAttributes: [.font: font]).width
        return max(60, ceil(titleW) + 28)
    }

    private func measuredWidth(of label: NSTextField, padding: CGFloat = 4) -> CGFloat {
        let font = label.font ?? NSFont.systemFont(ofSize: 12)
        let textWidth = (label.stringValue as NSString).size(withAttributes: [.font: font]).width
        return textWidth + padding
    }

    @objc private func actionTapped() {
        onAction?()
    }

    private func describe(_ state: DisplayState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording: return "recording"
        case .processing: return "processing"
        case .notice: return "notice"
        case .discarded: return "discarded"
        case .error: return "error"
        }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        DurationFormatting.format(seconds)
    }
}
