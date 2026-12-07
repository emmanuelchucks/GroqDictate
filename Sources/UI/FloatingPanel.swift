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

/// Hairline 60fps waveform canvas matching Ember's two-signal language:
/// vermilion while live, ink sweep while transcribing, dimmed ink when settled.
final class WaveformBarsView: NSView {
    enum Mode {
        case idle
        case startingMic
        case recording
        case processing
        case settled
    }

    private let bufferCapacity = 72
    private var barHeights: [CGFloat]
    private var barWriteHead = 0
    private var mode: Mode = .idle
    private var processingPhase: CGFloat = 0

    override init(frame frameRect: NSRect) {
        self.barHeights = Array(repeating: 0, count: 72)
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func reset(mode: Mode) {
        self.mode = mode
        barHeights = Array(repeating: 0, count: bufferCapacity)
        barWriteHead = 0
        processingPhase = 0
        needsDisplay = true
    }

    func setModePreservingBars(_ mode: Mode) {
        self.mode = mode
        needsDisplay = true
    }

    func pushLevel(_ level: CGFloat) {
        barHeights[barWriteHead] = max(0, min(1, level))
        barWriteHead = (barWriteHead + 1) % bufferCapacity
        needsDisplay = true
    }

    func advanceProcessing(dt: CFTimeInterval) {
        processingPhase += CGFloat(dt) * 0.55
        if processingPhase > 100 {
            processingPhase.formTruncatingRemainder(dividingBy: 1.3)
        }
        needsDisplay = true
    }

    #if DEBUG
    func setSnapshotBars(_ levels: [CGFloat], mode: Mode, processingPhase: CGFloat = 0.55) {
        self.mode = mode
        self.processingPhase = processingPhase
        self.barWriteHead = 0
        for i in 0..<bufferCapacity {
            if levels.isEmpty {
                barHeights[i] = 0
            } else {
                let srcIndex = Int(CGFloat(i) / CGFloat(bufferCapacity) * CGFloat(levels.count))
                let clamped = min(levels.count - 1, max(0, srcIndex))
                barHeights[i] = max(0, min(1, levels[clamped]))
            }
        }
        needsDisplay = true
    }
    #endif

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds
        guard rect.width > 4, rect.height > 4 else { return }

        let pitch: CGFloat = 3.0
        let strokeWidth: CGFloat = 1.5
        let count = max(12, Int(floor(rect.width / pitch)))
        let totalSpan = CGFloat(count - 1) * pitch
        let startX = rect.minX + (rect.width - totalSpan) / 2.0
        let midY = rect.midY
        let maxHalfH = max(strokeWidth / 2.0, rect.height / 2.0 - strokeWidth / 2.0)

        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)

        switch mode {
        case .idle, .startingMic:
            ctx.setFillColor(EmberHUDPalette.ink.withAlphaComponent(0.36).cgColor)
            let radius = strokeWidth / 2.0
            for i in 0..<count {
                let x = startX + CGFloat(i) * pitch
                ctx.fillEllipse(in: CGRect(x: x - radius, y: midY - radius, width: strokeWidth, height: strokeWidth))
            }

        case .recording:
            for i in 0..<count {
                let offsetFromEnd = count - 1 - i
                let sampleIndex = (barWriteHead - 1 - offsetFromEnd % bufferCapacity + bufferCapacity * 2) % bufferCapacity
                let level = barHeights[sampleIndex]
                let edge = pow(sin(.pi * (CGFloat(i) + 0.5) / CGFloat(count)), 0.6)
                let amplitude = max(strokeWidth / 2.0, (0.08 + 0.92 * level) * edge * maxHalfH)
                let alpha: CGFloat = level > 0.02 ? (0.55 + 0.45 * level) : 0.42
                ctx.setStrokeColor(EmberHUDPalette.live.withAlphaComponent(alpha).cgColor)

                let x = startX + CGFloat(i) * pitch
                ctx.move(to: CGPoint(x: x, y: midY - amplitude))
                ctx.addLine(to: CGPoint(x: x, y: midY + amplitude))
                ctx.strokePath()
            }

        case .processing:
            let sweepCycle = processingPhase.truncatingRemainder(dividingBy: 1.3)
            let sweepCenter = (sweepCycle - 0.15) * rect.width
            let sweepSigma = max(16.0, rect.width * 0.16)
            for i in 0..<count {
                let x = startX + CGFloat(i) * pitch
                let edge = pow(sin(.pi * (CGFloat(i) + 0.5) / CGFloat(count)), 0.6)
                let baseShape = Self.calmEnvelope(index: i)
                let amplitude = max(strokeWidth / 2.0, baseShape * edge * maxHalfH)
                let dist = (x - sweepCenter) / sweepSigma
                let glow = 0.28 + 0.72 * exp(-(dist * dist))
                ctx.setStrokeColor(EmberHUDPalette.ink.withAlphaComponent(glow).cgColor)

                ctx.move(to: CGPoint(x: x, y: midY - amplitude))
                ctx.addLine(to: CGPoint(x: x, y: midY + amplitude))
                ctx.strokePath()
            }

        case .settled:
            let hasSignal = barHeights.contains { $0 > 0.03 }
            ctx.setStrokeColor(EmberHUDPalette.ink.withAlphaComponent(0.42).cgColor)
            for i in 0..<count {
                let edge = pow(sin(.pi * (CGFloat(i) + 0.5) / CGFloat(count)), 0.6)
                let level: CGFloat
                if hasSignal {
                    let offsetFromEnd = count - 1 - i
                    let sampleIndex = (barWriteHead - 1 - offsetFromEnd % bufferCapacity + bufferCapacity * 2) % bufferCapacity
                    level = 0.12 + 0.78 * barHeights[sampleIndex]
                } else {
                    level = Self.calmEnvelope(index: i) * 0.85
                }
                let amplitude = max(strokeWidth / 2.0, level * edge * maxHalfH)
                let x = startX + CGFloat(i) * pitch
                ctx.move(to: CGPoint(x: x, y: midY - amplitude))
                ctx.addLine(to: CGPoint(x: x, y: midY + amplitude))
                ctx.strokePath()
            }
        }
    }

    private static func calmEnvelope(index i: Int) -> CGFloat {
        let a = 0.5 + 0.5 * sin(Double(i) * 0.42 + 1.1)
        let b = 0.5 + 0.5 * sin(Double(i) * 0.19 + 0.4)
        return CGFloat(0.24 + 0.66 * (0.6 * a + 0.4 * b))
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
    }

    private enum DisplayState {
        case idle
        case startingMic
        case recording
        case processing
        case notice(message: String, tone: NoticeTone)
        case discarded(duration: TimeInterval)
        case error(message: String, action: ErrorAction)
    }

    var onAction: (() -> Void)?

    private var displayState: DisplayState = .idle
    private var recordingStartedAt: CFTimeInterval?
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

    func setStartingMic(levelSource: AudioRecorder) {
        self.levelSource = levelSource
        displayState = .startingMic
        recordingStartedAt = nil
        capturedDurationSeconds = 0
        completedPartCount = 0
        lastRenderedSecond = -1
        barsView.reset(mode: .startingMic)
        applyDisplayState()
        startAnimating()
    }

    func setRecording(levelSource: AudioRecorder) {
        self.levelSource = levelSource
        let preserveBars: Bool
        if case .startingMic = displayState {
            preserveBars = true
        } else {
            preserveBars = false
        }
        displayState = .recording
        if recordingStartedAt == nil {
            recordingStartedAt = CACurrentMediaTime()
        }
        capturedDurationSeconds = 0
        lastRenderedSecond = -1
        if preserveBars {
            barsView.setModePreservingBars(.recording)
        } else {
            barsView.reset(mode: .recording)
        }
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
            capturedDurationSeconds = max(0, CACurrentMediaTime() - started)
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
        startingMic: Bool = false,
        recordingLevels: [CGFloat]? = nil,
        processingPhase: CGFloat? = nil,
        settledLevels: [CGFloat]? = nil,
        durationSeconds: TimeInterval = 0,
        completedParts: Int = 0
    ) {
        stopAnimating()
        capturedDurationSeconds = durationSeconds
        completedPartCount = completedParts
        recordingStartedAt = nil
        if startingMic {
            displayState = .startingMic
            barsView.reset(mode: .startingMic)
        } else if let levels = recordingLevels {
            displayState = .recording
            barsView.setSnapshotBars(levels, mode: .recording)
        } else if let phase = processingPhase {
            displayState = .processing
            barsView.setSnapshotBars([], mode: .processing, processingPhase: phase)
        } else if let levels = settledLevels {
            barsView.setSnapshotBars(levels, mode: .settled)
        }
        applyDisplayState()
        if case .recording = displayState {
            timerLabel.stringValue = Self.formatDuration(durationSeconds)
            needsLayout = true
        }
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
        case .startingMic:
            let level = CGFloat(levelSource?.currentLevel ?? 0)
            if level > 0 {
                barsView.pushLevel(level)
            }
        case .recording:
            barsView.pushLevel(CGFloat(levelSource?.currentLevel ?? 0))
            if let started = recordingStartedAt {
                let elapsed = max(0, now - started)
                let wholeSec = Int(elapsed)
                if wholeSec != lastRenderedSecond {
                    lastRenderedSecond = wholeSec
                    timerLabel.stringValue = Self.formatDuration(elapsed)
                    needsLayout = true
                }
            }
        case .processing:
            barsView.advanceProcessing(dt: dt)
        case .idle, .notice, .discarded, .error:
            break
        }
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

        case .startingMic:
            timerLabel.isHidden = false
            timerLabel.textColor = EmberHUDPalette.inkTertiary
            timerLabel.stringValue = Self.formatDuration(0)
            barsView.isHidden = false
            statusLabel.isHidden = false
            statusLabel.stringValue = AppStrings.Panel.startingMic
            hintLabel.isHidden = false

        case .recording:
            timerLabel.isHidden = false
            timerLabel.stringValue = Self.formatDuration(
                recordingStartedAt.map { max(0, CACurrentMediaTime() - $0) } ?? capturedDurationSeconds
            )
            if completedPartCount > 0 {
                partTickIcon.isHidden = false
                if completedPartCount > 1 {
                    partTickCountLabel.isHidden = false
                    partTickCountLabel.stringValue = "\(completedPartCount)"
                }
            }
            barsView.isHidden = false
            statusLabel.isHidden = false
            statusLabel.stringValue = AppStrings.Panel.recording
            hintLabel.isHidden = false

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
            statusIconView.isHidden = false
            if tone == .success {
                configureStatusIcon(symbolName: "checkmark", pointSize: 11.5, weight: .bold, tint: EmberHUDPalette.ink)
            } else {
                configureStatusIcon(symbolName: "exclamationmark.triangle.fill", pointSize: 12, weight: .semibold, tint: EmberHUDPalette.need)
            }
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

        case .idle, .startingMic, .recording, .processing, .notice:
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
        case .startingMic: return "startingMic"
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
