import Cocoa
import QuartzCore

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

/// Lightweight 60fps waveform canvas so CADisplayLink only invalidates the bars strip.
final class WaveformBarsView: NSView {
    enum Mode {
        case idle
        case startingMic
        case recording
        case processing
        case settled
    }

    private let barCount = 48
    private var barHeights: [CGFloat]
    private var barWriteHead = 0
    private var mode: Mode = .idle
    private var processingPhase: CGFloat = 0

    override init(frame frameRect: NSRect) {
        self.barHeights = Array(repeating: 0, count: 48)
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func reset(mode: Mode) {
        self.mode = mode
        barHeights = Array(repeating: 0, count: barCount)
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
        barWriteHead = (barWriteHead + 1) % barCount
        needsDisplay = true
    }

    func advanceProcessing(dt: CFTimeInterval) {
        processingPhase += CGFloat(dt) * 2.6
        if processingPhase > .pi * 200 {
            processingPhase.formTruncatingRemainder(dividingBy: .pi * 2)
        }
        needsDisplay = true
    }

    #if DEBUG
    func setSnapshotBars(_ levels: [CGFloat], mode: Mode, processingPhase: CGFloat = 1.4) {
        self.mode = mode
        self.processingPhase = processingPhase
        self.barWriteHead = 0
        for i in 0..<barCount {
            barHeights[i] = i < levels.count ? max(0, min(1, levels[i])) : 0
        }
        needsDisplay = true
    }
    #endif

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds
        guard rect.width > 0, rect.height > 0 else { return }

        let slotWidth = rect.width / CGFloat(barCount)
        let gap: CGFloat = 2.0
        let barWidth = max(1.5, slotWidth - gap)
        let minBarHeight: CGFloat = 2.5

        switch mode {
        case .idle, .startingMic:
            ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor)
            for i in 0..<barCount {
                let x = rect.minX + CGFloat(i) * slotWidth + gap / 2
                let barRect = CGRect(x: x, y: rect.midY - minBarHeight / 2, width: barWidth, height: minBarHeight)
                let radius = min(barWidth / 2, minBarHeight / 2)
                ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }

        case .recording:
            for i in 0..<barCount {
                let index = (barWriteHead + i) % barCount
                let level = barHeights[index]
                let barHeight = max(minBarHeight, level * rect.height)
                let x = rect.minX + CGFloat(i) * slotWidth + gap / 2
                let alpha: CGFloat = level > 0.02 ? (0.40 + level * 0.60) : 0.22
                ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: alpha).cgColor)

                let barRect = CGRect(x: x, y: rect.midY - barHeight / 2, width: barWidth, height: barHeight)
                let radius = min(barWidth / 2, barHeight / 2)
                ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }

        case .processing:
            let blue = NSColor.systemBlue
            for i in 0..<barCount {
                let norm = CGFloat(i) / CGFloat(max(1, barCount - 1))
                let envelope = sin(norm * .pi)
                let wave = 0.5 + 0.5 * sin(Double(i) * 0.32 - Double(processingPhase))
                let heightFrac = (0.14 + 0.52 * CGFloat(wave)) * (0.35 + 0.65 * envelope)
                let barHeight = max(minBarHeight, heightFrac * rect.height)
                let alpha = 0.26 + 0.64 * CGFloat(wave) * (0.45 + 0.55 * envelope)
                ctx.setFillColor(blue.withAlphaComponent(alpha).cgColor)

                let x = rect.minX + CGFloat(i) * slotWidth + gap / 2
                let barRect = CGRect(x: x, y: rect.midY - barHeight / 2, width: barWidth, height: barHeight)
                let radius = min(barWidth / 2, barHeight / 2)
                ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }

        case .settled:
            for i in 0..<barCount {
                let index = (barWriteHead + i) % barCount
                let level = barHeights[index]
                let barHeight = max(minBarHeight, level * rect.height * 0.85)
                let x = rect.minX + CGFloat(i) * slotWidth + gap / 2
                let alpha: CGFloat = level > 0.02 ? 0.26 : 0.16
                ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: alpha).cgColor)

                let barRect = CGRect(x: x, y: rect.midY - barHeight / 2, width: barWidth, height: barHeight)
                let radius = min(barWidth / 2, barHeight / 2)
                ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }
        }
    }
}

/// Action pill with its own localized hover state (does not brighten on unrelated panel hover).
private final class HUDPillButton: NSButton {
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.10).cgColor
        font = NSFont.systemFont(ofSize: 11, weight: .medium)
        contentTintColor = NSColor(calibratedWhite: 0.90, alpha: 1)
    }

    required init?(coder: NSCoder) { nil }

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
        layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.10).cgColor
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
        case error(message: String, action: ErrorAction)
    }

    var onAction: (() -> Void)?

    private var displayState: DisplayState = .idle
    private var recordingStartedAt: CFTimeInterval?
    private var capturedDurationSeconds: TimeInterval = 0

    private var animationDisplayLink: CADisplayLink?
    private var lastTickTime: CFTimeInterval?
    private var lastRenderedSecond: Int = -1

    private var frameCount = 0
    private var lateFrameCount = 0
    private var maxFrameGapMs: Double = 0
    private var activeAnimationState: DisplayState = .idle
    private weak var levelSource: AudioRecorder?

    private let barsView = WaveformBarsView()
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let actionButton = HUDPillButton(frame: .zero)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.94).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.11).cgColor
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
        durationSeconds: TimeInterval = 0
    ) {
        stopAnimating()
        capturedDurationSeconds = durationSeconds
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
            durationLabel.stringValue = Self.formatDuration(durationSeconds)
            durationLabel.isHidden = false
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
                    durationLabel.stringValue = Self.formatDuration(elapsed)
                    needsLayout = true
                }
            }
        case .processing:
            barsView.advanceProcessing(dt: dt)
        case .idle, .notice, .error:
            break
        }
    }

    private func setupSubviews() {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5

        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        statusLabel.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        statusLabel.lineBreakMode = .byTruncatingTail

        durationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        durationLabel.textColor = NSColor(calibratedWhite: 0.54, alpha: 1)

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = NSColor(calibratedWhite: 0.46, alpha: 1)
        hintLabel.alignment = .right
        hintLabel.stringValue = AppStrings.Panel.escHint

        actionButton.target = self
        actionButton.action = #selector(actionTapped)

        for view: NSView in [barsView, statusDot, statusLabel, durationLabel, hintLabel, actionButton] {
            addSubview(view)
        }
    }

    private func applyDisplayState() {
        actionButton.isHidden = true
        hintLabel.isHidden = true
        durationLabel.isHidden = true
        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        statusLabel.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)

        switch displayState {
        case .idle:
            statusDot.isHidden = true
            statusLabel.isHidden = true

        case .startingMic:
            statusDot.isHidden = false
            statusDot.layer?.backgroundColor = NSColor(calibratedWhite: 0.42, alpha: 1).cgColor
            statusLabel.isHidden = false
            statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            statusLabel.textColor = NSColor(calibratedWhite: 0.56, alpha: 1)
            statusLabel.stringValue = AppStrings.Panel.startingMic
            hintLabel.isHidden = false

        case .recording:
            statusDot.isHidden = false
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            statusLabel.isHidden = false
            statusLabel.stringValue = AppStrings.Panel.recording
            durationLabel.isHidden = false
            durationLabel.stringValue = Self.formatDuration(
                recordingStartedAt.map { max(0, CACurrentMediaTime() - $0) } ?? capturedDurationSeconds
            )
            hintLabel.isHidden = false

        case .processing:
            statusDot.isHidden = false
            statusDot.layer?.backgroundColor = NSColor.systemBlue.cgColor
            statusLabel.isHidden = false
            statusLabel.stringValue = AppStrings.Panel.transcribing
            if capturedDurationSeconds >= 0.5 {
                durationLabel.isHidden = false
                durationLabel.stringValue = Self.formatDuration(capturedDurationSeconds)
            }
            hintLabel.isHidden = false

        case .notice(let message, let tone):
            statusDot.isHidden = false
            statusDot.layer?.backgroundColor = (tone == .success ? NSColor.systemGreen : NSColor.systemOrange).cgColor
            statusLabel.isHidden = false
            statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            statusLabel.stringValue = message
            if tone == .success && capturedDurationSeconds >= 0.5 && message == AppStrings.Panel.copiedToClipboard {
                durationLabel.isHidden = false
                durationLabel.stringValue = Self.formatDuration(capturedDurationSeconds)
            }

        case .error(let message, let action):
            statusDot.isHidden = false
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            statusLabel.isHidden = false
            statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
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

    override func layout() {
        super.layout()
        let pad: CGFloat = 16
        let w = bounds.width
        let h = bounds.height
        let contentW = max(80, w - pad * 2)

        let barsTop = h - 14
        let barsBottom: CGFloat = 38
        barsView.frame = NSRect(x: pad, y: barsBottom, width: contentW, height: max(20, barsTop - barsBottom))

        let footerY: CGFloat = 11
        var rightEdge = w - pad

        if !actionButton.isHidden {
            let titleW = (actionButton.title as NSString).size(withAttributes: [.font: actionButton.font as Any]).width
            let btnW = max(54, ceil(titleW) + 20)
            actionButton.frame = NSRect(x: w - pad - btnW, y: footerY - 1, width: btnW, height: 22)
            rightEdge = actionButton.frame.minX - 10
        } else if !hintLabel.isHidden {
            let hintW = ceil(measuredWidth(of: hintLabel))
            hintLabel.frame = NSRect(x: w - pad - hintW, y: footerY + 2, width: hintW, height: 15)
            rightEdge = hintLabel.frame.minX - 10
        }

        var leftX = pad
        if !statusDot.isHidden {
            statusDot.frame = NSRect(x: leftX, y: footerY + 6, width: 7, height: 7)
            leftX += 14
        }

        if !statusLabel.isHidden {
            let durW: CGFloat = durationLabel.isHidden ? 0 : (ceil(measuredWidth(of: durationLabel)) + 8)
            let maxStatusW = max(40, rightEdge - leftX - durW)
            let naturalStatusW = ceil(measuredWidth(of: statusLabel))
            let finalStatusW = durationLabel.isHidden ? maxStatusW : min(naturalStatusW, maxStatusW)
            statusLabel.frame = NSRect(x: leftX, y: footerY + 2, width: finalStatusW, height: 16)
            leftX += finalStatusW + 6
        }

        if !durationLabel.isHidden {
            let durW = ceil(measuredWidth(of: durationLabel))
            let maxDurW = max(0, rightEdge - leftX)
            durationLabel.frame = NSRect(x: leftX, y: footerY + 2.5, width: min(durW, maxDurW), height: 15)
        }
    }

    private func measuredWidth(of label: NSTextField) -> CGFloat {
        let font = label.font ?? NSFont.systemFont(ofSize: 12)
        let textWidth = (label.stringValue as NSString).size(withAttributes: [.font: font]).width
        return textWidth + 6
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
        case .error: return "error"
        }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        let hours = value / 3600
        let minutes = (value % 3600) / 60
        let secs = value % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
