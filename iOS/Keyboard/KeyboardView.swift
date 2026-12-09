import GroqDictateCore
import SwiftUI
import UIKit

struct KeyboardKeys {
    let showsGlobe: Bool
    let nextKeyboard: () -> Void
    let insert: (String) -> Void
    let deleteBackward: () -> Void
}

/// The app's recorder dock as a card (timer, waveform and status beside the
/// record disc, with Cancel, Undo or Retry at the end of the status line) over
/// one bar of keys: delete, space, return. Delete sits at the far left, away
/// from return. Every key keeps its place in every state, so nothing moves.
struct KeyboardView: View {
    static let height: CGFloat = 226

    @ObservedObject var dictation: KeyboardDictation
    let keys: KeyboardKeys

    @State private var capturedDuration: TimeInterval = 0
    @State private var hasCapturedDuration = false
    @State private var transcribingStartedAt: Date = .now
    @State private var editedSinceInsert = false

    var body: some View {
        VStack(spacing: Metrics.rowSpacing) {
            panel
            keyBar
        }
        .padding(.horizontal, Metrics.outerHorizontal)
        .padding(.top, Metrics.outerTop)
        .padding(.bottom, Metrics.outerBottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: dictation.phase) { oldPhase, newPhase in
            if case .recording(let since) = oldPhase {
                capturedDuration = max(0, Date().timeIntervalSince(since))
                hasCapturedDuration = true
            }
            switch newPhase {
            case .starting:
                capturedDuration = 0
                hasCapturedDuration = false
            case .recording(let since):
                capturedDuration = max(0, Date().timeIntervalSince(since))
                hasCapturedDuration = true
            case .transcribing:
                transcribingStartedAt = Date()
            case .inserted:
                editedSinceInsert = false
            case .ready, .failed, .blocked:
                break
            }
        }
    }

    // MARK: - Panel and key bar

    private var panel: some View {
        HStack(spacing: 10) {
            readoutContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            recordDisc
                .frame(width: Metrics.rightColumnWidth)
                .frame(maxHeight: .infinity)
        }
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(CardSurface())
    }

    private var keyBar: some View {
        HStack(spacing: Metrics.keySpacing) {
            if keys.showsGlobe {
                globeKey
                    .frame(width: Metrics.globeKeyWidth)
            }
            deleteKey
                .frame(width: Metrics.rightColumnWidth)
            spaceKey
            returnKey
                .frame(width: Metrics.rightColumnWidth)
        }
        .frame(height: Metrics.keyHeight)
    }

    private var globeKey: some View {
        KeyButton(kind: .function, isDisabled: false, action: keys.nextKeyboard) {
            Image(systemName: "globe")
                .font(.system(size: 17, weight: .regular))
        }
        .accessibilityLabel("Next keyboard")
    }

    private var spaceKey: some View {
        KeyButton(kind: .letter, isDisabled: isEditingDisabled) {
            editedSinceInsert = true
            keys.insert(" ")
        } label: {
            Text("space")
        }
    }

    private var returnKey: some View {
        KeyButton(kind: .function, isDisabled: isEditingDisabled) {
            editedSinceInsert = true
            keys.insert("\n")
        } label: {
            Text("return")
        }
    }

    private var deleteKey: some View {
        DeleteKey(isDisabled: isEditingDisabled) {
            editedSinceInsert = true
            keys.deleteBackward()
        }
    }

    /// The status line's one action slot, as in the app's dock: Cancel while
    /// capturing, Undo after an insert, Retry for a failed take.
    @ViewBuilder private var statusAction: some View {
        if case .failed = dictation.phase {
            if dictation.canRetry {
                RetryPill(action: dictation.retry)
            }
        } else if isActiveCapture {
            SlotPill(
                title: IOSAppStrings.Recording.cancel, systemImage: "xmark",
                prominent: false, isDisabled: dictation.phase == .starting
            ) {
                dictation.cancel()
            }
            .accessibilityLabel("Cancel dictation")
        } else if canShowUndo {
            SlotPill(
                title: IOSAppStrings.Recording.undo, systemImage: "arrow.uturn.backward",
                prominent: true, isDisabled: false
            ) {
                editedSinceInsert = true
                dictation.undoLastInsert()
            }
            .accessibilityLabel("Undo last dictation")
        }
    }

    @ViewBuilder
    private var readoutContent: some View {
        switch dictation.phase {
        case .blocked(let message):
            blockedReadout(message: message)
        case .ready, .starting, .recording, .transcribing, .inserted, .failed:
            instrumentReadout
        }
    }

    private var instrumentReadout: some View {
        VStack(alignment: .leading, spacing: 0) {
            timerRow
                .frame(height: 34, alignment: .leading)

            Spacer(minLength: 0)

            HairlineWaveform(
                phase: dictation.phase,
                levels: dictation.levels,
                transcribingStartedAt: transcribingStartedAt
            )
            .frame(maxWidth: .infinity)
            .frame(height: 38)

            Spacer(minLength: 0)

            // Tall enough for Retry at its end, so a failed take keeps the same layout.
            HStack(spacing: 8) {
                statusCaption
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                statusAction
            }
            .frame(height: 36)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var timerRow: some View {
        switch dictation.phase {
        case .ready, .starting:
            Text(DurationFormatting.format(0))
                .font(Self.timerFont)
                .monospacedDigit()
                .foregroundStyle(Color(uiColor: .tertiaryLabel))

        case .recording(let since):
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(DurationFormatting.format(max(0, context.date.timeIntervalSince(since))))
                    .font(Self.timerFont)
                    .monospacedDigit()
                    .foregroundStyle(Color(uiColor: .label))
            }

        case .transcribing, .inserted, .failed:
            // The length of the take just recorded; a take reopened for Retry has none to show.
            Text(DurationFormatting.format(capturedDuration))
                .font(Self.timerFont)
                .monospacedDigit()
                .foregroundStyle(Color(uiColor: dictation.phase == .inserted ? .label : .secondaryLabel))
                .opacity(hasCapturedDuration ? 1 : 0)

        case .blocked:
            EmptyView()
        }
    }

    private static let timerFont = Font.system(size: 31, weight: .semibold)

    @ViewBuilder
    private var statusCaption: some View {
        switch dictation.phase {
        case .ready:
            Text(IOSAppStrings.Recording.ready)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(uiColor: .secondaryLabel))

        case .starting:
            Text(KeyboardStrings.starting)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(uiColor: .secondaryLabel))

        case .recording:
            Text(IOSAppStrings.Recording.recording)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(EmberTheme.live)

        case .transcribing:
            Text(IOSAppStrings.Recording.transcribing)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(uiColor: .secondaryLabel))

        case .inserted:
            HStack(spacing: 5) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11.5, weight: .bold))
                Text(KeyboardStrings.inserted)
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(Color(uiColor: .label))

        case .failed(let message):
            // The reason, then what to do about it, on one line, as in the app's dock.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(EmberTheme.need)
                Text(message)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .label))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }

        case .blocked:
            EmptyView()
        }
    }

    private func blockedReadout(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(EmberTheme.need)
                .padding(.top, 2)
            Text(message)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .lineLimit(4)
                .minimumScaleFactor(0.9)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var recordDisc: some View {
        let liveLevel = CGFloat(dictation.levels.last ?? 0)
        return Button(action: dictation.toggle) {
            RecordDiscFace(phase: dictation.phase, liveLevel: liveLevel)
        }
        .buttonStyle(RecordDiscButtonStyle(isEnabled: isRecordEnabled))
        .disabled(!isRecordEnabled)
        .accessibilityLabel(isRecordingOrStarting ? "Stop and insert" : "Dictate")
    }

    // MARK: - Phase Queries

    private var isActiveCapture: Bool {
        switch dictation.phase {
        case .starting, .recording, .transcribing:
            return true
        case .ready, .inserted, .failed, .blocked:
            return false
        }
    }

    private var isEditingDisabled: Bool {
        isActiveCapture
    }

    private var isRecordingOrStarting: Bool {
        switch dictation.phase {
        case .starting, .recording:
            return true
        case .ready, .transcribing, .inserted, .failed, .blocked:
            return false
        }
    }

    private var canShowUndo: Bool {
        guard dictation.lastInserted != nil, !editedSinceInsert else { return false }
        switch dictation.phase {
        case .ready, .inserted:
            return true
        case .starting, .recording, .transcribing, .failed, .blocked:
            return false
        }
    }

    private var isRecordEnabled: Bool {
        switch dictation.phase {
        case .ready, .recording, .inserted, .failed:
            return true
        case .starting, .transcribing, .blocked:
            return false
        }
    }
}

// MARK: - Metrics

private enum Metrics {
    static let outerHorizontal: CGFloat = 6
    static let outerTop: CGFloat = 6
    static let outerBottom: CGFloat = 4
    static let rowSpacing: CGFloat = 8
    static let keySpacing: CGFloat = 6
    static let keyHeight: CGFloat = 42
    static let globeKeyWidth: CGFloat = 42
    static let rightColumnWidth: CGFloat = 102
    static let discDiameter: CGFloat = 88
    static let haloBaseDiameter: CGFloat = 98
}

// MARK: - Disc Views

private struct RecordDiscFace: View {
    let phase: KeyboardDictation.Phase
    let liveLevel: CGFloat

    var body: some View {
        ZStack {
            switch phase {
            case .recording:
                Circle()
                    .stroke(EmberTheme.live.opacity(0.40), lineWidth: 1.5)
                    .frame(
                        width: Metrics.haloBaseDiameter + 4 * liveLevel,
                        height: Metrics.haloBaseDiameter + 4 * liveLevel
                    )
                    .animation(.easeOut(duration: 0.1), value: liveLevel)
                Circle()
                    .fill(EmberTheme.live)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(.white)
                    .frame(width: 28, height: 28)

            case .starting:
                Circle()
                    .stroke(EmberTheme.live.opacity(0.45), lineWidth: 1.5)
                    .frame(width: Metrics.haloBaseDiameter, height: Metrics.haloBaseDiameter)
                Circle()
                    .fill(ConsolePalette.surfaceFill)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                    .shadow(color: ConsolePalette.surfaceShadow, radius: 0, y: 1)
                DiscHairlines(color: EmberTheme.live.opacity(0.72))

            case .transcribing:
                Circle()
                    .fill(ConsolePalette.surfaceFill)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                    .shadow(color: ConsolePalette.surfaceShadow, radius: 0, y: 1)
                Circle()
                    .strokeBorder(ConsolePalette.discBorder, lineWidth: 1)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                DiscHairlines(color: Color(uiColor: .tertiaryLabel))

            case .blocked:
                Circle()
                    .fill(ConsolePalette.surfaceFill)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                Circle()
                    .strokeBorder(ConsolePalette.discBorder.opacity(0.55), lineWidth: 1)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                DiscHairlines(color: Color(uiColor: .quaternaryLabel))

            case .ready, .inserted, .failed:
                Circle()
                    .fill(ConsolePalette.surfaceFill)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                    .shadow(color: ConsolePalette.surfaceShadow, radius: 0, y: 1)
                Circle()
                    .strokeBorder(ConsolePalette.discBorder, lineWidth: 1)
                    .frame(width: Metrics.discDiameter, height: Metrics.discDiameter)
                DiscHairlines(color: EmberTheme.live)
            }
        }
        // Matches rightColumnWidth so the live halo never clips or shifts neighbors.
        .frame(width: Metrics.rightColumnWidth, height: Metrics.rightColumnWidth)
        .contentShape(Circle())
    }
}

private struct RecordDiscButtonStyle: ButtonStyle {
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && isEnabled ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct DiscHairlines: View {
    let color: Color
    private static let heights: [CGFloat] = [0.22, 0.46, 0.8, 0.56, 1.0, 0.68, 0.36, 0.6, 0.28]

    var body: some View {
        HStack(alignment: .center, spacing: 4.5) {
            ForEach(Self.heights.indices, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: 2, height: 38 * Self.heights[index])
            }
        }
    }
}

// MARK: - Hairline Waveform

private struct HairlineWaveform: View {
    let phase: KeyboardDictation.Phase
    let levels: [Float]
    let transcribingStartedAt: Date

    var body: some View {
        TimelineView(.animation(paused: phase != .transcribing)) { timeline in
            let sweepElapsed = max(0, timeline.date.timeIntervalSince(transcribingStartedAt))
            Canvas { context, size in
                drawBars(in: &context, size: size, sweepElapsed: sweepElapsed)
            }
        }
        .accessibilityHidden(true)
    }

    private func drawBars(in context: inout GraphicsContext, size: CGSize, sweepElapsed: TimeInterval) {
        guard size.width > 8, size.height > 4 else { return }

        let strokeWidth: CGFloat = 1.5
        let minPitch: CGFloat = 3.4
        let maxBars = max(16, Int(floor(size.width / minPitch)))
        let count = min(max(1, levels.count), maxBars)
        let pitch = count > 1 ? (size.width - strokeWidth) / CGFloat(count - 1) : 0
        let startX = strokeWidth / 2
        let midY = size.height / 2
        let maxHalfH = max(strokeWidth / 2, (size.height - strokeWidth) / 2)
        let sampleOffset = max(0, levels.count - count)
        let hasRecordedSignal = levels.contains { $0 > 0.03 }

        switch phase {
        case .ready:
            drawDots(
                in: &context,
                count: count,
                startX: startX,
                pitch: pitch,
                midY: midY,
                diameter: strokeWidth
            )

        case .starting:
            if hasRecordedSignal {
                drawLiveVoice(
                    in: &context,
                    count: count,
                    sampleOffset: sampleOffset,
                    startX: startX,
                    pitch: pitch,
                    midY: midY,
                    maxHalfH: maxHalfH,
                    strokeWidth: strokeWidth
                )
            } else {
                drawDots(
                    in: &context,
                    count: count,
                    startX: startX,
                    pitch: pitch,
                    midY: midY,
                    diameter: strokeWidth
                )
            }

        case .recording:
            drawLiveVoice(
                in: &context,
                count: count,
                sampleOffset: sampleOffset,
                startX: startX,
                pitch: pitch,
                midY: midY,
                maxHalfH: maxHalfH,
                strokeWidth: strokeWidth
            )

        case .transcribing:
            let cycle = CGFloat((sweepElapsed * 0.65).truncatingRemainder(dividingBy: 1.3))
            let sweepCenter = (cycle - 0.15) * size.width
            let sweepSigma = max(18, size.width * 0.18)
            let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round)

            for i in 0..<count {
                let x = startX + CGFloat(i) * pitch
                let edge = Self.edgeTaper(index: i, count: count)
                let shape = Self.settledLevel(
                    index: i,
                    sampleOffset: sampleOffset,
                    levels: levels,
                    hasRecordedSignal: hasRecordedSignal
                )
                let amplitude = max(strokeWidth / 2, shape * edge * maxHalfH)
                let dist = (x - sweepCenter) / sweepSigma
                let glow = Double(0.22 + 0.74 * exp(-(dist * dist)))

                var path = Path()
                path.move(to: CGPoint(x: x, y: midY - amplitude))
                path.addLine(to: CGPoint(x: x, y: midY + amplitude))
                context.stroke(path, with: .color(ConsolePalette.waveformInk.opacity(glow)), style: style)
            }

        case .inserted, .failed:
            // The take, held still: inserted, or kept for Retry.
            let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
            let shading = GraphicsContext.Shading.color(ConsolePalette.waveformInk.opacity(0.40))

            for i in 0..<count {
                let x = startX + CGFloat(i) * pitch
                let edge = Self.edgeTaper(index: i, count: count)
                let shape = Self.settledLevel(
                    index: i,
                    sampleOffset: sampleOffset,
                    levels: levels,
                    hasRecordedSignal: hasRecordedSignal
                )
                let amplitude = max(strokeWidth / 2, shape * edge * maxHalfH)

                var path = Path()
                path.move(to: CGPoint(x: x, y: midY - amplitude))
                path.addLine(to: CGPoint(x: x, y: midY + amplitude))
                context.stroke(path, with: shading, style: style)
            }

        case .blocked:
            break
        }
    }

    private func drawDots(
        in context: inout GraphicsContext,
        count: Int,
        startX: CGFloat,
        pitch: CGFloat,
        midY: CGFloat,
        diameter: CGFloat
    ) {
        let radius = diameter / 2
        let shading = GraphicsContext.Shading.color(ConsolePalette.waveformInk.opacity(0.28))
        for i in 0..<count {
            let x = startX + CGFloat(i) * pitch
            let rect = CGRect(x: x - radius, y: midY - radius, width: diameter, height: diameter)
            context.fill(Path(ellipseIn: rect), with: shading)
        }
    }

    private func drawLiveVoice(
        in context: inout GraphicsContext,
        count: Int,
        sampleOffset: Int,
        startX: CGFloat,
        pitch: CGFloat,
        midY: CGFloat,
        maxHalfH: CGFloat,
        strokeWidth: CGFloat
    ) {
        let style = StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
        for i in 0..<count {
            let raw = max(0, min(1, CGFloat(levels[sampleOffset + i])))
            let edge = Self.edgeTaper(index: i, count: count)
            let amplitude = max(strokeWidth / 2, (0.08 + 0.92 * raw) * edge * maxHalfH)
            let alpha = raw > 0.02 ? Double(0.55 + 0.45 * raw) : 0.38

            let x = startX + CGFloat(i) * pitch
            var path = Path()
            path.move(to: CGPoint(x: x, y: midY - amplitude))
            path.addLine(to: CGPoint(x: x, y: midY + amplitude))
            context.stroke(path, with: .color(EmberTheme.live.opacity(alpha)), style: style)
        }
    }

    private static func settledLevel(
        index i: Int,
        sampleOffset: Int,
        levels: [Float],
        hasRecordedSignal: Bool
    ) -> CGFloat {
        if hasRecordedSignal {
            let raw = max(0, min(1, CGFloat(levels[sampleOffset + i])))
            return 0.12 + 0.78 * raw
        }
        return calmEnvelope(index: i) * 0.85
    }

    private static func edgeTaper(index i: Int, count: Int) -> CGFloat {
        let ratio = (Double(i) + 0.5) / Double(max(1, count))
        return CGFloat(pow(sin(.pi * ratio), 0.6))
    }

    private static func calmEnvelope(index i: Int) -> CGFloat {
        let a = 0.5 + 0.5 * sin(Double(i) * 0.42 + 1.1)
        let b = 0.5 + 0.5 * sin(Double(i) * 0.19 + 0.4)
        return CGFloat(0.24 + 0.66 * (0.6 * a + 0.4 * b))
    }
}

// MARK: - Error Retry Pill

private struct RetryPill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .bold))
                Text(IOSAppStrings.Transcription.retryShort)
                    .font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 13)
            .frame(height: 31)
        }
        .buttonStyle(RetryPillButtonStyle())
    }
}

private struct RetryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(ConsolePalette.prominentPillInk)
            .background(
                ConsolePalette.prominentPillFill(pressed: configuration.isPressed),
                in: Capsule()
            )
            .frame(minHeight: 36)
            .contentShape(Rectangle())
    }
}

/// The status line's quiet (Cancel) or prominent (Undo) pill, the same size as Retry.
private struct SlotPill: View {
    let title: String
    let systemImage: String
    let prominent: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .bold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 13)
            .frame(height: 31)
        }
        .buttonStyle(SlotPillButtonStyle(prominent: prominent, isDisabled: isDisabled))
        .disabled(isDisabled)
    }
}

private struct SlotPillButtonStyle: ButtonStyle {
    let prominent: Bool
    let isDisabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if prominent {
                configuration.label
                    .foregroundStyle(ConsolePalette.prominentPillInk)
                    .background(ConsolePalette.prominentPillFill(pressed: configuration.isPressed), in: Capsule())
            } else {
                configuration.label
                    .foregroundStyle(isDisabled ? ConsolePalette.disabledKeyInk : Color(uiColor: .label))
                    .background(
                        KeyStyle.function.fill(pressed: configuration.isPressed && !isDisabled, disabled: isDisabled),
                        in: Capsule()
                    )
            }
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

private struct CardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                ConsolePalette.surfaceFill,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ConsolePalette.surfaceBorder, lineWidth: 1)
            }
            .shadow(color: ConsolePalette.surfaceShadow, radius: 0, y: 1)
    }
}

// MARK: - Palette & System Keys

private enum ConsolePalette {
    static let surfaceFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 17.0 / 255.0, green: 15.0 / 255.0, blue: 14.0 / 255.0, alpha: 1)
            : .white
    })

    static let surfaceBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.10)
            : UIColor(white: 0, alpha: 0.08)
    })

    static let discBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.14)
            : UIColor(white: 0, alpha: 0.10)
    })

    static let surfaceShadow = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .clear
            : .black.withAlphaComponent(0.10)
    })

    static let waveformInk = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 243.0 / 255.0, green: 239.0 / 255.0, blue: 234.0 / 255.0, alpha: 1)
            : UIColor(red: 24.0 / 255.0, green: 22.0 / 255.0, blue: 21.0 / 255.0, alpha: 1)
    })

    static let prominentPillInk = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 16.0 / 255.0, green: 14.0 / 255.0, blue: 13.0 / 255.0, alpha: 1)
            : .white
    })

    static let disabledKeyInk = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.27)
            : UIColor(white: 0, alpha: 0.27)
    })

    static func prominentPillFill(pressed: Bool) -> Color {
        Color(UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(
                    red: 243.0 / 255.0,
                    green: 239.0 / 255.0,
                    blue: 234.0 / 255.0,
                    alpha: pressed ? 0.82 : 1.0
                )
            }
            return UIColor(
                red: 24.0 / 255.0,
                green: 22.0 / 255.0,
                blue: 21.0 / 255.0,
                alpha: pressed ? 0.78 : 1.0
            )
        })
    }
}

private enum KeyStyle {
    case letter
    case function

    func fill(pressed: Bool, disabled: Bool) -> Color {
        switch self {
        case .letter:
            return Color(UIColor { traits in
                if traits.userInterfaceStyle == .dark {
                    if disabled { return UIColor(white: 0.215, alpha: 1) }
                    return UIColor(white: pressed ? 0.50 : 0.36, alpha: 1)
                }
                if disabled { return UIColor(red: 0.885, green: 0.895, blue: 0.91, alpha: 1) }
                return pressed ? UIColor(white: 0.88, alpha: 1) : .white
            })

        case .function:
            return Color(UIColor { traits in
                if traits.userInterfaceStyle == .dark {
                    if disabled { return UIColor(white: 0.195, alpha: 1) }
                    return UIColor(white: pressed ? 0.36 : 0.24, alpha: 1)
                }
                if disabled { return UIColor(red: 0.75, green: 0.77, blue: 0.80, alpha: 1) }
                return pressed
                    ? .white
                    : UIColor(red: 0.68, green: 0.70, blue: 0.74, alpha: 1)
            })
        }
    }

    static let shadow = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .black.withAlphaComponent(0.32)
            : .black.withAlphaComponent(0.22)
    })
}

private struct KeyButton<Label: View>: View {
    let kind: KeyStyle
    let isDisabled: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
        }
        .buttonStyle(KeyCapButtonStyle(kind: kind, isDisabled: isDisabled))
        .disabled(isDisabled)
    }
}

private struct KeyCapButtonStyle: ButtonStyle {
    let kind: KeyStyle
    let isDisabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDisabled
        return configuration.label
            .font(.system(size: 16.5, weight: .regular))
            .foregroundStyle(isDisabled ? ConsolePalette.disabledKeyInk : Color(uiColor: .label))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                kind.fill(pressed: pressed, disabled: isDisabled),
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .shadow(color: isDisabled ? .clear : KeyStyle.shadow, radius: 0, y: 1)
            .contentShape(Rectangle())
    }
}

/// Deletes once on touch-down and repeats while held; @GestureState guarantees cleanup if iOS cancels the touch.
private struct DeleteKey: View {
    let isDisabled: Bool
    let deleteBackward: () -> Void
    @GestureState private var isPressing = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        let activePress = isPressing && !isDisabled
        Image(systemName: activePress ? "delete.left.fill" : "delete.left")
            .font(.system(size: 17.5, weight: .regular))
            .foregroundStyle(isDisabled ? ConsolePalette.disabledKeyInk : Color(uiColor: .label))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                KeyStyle.function.fill(pressed: activePress, disabled: isDisabled),
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .shadow(color: isDisabled ? .clear : KeyStyle.shadow, radius: 0, y: 1)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { _, state, _ in
                        state = true
                    }
            )
            .allowsHitTesting(!isDisabled)
            .onChange(of: isPressing) { _, pressing in
                if pressing && !isDisabled {
                    startRepeating()
                } else {
                    stopRepeating()
                }
            }
            .onChange(of: isDisabled) { _, disabled in
                if disabled {
                    stopRepeating()
                }
            }
            .onDisappear {
                stopRepeating()
            }
            .disabled(isDisabled)
            .accessibilityLabel("Delete")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                guard !isDisabled else { return }
                deleteBackward()
            }
    }

    private func startRepeating() {
        stopRepeating()
        deleteBackward()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(420))
            while !Task.isCancelled {
                deleteBackward()
                try? await Task.sleep(for: .milliseconds(85))
            }
        }
    }

    private func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}
