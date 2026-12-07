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
}

/// Hairline waveform drawn from the GroqDictate app icon for the idle record button.
struct EmberHairlines: View {
    let color: Color
    private let heights: [CGFloat] = [0.22, 0.46, 0.8, 0.56, 1.0, 0.68, 0.36, 0.6, 0.28]

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: 2, height: 56 * heights[index])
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
