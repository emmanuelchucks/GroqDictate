import GroqDictateCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: GroqDictateAppModel
    @State private var selectedSessionID: UUID?
    @State private var showingSettings = false
    @State private var sessionToDelete: RecordingSession?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.listedSessions) { session in
                    let state = model.displayState(for: session)
                    let liveClock = session.id == model.currentSessionID && (state == .recording || state == .interrupted)
                        ? model.clock
                        : nil
                    // Button + navigationDestination instead of NavigationLink:
                    // hides disclosure chevrons on iOS 17/18 too (navigationLinkIndicatorVisibility
                    // is a no-op before iOS 26) while keeping native tap highlight and swipe actions.
                    Button {
                        selectedSessionID = session.id
                    } label: {
                        SessionRow(
                            session: session,
                            state: state,
                            text: model.text(of: session),
                            liveClock: liveClock,
                            isOnClipboard: model.isOnClipboard(session.id)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .swipeActions {
                        if model.canDelete(session) {
                            // Not role: .destructive, which removes the row before the confirmation.
                            Button("Delete", systemImage: "trash") { sessionToDelete = session }
                                .tint(.red)
                        }
                    }
                }
                .listSectionSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollIndicators(.hidden)
            .navigationDestination(item: $selectedSessionID) { sessionID in
                SessionDetailView(sessionID: sessionID, model: model)
            }
            // The recorder sits at the bottom, under the thumb.
            .safeAreaInset(edge: .bottom, spacing: 0) { RecorderDockHost(model: model, clock: model.clock) }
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
}

/// Draws the dock from the model. It observes the recording clock, so the
/// timer ticks here and not across the whole list.
private struct RecorderDockHost: View {
    @ObservedObject var model: GroqDictateAppModel
    @ObservedObject var clock: RecorderClock

    var body: some View {
        RecorderDock(
            state: dockState,
            levels: model.levels,
            actions: DockActions(
                toggleRecording: { model.toggleRecording() },
                resume: { model.resume() },
                retry: { if let id = model.stoppedSession?.id { model.retry(id) } },
                cancel: { model.cancelRecording() },
                undo: { model.undoDiscard() }
            )
        )
    }

    /// The recorder's state as the dock shows it, derived from the model in one place.
    private var dockState: DockState {
        #if DEBUG
        if let forced = DockState.forced(UserDefaults.standard.string(forKey: "qa-recorder")) {
            return forced
        }
        #endif
        if let take = model.discardedTake {
            return take.canUndo ? .discarded(duration: take.duration) : .ready
        }
        let elapsed = clock.elapsed
        switch model.lifecycle {
        case .recording:
            return model.holdsStartingCue ? .starting(showsCaption: true) : .recording(elapsed: elapsed)
        case .interrupted:
            return .paused(elapsed: elapsed)
        case .resuming:
            return .resuming(elapsed: elapsed)
        case .stopping:
            // Stop is saving the last part; it's transcribing from here on,
            // so the dock doesn't flash Ready in between.
            return .transcribing(duration: elapsed)
        case .starting:
            return .starting(showsCaption: model.startingCaptionShown)
        case .idle:
            break
        }
        guard let session = model.stoppedSession else { return .ready }
        switch session.state {
        case .processing, .recording, .interrupted:
            return .transcribing(duration: session.duration)
        case .complete where session.transcript.isEmpty:
            return .noSpeech(duration: session.duration)
        case .complete where model.copiedSessionID == session.id:
            return .copied(duration: session.duration)
        case .complete:
            return .ready
        case .failed:
            return .failed(
                duration: session.duration,
                reason: session.segments.first { $0.state == .failed }?.lastError,
                canRetry: model.canRetry(session)
            )
        }
    }
}

private struct SessionRow: View {
    let session: RecordingSession
    let state: RecordingSession.State
    let text: String
    /// The recording clock, for the row of the recording in progress.
    let liveClock: RecorderClock?
    let isOnClipboard: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                switch state {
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
                    .fontWeight(state == .complete ? .regular : .medium)
                    .foregroundStyle(headlineStyle)
                    .lineLimit(2)
            }

            HStack(spacing: 5) {
                if let liveClock {
                    LiveDuration(clock: liveClock)
                } else {
                    Text("\(whenLabel) · \(session.duration.formattedDuration)")
                        .monospacedDigit()
                }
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
        switch state {
        case .recording: return IOSAppStrings.Recording.recording
        case .interrupted: return "Paused safely"
        case .processing: return IOSAppStrings.Recording.transcribing
        case .complete: return text.isEmpty ? SharedStrings.noSpeech : text
        case .failed:
            if session.pendingCount == 1 { return "1 part ready to retry" }
            if session.pendingCount > 1 { return "\(session.pendingCount) parts ready to retry" }
            return "Ended early · audio saved"
        }
    }

    private var headlineStyle: AnyShapeStyle {
        switch state {
        case .recording: return AnyShapeStyle(EmberTheme.live)
        case .processing: return AnyShapeStyle(.secondary)
        case .interrupted, .failed, .complete: return AnyShapeStyle(.primary)
        }
    }

    private var whenLabel: String {
        if state == .recording || state == .interrupted {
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

/// The live row's "Now · 0:12", redrawn by the clock on its own.
private struct LiveDuration: View {
    @ObservedObject var clock: RecorderClock

    var body: some View {
        Text("Now · \(clock.elapsed.formattedDuration)")
            .monospacedDigit()
    }
}
