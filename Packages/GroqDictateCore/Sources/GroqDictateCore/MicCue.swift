import Foundation

/// When a take's mic last sent sound: the times the first and the newest
/// buffers holding a non-zero sample arrived, on the system uptime clock.
/// A working mic's noise floor is never exactly zero, so a run of exact zeros
/// means no audio is reaching the app; buffers that stop arriving read the same.
public struct MicInput: Equatable, Sendable {
    public private(set) var firstSoundAt: TimeInterval?
    public private(set) var lastSoundAt: TimeInterval?

    public init(firstSoundAt: TimeInterval? = nil, lastSoundAt: TimeInterval? = nil) {
        self.firstSoundAt = firstSoundAt
        self.lastSoundAt = lastSoundAt ?? firstSoundAt
    }

    public var hadSound: Bool { firstSoundAt != nil }

    public mutating func heard(at time: TimeInterval) {
        if firstSoundAt == nil { firstSoundAt = time }
        lastSoundAt = time
    }
}

/// What a take's status line says about its mic: Starting while it wakes, then
/// Recording, or "No sound from …" when nothing but exact zeros arrives.
/// Made per take and fed the time and `MicInput` every frame.
public struct MicCue: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// No sound yet; the caption shows only after `StartingCue.grace`.
        case starting(captionShown: Bool)
        case live
        case noSound(Phase)
    }

    public enum Phase: Equatable, Sendable {
        case start
        case mid
    }

    /// What happened since the last update, for the diagnostics journal.
    public enum Change: Equatable, Sendable {
        /// The first sound arrived this long after the take began.
        case live(after: TimeInterval)
        case noSoundShown(Phase)
        /// Sound came back after this long without it.
        case soundReturned(gap: TimeInterval)
    }

    /// The slowest working mic on record, a Bluetooth headset waking, took 2.4 s.
    public static let noSoundAtStart: TimeInterval = 3
    /// No working take on record held exact zeros for more than 0.03 s once sound began.
    public static let noSoundMidTake: TimeInterval = 1.5
    /// A dropout mid-take shows at least this long, since its words are lost
    /// even when sound comes straight back.
    public static let noSoundMidTakeShown: TimeInterval = 2

    public let startedAt: TimeInterval
    public private(set) var state: State = .starting(captionShown: false)
    /// When the caption or notice on screen appeared.
    private var shownAt: TimeInterval?
    /// The last sound before the gap now showing; nil once sound has come back.
    private var gapFrom: TimeInterval?
    private var liveReported = false

    public init(startedAt: TimeInterval) {
        self.startedAt = startedAt
    }

    public mutating func update(now: TimeInterval, input: MicInput) -> [Change] {
        guard let firstSoundAt = input.firstSoundAt, let lastSoundAt = input.lastSoundAt else {
            if now - startedAt >= Self.noSoundAtStart {
                guard state != .noSound(.start) else { return [] }
                show(.noSound(.start), at: now)
                return [.noSoundShown(.start)]
            }
            if now - startedAt >= StartingCue.grace, state == .starting(captionShown: false) {
                show(.starting(captionShown: true), at: now)
            }
            return []
        }

        var changes: [Change] = []
        if !liveReported {
            liveReported = true
            changes.append(.live(after: max(0, firstSoundAt - startedAt)))
        }

        switch state {
        case .starting(captionShown: false):
            state = .live
        case .starting(captionShown: true), .noSound(.start):
            if now - (shownAt ?? now) >= StartingCue.minimumShown { state = .live }
        case .live:
            if now - lastSoundAt >= Self.noSoundMidTake {
                show(.noSound(.mid), at: now)
                gapFrom = lastSoundAt
                changes.append(.noSoundShown(.mid))
            }
        case .noSound(.mid):
            if let from = gapFrom, lastSoundAt > from {
                changes.append(.soundReturned(gap: lastSoundAt - from))
                gapFrom = nil
            }
            if gapFrom == nil {
                if now - lastSoundAt >= Self.noSoundMidTake {
                    show(.noSound(.mid), at: now)
                    gapFrom = lastSoundAt
                    changes.append(.noSoundShown(.mid))
                } else if now - (shownAt ?? now) >= Self.noSoundMidTakeShown {
                    state = .live
                }
            }
        }
        return changes
    }

    private mutating func show(_ state: State, at time: TimeInterval) {
        self.state = state
        shownAt = time
    }
}
