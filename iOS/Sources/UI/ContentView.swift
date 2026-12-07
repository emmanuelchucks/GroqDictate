import GroqDictateCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: GroqDictateAppModel
    @State private var showingSettings = false
    @State private var sessionToDelete: RecordingSession?

    var body: some View {
        NavigationStack {
            List {
                recorderSection
                    .frame(maxWidth: .infinity)
                    .frame(height: model.sessions.isEmpty ? 520 : 404)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)

                if !model.sessions.isEmpty {
                    Section {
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
                    } header: {
                        Text("Recordings")
                    }
                }
            }
            .listStyle(.plain)
            .scrollIndicators(.hidden)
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

    private var recorderSection: some View {
        let currentStatus = status
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            recordButton
            Spacer().frame(height: 22)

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

            Group {
                if let detail = currentStatus.detail {
                    if currentStatus.detailIsDuration {
                        let large = currentStatus.largeDuration
                        Text(detail)
                            .font(.system(size: large ? 60 : 28, weight: large ? .light : .regular))
                            .monospacedDigit()
                            .foregroundStyle(currentStatus.isRecording ? .primary : .secondary)
                    } else {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(" ")
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 76)

            actionRow
                .frame(height: 50)
            Spacer(minLength: 0)
        }
    }

    private var recordButton: some View {
        Button {
            model.toggleRecording()
        } label: {
            ZStack {
                switch model.lifecycle {
                case .recording:
                    Circle()
                        .stroke(EmberTheme.live.opacity(0.35), lineWidth: 1.5)
                        .frame(width: 158, height: 158)
                    Circle()
                        .fill(EmberTheme.live)
                        .frame(width: 130, height: 130)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(.white)
                        .frame(width: 42, height: 42)
                case .interrupted:
                    Circle()
                        .fill(Color(.secondarySystemBackground))
                        .frame(width: 130, height: 130)
                    Circle()
                        .stroke(EmberTheme.need, lineWidth: 2)
                        .frame(width: 130, height: 130)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(.primary)
                        .frame(width: 42, height: 42)
                default:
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
        .accessibilityLabel(showsStop ? "Stop recording" : "Start recording")
    }

    private var actionRow: some View {
        ZStack {
            if model.lifecycle.showsResume {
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
            } else if let session = model.stoppedSession, session.state == .failed, model.canRetry(session) {
                Button {
                    model.retry(session.id)
                } label: {
                    Label(IOSAppStrings.Transcription.retry, systemImage: "arrow.clockwise")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.primary)
            } else {
                Color.clear
            }
        }
    }

    private var showsStop: Bool { model.lifecycle.presentsActiveControls }

    private struct Status {
        enum Indicator {
            case none, checkmark, paused, warning, spinner
        }

        var title: String
        var indicator: Indicator = .none
        var detail: String?
        var detailIsDuration = false
        var largeDuration = false
        var isRecording = false
        var isIdle = false

        var titleStyle: AnyShapeStyle {
            if isRecording { return AnyShapeStyle(EmberTheme.live) }
            if isIdle { return AnyShapeStyle(.secondary) }
            return AnyShapeStyle(.primary)
        }
    }

    private var status: Status {
        let timer = model.elapsed.formattedDuration
        switch model.lifecycle {
        case .recording:
            return Status(
                title: IOSAppStrings.Recording.recording,
                detail: timer,
                detailIsDuration: true,
                largeDuration: true,
                isRecording: true
            )
        case .interrupted:
            return Status(
                title: IOSAppStrings.Recording.paused,
                indicator: .paused,
                detail: timer,
                detailIsDuration: true,
                largeDuration: true
            )
        case .resuming:
            return Status(
                title: IOSAppStrings.Recording.resuming,
                indicator: .spinner,
                detail: timer,
                detailIsDuration: true,
                largeDuration: true
            )
        case .starting, .stopping, .idle:
            break
        }
        guard let session = model.stoppedSession else {
            return Status(title: IOSAppStrings.Recording.ready, isIdle: true)
        }
        let duration = session.duration.formattedDuration
        switch session.state {
        case .processing, .recording, .interrupted:
            return Status(
                title: IOSAppStrings.Recording.transcribing,
                indicator: .spinner,
                detail: duration,
                detailIsDuration: true
            )
        case .complete where session.transcript.isEmpty:
            return Status(
                title: IOSAppStrings.Errors.noSpeechDetected,
                detail: duration,
                detailIsDuration: true
            )
        case .complete where model.copiedSessionID == session.id:
            return Status(
                title: IOSAppStrings.Recording.copied,
                indicator: .checkmark,
                detail: duration,
                detailIsDuration: true
            )
        case .complete:
            return Status(title: IOSAppStrings.Recording.ready, isIdle: true)
        case .failed:
            let reason = session.segments.first { $0.state == .failed }?.lastError
            return Status(
                title: IOSAppStrings.Recording.notTranscribed,
                indicator: .warning,
                detail: reason ?? duration,
                detailIsDuration: reason == nil
            )
        }
    }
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
