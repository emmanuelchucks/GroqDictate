import GroqDictateCore
import SwiftUI
import UIKit

/// Everything the recorder dock shows. `ContentView` derives it from the model.
enum DockState: Equatable {
    /// Nothing recording; the last take, if any, is settled.
    case ready
    /// Record was tapped and the mic is opening. The model shows "Starting…" only if it's slow (`StartingCue`).
    case starting(showsCaption: Bool)
    /// The mic is open. `elapsed` counts the whole recording, across parts.
    case recording(elapsed: TimeInterval)
    /// A call or alarm took the mic; audio so far is safe. Stop still works; Resume continues.
    case paused(elapsed: TimeInterval)
    /// Resume was tapped and the mic is coming back.
    case resuming(elapsed: TimeInterval)
    /// Stopped; the last part is being transcribed (earlier parts already were).
    case transcribing(duration: TimeInterval)
    /// Transcribed and on the clipboard. Settles to `.ready` a few seconds later.
    case copied(duration: TimeInterval)
    /// Transcribed, but there was no speech in it.
    case noSpeech(duration: TimeInterval)
    /// Some part couldn't be transcribed. `reason` is a short line such as "Check connection".
    /// The state stays until Retry succeeds or a new recording starts.
    case failed(duration: TimeInterval, reason: String?, canRetry: Bool)
    /// Cancelled while recording; Undo keeps it for a few seconds, then it's deleted.
    case discarded(duration: TimeInterval)

    #if DEBUG
    /// A fixed state for screenshots where there is no microphone:
    /// launch with `-qa-recorder ready|starting|recording|paused|resuming|transcribing|copied|nospeech|failed|discarded`.
    static func forced(_ name: String?) -> DockState? {
        switch name {
        case "ready": return .ready
        case "starting": return .starting(showsCaption: true)
        case "recording": return .recording(elapsed: 67)
        case "paused": return .paused(elapsed: 67)
        case "resuming": return .resuming(elapsed: 67)
        case "transcribing": return .transcribing(duration: 67)
        case "copied": return .copied(duration: 67)
        case "nospeech": return .noSpeech(duration: 4)
        case "failed": return .failed(duration: 67, reason: "Check connection", canRetry: true)
        case "discarded": return .discarded(duration: 67)
        default: return nil
        }
    }
    #endif
}

/// What the dock can do. Record and Stop are one control: `toggleRecording`
/// starts a recording when none is running and stops it otherwise (also while paused).
struct DockActions {
    let toggleRecording: () -> Void
    let resume: () -> Void
    let retry: () -> Void
    /// Cancel while recording.
    let cancel: () -> Void
    /// Keep a cancelled take while Undo is offered.
    let undo: () -> Void
}

/// The recorder at the bottom of the home screen: the keyboard's instrument
/// (timer, hairline waveform, one-line status, record disc under the right
/// thumb) laid straight onto the dock, with no card around it.
///
/// Three fixed rows beside a fixed disc. The waveform's centre line runs at
/// the disc's centre, and Resume or Retry appear in one slot at the end of
/// the status row. A state changes what a slot shows, never where it sits.
struct RecorderDock: View {
    let state: DockState
    /// The mic's recent loudness (`WaveformReadings`). Updated only while recording
    /// and the app is on screen; kept after Stop so the take's shape stays.
    @ObservedObject var levels: RecorderLevels
    let actions: DockActions
    @State private var horizontalMargin: CGFloat = DockMetrics.horizontalMargin()

    var body: some View {
        let reading = DockReading(state)
        HStack(alignment: .center, spacing: DockMetrics.columnGap) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: reading.timer)
                    .font(DockMetrics.timerFont)
                    .monospacedDigit()
                    .foregroundStyle(reading.timerInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: DockMetrics.rowHeight, alignment: .top)

                HairlineWaveform(mode: reading.wave, readings: levels.readings.values)
                    .frame(height: DockMetrics.waveHeight)

                statusRow(reading)
                    .frame(height: DockMetrics.rowHeight)
            }

            discButton(reading)
        }
        .padding(.leading, horizontalMargin)
        // Puts the disc's right edge on the list's trailing margin while keeping
        // the halo's outer reach inside the margin.
        .padding(.trailing, max(0, horizontalMargin - DockMetrics.discHaloInset))
        .padding(.top, DockMetrics.top)
        .padding(.bottom, DockMetrics.bottom)
        .frame(maxWidth: .infinity)
        // The rows have fixed heights, so very large text sizes stop growing here.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .background(Color(uiColor: .systemBackground))
        .background(SystemMarginReader { horizontalMargin = $0 })
        .overlay(alignment: .top) { Divider() }
    }

    private func statusRow(_ reading: DockReading) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if let symbol = reading.symbol {
                    symbolImage(symbol)
                }
                Text(reading.status)
                    .foregroundStyle(reading.statusStyle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.subheadline.weight(reading.statusWeight))
            .frame(maxWidth: .infinity, alignment: .leading)

            if let action = reading.action {
                actionPill(action)
            }
        }
    }

    @ViewBuilder private func symbolImage(_ symbol: DockReading.Symbol) -> some View {
        switch symbol {
        case .checkmark:
            Image(systemName: "checkmark")
                .font(.footnote.weight(.bold))
        case .paused:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(EmberTheme.need)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(EmberTheme.need)
        }
    }

    @ViewBuilder private func actionPill(_ action: DockReading.Action) -> some View {
        switch action {
        case .resume(let enabled):
            // Stays in place while the mic comes back, so nothing blinks out under the thumb.
            DockPill(
                title: IOSAppStrings.Recording.resume, systemImage: "play.fill",
                fill: EmberTheme.needFill, ink: .black, action: actions.resume
            )
            .disabled(!enabled)
            .opacity(enabled ? 1 : DockMetrics.inertOpacity)
        case .retry:
            DockPill(
                title: IOSAppStrings.Transcription.retryShort, systemImage: "arrow.clockwise",
                fill: Color(uiColor: .label), ink: Color(uiColor: .systemBackground), action: actions.retry
            )
            .accessibilityLabel(IOSAppStrings.Transcription.retry)
        case .cancel:
            // Quiet beside the vermilion Stop: the keyboard's Cancel key, not a second signal.
            DockPill(
                title: IOSAppStrings.Recording.cancel, systemImage: "xmark",
                fill: Color(uiColor: .tertiarySystemFill), ink: .primary, action: actions.cancel
            )
        case .undo:
            DockPill(
                title: IOSAppStrings.Recording.undo, systemImage: "arrow.uturn.backward",
                fill: Color(uiColor: .label), ink: Color(uiColor: .systemBackground), action: actions.undo
            )
        }
    }

    private func discButton(_ reading: DockReading) -> some View {
        let level = CGFloat(levels.readings.values.last ?? 0)
        return Button(action: actions.toggleRecording) {
            DockDisc(face: reading.disc, level: level)
                // The whole column is the target, not just the circle.
                .frame(width: DockMetrics.discColumn, height: DockMetrics.readoutHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(DockDiscPressStyle())
        // The model takes no Stop while the mic is coming back.
        .disabled(reading.discInert)
        .opacity(reading.discInert ? DockMetrics.inertOpacity : 1)
        .accessibilityLabel(reading.disc == .record ? "Start recording" : "Stop recording")
    }
}

// MARK: - Metrics

private enum DockMetrics {
    static let top: CGFloat = 12
    static let bottom: CGFloat = 8
    static let columnGap: CGFloat = 16

    /// Timer row and status row are the same height, so the waveform's centre
    /// line sits at the middle of the readout, level with the disc's centre.
    static let rowHeight: CGFloat = 44
    static let waveHeight: CGFloat = 40
    static let readoutHeight: CGFloat = rowHeight * 2 + waveHeight

    /// The keyboard's disc, at the keyboard's size.
    static let discColumn: CGFloat = 102
    static let discDiameter: CGFloat = 88
    static let haloDiameter: CGFloat = 98
    static let discHaloInset: CGFloat = (discColumn - discDiameter) / 2

    static let timerFont = Font.system(size: 34, weight: .semibold)
    static let inertOpacity: Double = 0.45

    /// Matches `List(.plain)`'s system layout margin (16 pt on standard/Pro
    /// widths, 20 pt on wider widths such as iPhone XR and Pro Max).
    @MainActor
    static func horizontalMargin(in window: UIWindow? = nil) -> CGFloat {
        if let margin = window?.rootViewController?.systemMinimumLayoutMargins.leading, margin > 0 {
            return margin
        }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        if let margin = scene?.keyWindow?.rootViewController?.systemMinimumLayoutMargins.leading, margin > 0 {
            return margin
        }
        let width = scene?.screen.bounds.width ?? 0
        return width >= 414 ? 20 : 16
    }
}

/// Keeps the dock's horizontal margin synced with UIKit's `systemMinimumLayoutMargins`
/// across device widths and orientation changes.
private struct SystemMarginReader: UIViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> MarginView {
        let view = MarginView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: MarginView, context: Context) {
        uiView.onChange = onChange
        uiView.reportMargin()
    }

    final class MarginView: UIView {
        var onChange: ((CGFloat) -> Void)?
        private var lastReported: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportMargin()
        }

        override func layoutMarginsDidChange() {
            super.layoutMarginsDidChange()
            reportMargin()
        }

        func reportMargin() {
            guard let window else { return }
            let margin = DockMetrics.horizontalMargin(in: window)
            guard margin != lastReported else { return }
            lastReported = margin
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(margin)
            }
        }
    }
}

// MARK: - What each state shows

/// The dock's reading of a `DockState`: what each fixed slot shows.
private struct DockReading {
    enum Symbol {
        case checkmark, paused, warning
    }

    enum Ink {
        case live, primary, secondary
    }

    enum Action {
        case resume(enabled: Bool)
        case retry
        case cancel
        case undo
    }

    var timer: String
    var timerInk: HierarchicalShapeStyle
    var wave: HairlineWaveform.Mode
    var status: String
    var statusInk: Ink
    var symbol: Symbol? = nil
    var action: Action? = nil
    var disc: DockDisc.Face = .record
    var discInert = false

    var statusStyle: AnyShapeStyle {
        switch statusInk {
        case .live: return AnyShapeStyle(EmberTheme.live)
        case .primary: return AnyShapeStyle(.primary)
        case .secondary: return AnyShapeStyle(.secondary)
        }
    }

    /// Waiting states read lighter than live ones and outcomes, as on the keyboard.
    var statusWeight: Font.Weight {
        statusInk == .secondary ? .medium : .semibold
    }
}

private extension DockReading {
    init(_ state: DockState) {
        switch state {
        case .ready:
            self.init(
                timer: TimeInterval(0).formattedDuration, timerInk: .tertiary, wave: .rest,
                status: IOSAppStrings.Recording.ready, statusInk: .secondary
            )
        case .starting(let showsCaption):
            self.init(
                timer: TimeInterval(0).formattedDuration, timerInk: .tertiary, wave: .rest,
                status: showsCaption ? SharedStrings.starting : "", statusInk: .secondary, discInert: true
            )
        case .recording(let elapsed):
            self.init(
                timer: elapsed.formattedDuration, timerInk: .primary, wave: .live,
                status: IOSAppStrings.Recording.recording, statusInk: .live, action: .cancel, disc: .stop
            )
        case .paused(let elapsed):
            self.init(
                timer: elapsed.formattedDuration, timerInk: .primary, wave: .held,
                status: IOSAppStrings.Recording.paused, statusInk: .primary, symbol: .paused,
                action: .resume(enabled: true), disc: .stopPaused
            )
        case .resuming(let elapsed):
            self.init(
                timer: elapsed.formattedDuration, timerInk: .primary, wave: .held,
                status: IOSAppStrings.Recording.resuming, statusInk: .secondary,
                action: .resume(enabled: false), disc: .stopPaused, discInert: true
            )
        case .transcribing(let duration):
            self.init(
                timer: duration.formattedDuration, timerInk: .secondary, wave: .sweep,
                status: IOSAppStrings.Recording.transcribing, statusInk: .secondary
            )
        case .copied(let duration):
            self.init(
                timer: duration.formattedDuration, timerInk: .primary, wave: .held,
                status: IOSAppStrings.Recording.copied, statusInk: .primary, symbol: .checkmark
            )
        case .noSpeech(let duration):
            self.init(
                timer: duration.formattedDuration, timerInk: .secondary, wave: .held,
                status: SharedStrings.noSpeech, statusInk: .primary
            )
        case .failed(let duration, let reason, let canRetry):
            // The take stays on show (its length and shape) beside what went wrong: it is saved.
            self.init(
                timer: duration.formattedDuration, timerInk: .secondary, wave: .held,
                status: reason ?? IOSAppStrings.Recording.notTranscribed, statusInk: .primary, symbol: .warning,
                action: canRetry ? .retry : nil
            )
        case .discarded(let duration):
            self.init(
                timer: duration.formattedDuration, timerInk: .secondary, wave: .held,
                status: IOSAppStrings.Recording.discarded, statusInk: .secondary, action: .undo
            )
        }
    }
}

// MARK: - Record disc

/// Record and Stop: one disc, one place.
private struct DockDisc: View {
    enum Face: Equatable {
        /// Ready to record: the app icon's hairlines.
        case record
        /// The mic is open: vermilion, with a halo that breathes with the voice.
        case stop
        /// Paused: still Stop, with the paused state's amber ring.
        case stopPaused
    }

    let face: Face
    /// The latest loudness reading, 0...1.
    let level: CGFloat

    var body: some View {
        ZStack {
            switch face {
            case .record:
                Circle()
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .frame(width: DockMetrics.discDiameter, height: DockMetrics.discDiameter)
                Circle()
                    .strokeBorder(Color(uiColor: .separator), lineWidth: 1)
                    .frame(width: DockMetrics.discDiameter, height: DockMetrics.discDiameter)
                EmberMark(color: EmberTheme.live)
            case .stop:
                Circle()
                    .stroke(EmberTheme.live.opacity(0.40), lineWidth: 1.5)
                    .frame(
                        width: DockMetrics.haloDiameter + 4 * level,
                        height: DockMetrics.haloDiameter + 4 * level
                    )
                    .animation(.easeOut(duration: 0.1), value: level)
                Circle()
                    .fill(EmberTheme.live)
                    .frame(width: DockMetrics.discDiameter, height: DockMetrics.discDiameter)
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 28, height: 28)
            case .stopPaused:
                Circle()
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .frame(width: DockMetrics.discDiameter, height: DockMetrics.discDiameter)
                Circle()
                    .strokeBorder(EmberTheme.need, lineWidth: 2)
                    .frame(width: DockMetrics.discDiameter, height: DockMetrics.discDiameter)
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(Color(uiColor: .label))
                    .frame(width: 28, height: 28)
            }
        }
        // The halo's widest reach, so it never pushes on anything.
        .frame(width: DockMetrics.discColumn, height: DockMetrics.discColumn)
    }
}

private struct DockDiscPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Resume and Retry

/// The one action slot at the end of the status row. The capsule is 34 pt
/// tall; the row's full 44 pt is the touch target.
private struct DockPill: View {
    let title: String
    let systemImage: String
    let fill: Color
    let ink: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.bold))
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 15)
            .frame(height: 34)
            .background(fill, in: Capsule())
            .frame(height: DockMetrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(DockPillPressStyle())
        .fixedSize()
    }
}

private struct DockPillPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
