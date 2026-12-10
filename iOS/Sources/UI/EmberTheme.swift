import GroqDictateCore
import SwiftUI
import UIKit

/// Ember on system parts: two signal colours only.
/// Vermilion while the mic is open (and on the idle record button hairlines),
/// amber only as a symbol or button fill when the app needs the user (never text).
enum EmberTheme {
    private static func dynamic(dark: UInt32, light: UInt32) -> Color {
        func ui(_ hex: UInt32) -> UIColor {
            UIColor(
                red: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255,
                alpha: 1
            )
        }
        return Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? ui(dark) : ui(light)
        })
    }

    static let live = dynamic(dark: 0xF44C00, light: 0xE24400)
    static let need = dynamic(dark: 0xFFB224, light: 0xE08E00)
    static let needFill = Color(.sRGB, red: 1.0, green: 178.0 / 255.0, blue: 36.0 / 255.0, opacity: 1)
    /// The waveform's warm ink, the Mac panel's in dark mode.
    static let ink = dynamic(dark: 0xF3EFEA, light: 0x181615)
}

/// The app icon's hairline mark on the 88 pt record disc, in the dock and the keyboard.
struct EmberMark: View {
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

/// The hairline waveform the dock, the keyboard and the Mac panel share
/// (`WaveformShape`): dots at rest, vermilion while live, the held take with a
/// light passing over it while transcribing, dimmed ink once settled.
struct HairlineWaveform: View {
    enum Mode: Equatable {
        case rest, live, sweep, held
    }

    let mode: Mode
    let readings: WaveformReadings
    @State private var sweepStartedAt = Date()
    /// The moment the live bars stopped at, so the held take stays exactly where it was.
    @State private var frozenAt: TimeInterval?
    /// The Canvas gets plain colours resolved here: given the dynamic colours
    /// themselves, it drew nothing in light mode inside some keyboard hosts
    /// (Reminders' New Reminder sheet on iOS 18).
    @Environment(\.self) private var environment
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        TimelineView(.animation(paused: mode != .live && mode != .sweep)) { timeline in
            let sweepElapsed = max(0, timeline.date.timeIntervalSince(sweepStartedAt))
            Canvas { context, size in
                draw(in: &context, size: size, sweepElapsed: sweepElapsed)
            }
        }
        .onChange(of: mode) { oldMode, newMode in
            if newMode == .sweep { sweepStartedAt = Date() }
            if oldMode == .live { frozenAt = ProcessInfo.processInfo.systemUptime - WaveformReadings.displayLag }
            if newMode == .live { frozenAt = nil }
        }
        .accessibilityHidden(true)
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, sweepElapsed: TimeInterval) {
        guard size.width > 8, size.height > 4 else { return }
        let shapeMode: WaveformShape.Mode
        switch mode {
        case .rest: shapeMode = .rest
        case .live: shapeMode = .live
        case .sweep: shapeMode = .sweep(elapsed: sweepElapsed)
        case .held: shapeMode = .held
        }
        let time = mode == .live
            ? ProcessInfo.processInfo.systemUptime - WaveformReadings.displayLag
            : frozenAt ?? readings.newestAt
        let stroke = CGFloat(WaveformShape.strokeWidth)
        let bars = WaveformShape.bars(
            shapeMode, readings: readings, at: time, width: size.width,
            pitch: WaveformShape.pitch(onScale: displayScale)
        )
        let midY = size.height / 2
        let maxHalf = (size.height - stroke) / 2
        let ink = Color(EmberTheme.ink.resolve(in: environment))
        let live = Color(EmberTheme.live.resolve(in: environment))
        let style = StrokeStyle(lineWidth: stroke, lineCap: .round)

        // Whole device pixels: a gliding bar between pixels changes brightness as it moves.
        for bar in bars {
            let x = (CGFloat(bar.x) * displayScale).rounded() / displayScale
            let color = (bar.isLive ? live : ink).opacity(bar.opacity)
            if bar.height == 0 {
                let dot = CGRect(x: x - stroke / 2, y: midY - stroke / 2, width: stroke, height: stroke)
                context.fill(Path(ellipseIn: dot), with: .color(color))
            } else {
                let half = max(stroke / 2, CGFloat(bar.height) * maxHalf)
                var path = Path()
                path.move(to: CGPoint(x: x, y: midY - half))
                path.addLine(to: CGPoint(x: x, y: midY + half))
                context.stroke(path, with: .color(color), style: style)
            }
        }
    }
}

enum SessionDateFormatting {
    static func relativeTimestamp(for date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today, \(time)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(time)"
        }
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        return "\(day), \(time)"
    }
}
