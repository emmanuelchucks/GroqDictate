import GroqDictateCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: GroqDictateAppModel
    @State private var showingSettings = false
    @State private var sessionToDelete: RecordingSession?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.sessions) { session in
                    NavigationLink {
                        SessionDetailView(sessionID: session.id, model: model)
                    } label: {
                        SessionRow(
                            session: session,
                            text: model.text(of: session),
                            liveDuration: session.id == model.currentSessionID ? model.elapsed : nil,
                            isOnClipboard: model.isOnClipboard(session.id)
                        )
                    }
                    .swipeActions {
                        if model.canDelete(session) {
                            // Not role: .destructive, which removes the row before the confirmation.
                            Button("Delete", systemImage: "trash") { sessionToDelete = session }
                                .tint(.red)
                        }
                    }
                }
                .listSectionSeparator(.hidden, edges: .top)
            }
            .listStyle(.plain)
            .scrollIndicators(.hidden)
            // The recorder sits at the bottom, under the thumb; the button
            // stays where it is in every state and the status grows above it.
            .safeAreaInset(edge: .bottom, spacing: 0) { recorderDock }
            .navigationTitle("GroqDictate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView(model: model)
            }
            .deleteConfirmation(
                isPresented: Binding(
                    get: { sessionToDelete != nil },
                    set: { if !$0 { sessionToDelete = nil } }
                ),
                presenting: sessionToDelete
            ) { session in
                Task { await model.delete(session.id) }
            }
            .alert(model.errorMessage ?? "Something went wrong", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { model.errorMessage = nil }
            }
        }
        .tint(.primary)
    }

    /// Every row is laid out in every state, so the dock keeps one height and
    /// pressing Record changes what the rows show, never where anything sits.
    private var recorderDock: some View {
        let currentStatus = status
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                switch currentStatus.indicator {
                case .none:
                    EmptyView()
                case .checkmark:
                    Image(systemName: "checkmark").fontWeight(.bold)
                case .paused:
                    Image(systemName: "pause.circle.fill").foregroundStyle(EmberTheme.need)
                case .warning:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(EmberTheme.need)
                case .spinner:
                    ProgressView()
                }
                Text(currentStatus.title)
                    .foregroundStyle(currentStatus.titleStyle)
            }
            .font(.title3.weight(.semibold))

            ZStack {
                Text(verbatim: "0:00").font(Self.largeTimer).hidden()
                detail(currentStatus)
            }

            ZStack {
                actionButton(.resume).hidden()
                if let action = currentStatus.action { actionButton(action) }
            }
            .padding(.top, 4)

            recordButton(currentStatus.button)
                .padding(.top, 6)
        }
        .padding(.top, 16)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
        .overlay(alignment: .top) { Divider() }
    }

    private static let largeTimer = Font.system(size: 56, weight: .light)

    @ViewBuilder private func detail(_ status: RecorderStatus) -> some View {
        switch status.detail {
        case .timer(let text, let large):
            Text(text)
                .font(large ? Self.largeTimer : .system(size: 24))
                .monospacedDigit()
                .foregroundStyle(status.isRecording ? .primary : .secondary)
        case .zero:
            Text(verbatim: TimeInterval(0).formattedDuration)
                .font(Self.largeTimer)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        case .reason(let text):
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 20)
        case nil:
            EmptyView()
        }
    }

    private func recordButton(_ look: RecorderStatus.Button) -> some View {
        Button {
            model.toggleRecording()
        } label: {
            ZStack {
                switch look {
                case .stop:
                    Circle()
                        .stroke(EmberTheme.live.opacity(0.35), lineWidth: 1.5)
                        .frame(width: 158, height: 158)
                    Circle()
                        .fill(EmberTheme.live)
                        .frame(width: 130, height: 130)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(.white)
                        .frame(width: 42, height: 42)
                case .stopPaused:
                    Circle()
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 130, height: 130)
                    Circle()
                        .stroke(EmberTheme.need, lineWidth: 2)
                        .frame(width: 130, height: 130)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(.primary)
                        .frame(width: 42, height: 42)
                case .start:
                    Circle()
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 130, height: 130)
                    Circle()
                        .stroke(Color(.separator), lineWidth: 1)
                        .frame(width: 130, height: 130)
                    EmberHairlines(color: EmberTheme.live)
                }
            }
            .frame(width: 160, height: 160)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.lifecycle.presentsActiveControls ? "Stop recording" : "Start recording")
    }

    @ViewBuilder private func actionButton(_ action: RecorderStatus.Action) -> some View {
        switch action {
        case .resume:
            Button {
                model.resume()
            } label: {
                Label(IOSAppStrings.Recording.resume, systemImage: "play.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(EmberTheme.needFill)
        case .retry(let sessionID):
            Button {
                model.retry(sessionID)
            } label: {
                Label(IOSAppStrings.Transcription.retry, systemImage: "arrow.clockwise")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.primary)
        }
    }

    private var status: RecorderStatus {
        #if DEBUG
        if let forced = RecorderStatus.forced(UserDefaults.standard.string(forKey: "qa-recorder")) {
            return forced
        }
        #endif
        let timer = model.elapsed.formattedDuration
        switch model.lifecycle {
        case .recording:
            return RecorderStatus(
                title: IOSAppStrings.Recording.recording,
                detail: .timer(timer, large: true),
                isRecording: true,
                button: .stop
            )
        case .interrupted:
            return RecorderStatus(
                title: IOSAppStrings.Recording.paused,
                indicator: .paused,
                detail: .timer(timer, large: true),
                button: .stopPaused,
                action: .resume
            )
        case .resuming:
            return RecorderStatus(
                title: IOSAppStrings.Recording.resuming,
                indicator: .spinner,
                detail: .timer(timer, large: true)
            )
        case .stopping:
            // Stop is saving the last part; it's transcribing from here on,
            // so the dock doesn't flash Ready in between.
            return RecorderStatus(
                title: IOSAppStrings.Recording.transcribing,
                indicator: .spinner,
                detail: .timer(timer, large: false)
            )
        case .starting, .idle:
            break
        }
        guard let session = model.stoppedSession else {
            return .ready
        }
        let duration = session.duration.formattedDuration
        switch session.state {
        case .processing, .recording, .interrupted:
            return RecorderStatus(
                title: IOSAppStrings.Recording.transcribing,
                indicator: .spinner,
                detail: .timer(duration, large: false)
            )
        case .complete where session.transcript.isEmpty:
            return RecorderStatus(
                title: IOSAppStrings.Errors.noSpeechDetected,
                detail: .timer(duration, large: false)
            )
        case .complete where model.copiedSessionID == session.id:
            return RecorderStatus(
                title: IOSAppStrings.Recording.copied,
                indicator: .checkmark,
                detail: .timer(duration, large: false)
            )
        case .complete:
            return .ready
        case .failed:
            let reason = session.segments.first { $0.state == .failed }?.lastError
            return RecorderStatus(
                title: IOSAppStrings.Recording.notTranscribed,
                indicator: .warning,
                detail: reason.map { .reason($0) } ?? .timer(duration, large: false),
                action: model.canRetry(session) ? .retry(session.id) : nil
            )
        }
    }
}

/// Everything the recorder dock shows, so the dock draws one value.
private struct RecorderStatus {
    enum Indicator {
        case none, checkmark, paused, warning, spinner
    }

    enum Button {
        case start, stop, stopPaused
    }

    enum Action {
        case resume
        case retry(UUID)
    }

    enum Detail {
        case timer(String, large: Bool)
        /// The timer at rest, before a recording starts.
        case zero
        case reason(String)
    }

    var title: String
    var indicator: Indicator = .none
    var detail: Detail?
    var isRecording = false
    var isIdle = false
    var button: Button = .start
    var action: Action?

    static let ready = RecorderStatus(title: IOSAppStrings.Recording.ready, detail: .zero, isIdle: true)

    var titleStyle: AnyShapeStyle {
        if isRecording { return AnyShapeStyle(EmberTheme.live) }
        if isIdle { return AnyShapeStyle(.secondary) }
        return AnyShapeStyle(.primary)
    }

    #if DEBUG
    /// A fixed state for screenshots where there is no microphone:
    /// launch with `-qa-recorder ready|recording|paused|transcribing|copied|failed`.
    static func forced(_ name: String?) -> RecorderStatus? {
        switch name {
        case "ready":
            return .ready
        case "recording":
            return RecorderStatus(
                title: IOSAppStrings.Recording.recording, detail: .timer("1:07", large: true),
                isRecording: true, button: .stop
            )
        case "paused":
            return RecorderStatus(
                title: IOSAppStrings.Recording.paused, indicator: .paused, detail: .timer("1:07", large: true),
                button: .stopPaused, action: .resume
            )
        case "transcribing":
            return RecorderStatus(
                title: IOSAppStrings.Recording.transcribing, indicator: .spinner, detail: .timer("1:07", large: false)
            )
        case "copied":
            return RecorderStatus(
                title: IOSAppStrings.Recording.copied, indicator: .checkmark, detail: .timer("1:07", large: false)
            )
        case "failed":
            return RecorderStatus(
                title: IOSAppStrings.Recording.notTranscribed, indicator: .warning, detail: .reason("Check connection"),
                action: .retry(UUID())
            )
        default:
            return nil
        }
    }
    #endif
}

private struct SessionRow: View {
    let session: RecordingSession
    let text: String
    let liveDuration: TimeInterval?
    let isOnClipboard: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                switch session.state {
                case .interrupted:
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(EmberTheme.need)
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(EmberTheme.need)
                default:
                    EmptyView()
                }
                Text(headline)
                    .fontWeight(session.state == .complete ? .regular : .medium)
                    .foregroundStyle(headlineStyle)
                    .lineLimit(2)
            }

            HStack(spacing: 5) {
                Text("\(whenLabel) · \((liveDuration ?? session.duration).formattedDuration)")
                    .monospacedDigit()
                if isOnClipboard {
                    Text("·")
                    Image(systemName: "doc.on.clipboard")
                        .imageScale(.small)
                    Text("On clipboard")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    private var headline: String {
        switch session.state {
        case .recording: return IOSAppStrings.Recording.recording
        case .interrupted: return "Paused safely"
        case .processing: return IOSAppStrings.Recording.transcribing
        case .complete: return text.isEmpty ? IOSAppStrings.Errors.noSpeechDetected : text
        case .failed:
            if session.pendingCount == 1 { return "1 part ready to retry" }
            if session.pendingCount > 1 { return "\(session.pendingCount) parts ready to retry" }
            return "Ended early · audio saved"
        }
    }

    private var headlineStyle: AnyShapeStyle {
        switch session.state {
        case .recording: return AnyShapeStyle(EmberTheme.live)
        case .processing: return AnyShapeStyle(.secondary)
        case .interrupted, .failed, .complete: return AnyShapeStyle(.primary)
        }
    }

    private var whenLabel: String {
        if liveDuration != nil || session.state == .recording || session.state == .interrupted {
            return "Now"
        }
        return SessionDateFormatting.relativeTimestamp(for: session.createdAt)
    }
}

extension TimeInterval {
    var formattedDuration: String {
        DurationFormatting.format(self)
    }
}
