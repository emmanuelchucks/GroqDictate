import SwiftUI

struct SessionDetailView: View {
    let sessionID: UUID
    @ObservedObject var model: GroqDictateAppModel
    @State private var audioURLs: [String: URL] = [:]
    @State private var audioSizes: [String: Int64] = [:]
    @State private var loadedAudio = false
    @State private var copiedTranscript = false
    @State private var copiedOriginal = false
    @State private var copiedTranscriptReset: Task<Void, Never>?
    @State private var copiedOriginalReset: Task<Void, Never>?
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    private var session: RecordingSession? { model.session(id: sessionID) }

    var body: some View {
        Group {
            if let session {
                List {
                    // The transcript is the page, not a card: it sits at the
                    // screen margin so a long one keeps its full line length,
                    // placed in a section header so iOS 26/27 insetGrouped
                    // corner masks don't clip the first letters.
                    Section {
                    } header: {
                        VStack(alignment: .leading, spacing: 10) {
                            if session.transcript.isEmpty {
                                Text(emptyTranscriptText(for: session))
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                            } else {
                                Text(model.text(of: session))
                                    .font(.system(size: 18))
                                    .lineSpacing(4)
                                    .foregroundStyle(Color(uiColor: .label))
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: 5) {
                                Text("\(SessionDateFormatting.relativeTimestamp(for: session.createdAt)) · \(session.duration.formattedDuration)")
                                    .monospacedDigit()
                                if model.isOnClipboard(session.id) {
                                    Text("·")
                                    Image(systemName: "doc.on.clipboard")
                                        .imageScale(.small)
                                    Text("On clipboard")
                                }
                            }
                            .font(.footnote)
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                        }
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                    }

                    if !session.transcript.isEmpty || session.originalTranscript != nil {
                        Section {
                            if !session.transcript.isEmpty {
                                Button {
                                    model.copyTranscript(session)
                                    copiedTranscript = true
                                    copiedTranscriptReset?.cancel()
                                    copiedTranscriptReset = Task {
                                        try? await Task.sleep(for: .seconds(1.5))
                                        guard !Task.isCancelled else { return }
                                        copiedTranscript = false
                                    }
                                } label: {
                                    Label(
                                        copiedTranscript ? "Copied" : "Copy transcript",
                                        systemImage: copiedTranscript ? "checkmark" : "doc.on.doc"
                                    )
                                    .fontWeight(.semibold)
                                }
                            }
                            if session.originalTranscript != nil {
                                Button {
                                    model.copyOriginalTranscript(session)
                                    copiedOriginal = true
                                    copiedOriginalReset?.cancel()
                                    copiedOriginalReset = Task {
                                        try? await Task.sleep(for: .seconds(1.5))
                                        guard !Task.isCancelled else { return }
                                        copiedOriginal = false
                                    }
                                } label: {
                                    Label(
                                        copiedOriginal ? "Copied" : "Copy original",
                                        systemImage: copiedOriginal ? "checkmark" : "text.badge.plus"
                                    )
                                }
                            }
                        } footer: {
                            if session.originalTranscript != nil {
                                Text("Original is Groq's text, with phantom phrases left in.")
                            }
                        }
                    }

                    Section("Audio") {
                        let takes = Take.all(in: session)
                        ForEach(Array(takes.enumerated()), id: \.element.fileName) { number, take in
                            let title = takes.count == 1 ? "Original audio" : "Audio \(number + 1)"
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        if take.state.needsAttention {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundStyle(EmberTheme.need)
                                                .imageScale(.small)
                                        }
                                        Text(title)
                                        if let status = take.state.visibleDisplayName {
                                            Text(status)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let meta = audioMetadata(for: take) {
                                        Text(meta)
                                            .font(.footnote)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    if take.state != .unavailable, let error = take.lastError {
                                        Text(error)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if take.state != .unavailable, let url = audioURLs[take.fileName] {
                                    let name = SharedAudio.name(recordedAt: session.createdAt, take: number + 1, of: takes.count)
                                    ShareLink(item: SharedAudio(source: url, name: name), preview: SharePreview(name)) {
                                        Image(systemName: "square.and.arrow.up")
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityLabel("Share \(title)")
                                }
                            }
                        }
                    }

                    if model.canRetry(session) {
                        Section {
                            Button(IOSAppStrings.Transcription.retry, systemImage: "arrow.clockwise") {
                                model.retry(session.id)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .toolbar {
                    if model.canDelete(session) {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(IOSAppStrings.Recording.delete, systemImage: "trash") { confirmingDelete = true }
                        }
                    }
                }
                .deleteConfirmation(isPresented: $confirmingDelete, presenting: sessionID) { id in
                    dismiss()
                    Task { await model.delete(id) }
                }
                .task(id: session.updatedAt) {
                    var values: [String: URL] = [:]
                    var sizes: [String: Int64] = [:]
                    for fileName in Set(session.segments.map(\.fileName)) {
                        guard await model.hasAudio(sessionID: session.id, fileName: fileName) else { continue }
                        let url = model.audioURL(sessionID: session.id, fileName: fileName)
                        values[fileName] = url
                        if let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                            sizes[fileName] = Int64(bytes)
                        }
                    }
                    audioURLs = values
                    audioSizes = sizes
                    loadedAudio = true
                }
            } else {
                ContentUnavailableView("Recording unavailable", systemImage: "waveform.slash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .tint(.primary)
    }

    private func audioMetadata(for take: Take) -> String? {
        let duration = take.duration.formattedDuration
        if let bytes = audioSizes[take.fileName], bytes > 0 {
            let formattedSize = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return "\(duration) · \(formattedSize)"
        }
        if loadedAudio && take.state == .complete && audioURLs[take.fileName] == nil {
            return take.duration > 0 ? "\(duration) · Audio cleared" : "Audio cleared"
        }
        return take.duration > 0 ? duration : nil
    }

    private func emptyTranscriptText(for session: RecordingSession) -> String {
        switch session.state {
        case .recording, .interrupted, .processing:
            return "Transcript pending."
        case .complete:
            return "No speech detected."
        case .failed:
            return "No transcript available."
        }
    }
}

/// One audio file and the parts in it: a take, or a single part of an
/// older recording.
private struct Take {
    let fileName: String
    let parts: [RecordingSession.Segment]

    static func all(in session: RecordingSession) -> [Take] {
        let parts = session.segments.sorted { $0.index < $1.index }
        var names: [String] = []
        for part in parts where !names.contains(part.fileName) { names.append(part.fileName) }
        return names.map { name in Take(fileName: name, parts: parts.filter { $0.fileName == name }) }
    }

    var duration: TimeInterval {
        parts.reduce(0) { total, part in
            total + (part.endedAt ?? Date()).timeIntervalSince(part.startedAt)
        }
    }

    /// The state that most needs the user's attention. A take is "Not
    /// recorded" only when none of it was.
    var state: RecordingSession.Segment.State {
        if parts.allSatisfy({ $0.state == .unavailable }) { return .unavailable }
        let order: [RecordingSession.Segment.State] = [.failed, .unavailable, .transcribing, .pending, .recording, .complete]
        return order.first { state in parts.contains { $0.state == state } } ?? .complete
    }

    var lastError: String? {
        parts.first { $0.state == .failed || $0.state == .unavailable }?.lastError
    }
}

private extension RecordingSession.Segment.State {
    var visibleDisplayName: String? {
        switch self {
        case .recording: return "Recording"
        case .pending: return "Pending"
        case .transcribing: return "Transcribing"
        case .complete: return nil
        case .failed: return "Retry needed"
        case .unavailable: return "Not recorded"
        }
    }

    var needsAttention: Bool {
        self == .failed || self == .unavailable
    }
}
