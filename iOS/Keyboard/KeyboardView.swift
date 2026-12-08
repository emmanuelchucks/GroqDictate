import GroqDictateCore
import SwiftUI

struct KeyboardKeys {
    let showsGlobe: Bool
    let nextKeyboard: () -> Void
    let insert: (String) -> Void
    let deleteBackward: () -> Void
}

/// A status line, one wide pad to record on, and the keys needed around a
/// dictation, at the system keyboard's height so the page doesn't jump when
/// switching to it. The status line keeps its height so the pad never moves.
struct KeyboardView: View {
    @ObservedObject var dictation: KeyboardDictation
    let keys: KeyboardKeys

    var body: some View {
        VStack(spacing: 0) {
            status
                .frame(height: 42)
                .padding(.horizontal, 16)

            recordPad
                .padding(.horizontal, 4)

            HStack(spacing: 6) {
                if keys.showsGlobe {
                    KeyButton(kind: .function, action: keys.nextKeyboard) {
                        Image(systemName: "globe")
                    }
                    .frame(width: 46)
                }
                KeyButton(kind: .letter, action: { keys.insert(" ") }) {
                    Text("space")
                }
                DeleteKey(deleteBackward: keys.deleteBackward)
                    .frame(width: 42)
                KeyButton(kind: .function, action: { keys.insert("\n") }) {
                    Text("return")
                }
                .frame(width: 97)
            }
            .frame(height: 45)
            .padding(.horizontal, 4)
            .padding(.top, 10)
            .padding(.bottom, 5)
        }
        .padding(.top, 4)
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 8) {
            switch dictation.phase {
            case .ready:
                EmptyView()
            case .starting:
                ProgressView()
            case .recording(let since):
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(DurationFormatting.format(context.date.timeIntervalSince(since)))
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(EmberTheme.live)
                }
            case .transcribing:
                ProgressView()
                Text(IOSAppStrings.Recording.transcribing)
                    .font(.callout.weight(.semibold))
            case .inserted:
                Image(systemName: "checkmark").fontWeight(.bold)
                Text(KeyboardStrings.inserted)
                    .font(.callout.weight(.semibold))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(EmberTheme.need)
                Text(message)
                    .font(.callout)
                    .lineLimit(1)
                if dictation.canRetry {
                    Button(KeyboardStrings.retry, action: dictation.retry)
                        .font(.callout.weight(.semibold))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(.primary)
                        .controlSize(.small)
                }
            case .blocked(let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
    }

    private var recordPad: some View {
        Button(action: dictation.toggle) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isRecording ? EmberTheme.live : KeyStyle.letter.fill)
                    .shadow(color: KeyStyle.shadow, radius: 0, y: 1)
                if isRecording {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.white)
                        .frame(width: 32, height: 32)
                } else {
                    EmberHairlines(color: EmberTheme.live)
                        .scaleEffect(0.8)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isRecordEnabled)
        .opacity(isRecordEnabled ? 1 : 0.4)
        .accessibilityLabel(isRecording ? "Stop dictating" : "Dictate")
    }

    private var isRecording: Bool {
        if case .recording = dictation.phase { return true }
        return false
    }

    private var isRecordEnabled: Bool {
        switch dictation.phase {
        case .ready, .recording, .inserted, .failed: return true
        case .starting, .transcribing, .blocked: return false
        }
    }
}

/// The system keyboard's key colours.
private enum KeyStyle {
    case letter, function

    var fill: Color {
        switch self {
        case .letter:
            return Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.42, alpha: 1) : .white })
        case .function:
            return Color(UIColor {
                $0.userInterfaceStyle == .dark
                    ? UIColor(white: 0.27, alpha: 1)
                    : UIColor(red: 0.67, green: 0.70, blue: 0.74, alpha: 1)
            })
        }
    }

    static let shadow = Color(UIColor {
        $0.userInterfaceStyle == .dark ? .black.withAlphaComponent(0.35) : UIColor(white: 0.53, alpha: 1)
    })
}

private extension View {
    func key(_ style: KeyStyle) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(style.fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .shadow(color: KeyStyle.shadow, radius: 0, y: 1)
            .contentShape(Rectangle())
    }
}

private struct KeyButton<Label: View>: View {
    let kind: KeyStyle
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .key(kind)
        }
        .buttonStyle(.plain)
    }
}

/// Deletes once on touch and repeats while held, like the system delete key.
private struct DeleteKey: View {
    let deleteBackward: () -> Void
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: repeatTask == nil ? "delete.left" : "delete.left.fill")
            .font(.system(size: 17))
            .key(.function)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard repeatTask == nil else { return }
                        deleteBackward()
                        repeatTask = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            while !Task.isCancelled {
                                deleteBackward()
                                try? await Task.sleep(for: .milliseconds(90))
                            }
                        }
                    }
                    .onEnded { _ in
                        repeatTask?.cancel()
                        repeatTask = nil
                    }
            )
            .accessibilityLabel("Delete")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { deleteBackward() }
    }
}
