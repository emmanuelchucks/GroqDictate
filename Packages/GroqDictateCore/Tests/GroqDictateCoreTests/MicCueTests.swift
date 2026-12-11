import XCTest
@testable import GroqDictateCore

/// The cases come from his own takes (`docs/no-sound.md`): buffers arrive every
/// 128 ms, and `sound` says which of them held a non-zero sample.
final class MicCueTests: XCTestCase {
    private struct Run {
        var states: [(time: TimeInterval, state: MicCue.State)] = []
        var changes: [(time: TimeInterval, change: MicCue.Change)] = []

        func state(at time: TimeInterval) -> MicCue.State {
            states.last { $0.time <= time + 1e-9 }!.state
        }

        /// When the cue first showed `state`, if it did.
        func firstTime(of state: MicCue.State) -> TimeInterval? {
            states.first { $0.state == state }?.time
        }
    }

    /// Plays a take of `length` seconds at 60 frames a second.
    private func play(
        length: TimeInterval,
        buffersStopAt: TimeInterval = .infinity,
        sound: (TimeInterval) -> Bool
    ) -> Run {
        var cue = MicCue(startedAt: 0)
        var input = MicInput()
        var run = Run()
        var nextBuffer = 0.128
        for frame in 0...Int(length * 60) {
            let now = Double(frame) / 60
            while nextBuffer <= now, nextBuffer < buffersStopAt {
                if sound(nextBuffer) { input.heard(at: nextBuffer) }
                nextBuffer += 0.128
            }
            let changes = cue.update(now: now, input: input)
            run.changes += changes.map { (now, $0) }
            if run.states.last?.state != cue.state { run.states.append((now, cue.state)) }
        }
        return run
    }

    func testABluetoothMicWakingIn2_4SecondsNeverShowsTheNotice() {
        let run = play(length: 8) { $0 >= 2.4 }
        XCTAssertNil(run.firstTime(of: .noSound(.start)))
        XCTAssertEqual(run.state(at: 1), .starting(captionShown: true))
        XCTAssertEqual(run.state(at: 8), .live)
    }

    func testAMicLive17SecondsLateShowsTheNoticeAt3AndGoesLiveWhenSoundArrives() {
        let run = play(length: 20) { $0 >= 16.9 }
        XCTAssertEqual(run.firstTime(of: .noSound(.start))!, 3, accuracy: 0.02)
        XCTAssertEqual(run.firstTime(of: .live)!, 16.9, accuracy: 0.15, "no 2 s hold at the start: Recording is the cue to speak")
        XCTAssertEqual(run.changes.map(\.change).first, .noSoundShown(.start))
        guard case .live(let after) = run.changes.last?.change else { return XCTFail("live not reported") }
        XCTAssertEqual(after, 16.9, accuracy: 0.13)
    }

    func testAnAllZeroTakeShowsTheNoticeFrom3SecondsToStop() {
        let run = play(length: 37) { _ in false }
        XCTAssertEqual(run.states.map(\.state), [.starting(captionShown: false), .starting(captionShown: true), .noSound(.start)])
        XCTAssertEqual(run.changes.map(\.change), [.noSoundShown(.start)])
    }

    func testBuffersThatStopArrivingReadAsNoSound() {
        let run = play(length: 10, buffersStopAt: 4) { _ in true }
        XCTAssertEqual(run.firstTime(of: .noSound(.mid))!, 4 + MicCue.noSoundMidTake, accuracy: 0.15)
    }

    func testAMidTakeDropoutShowsAfter1_5SecondsHolds2AndReportsTheGap() {
        let run = play(length: 12) { !($0 >= 5 && $0 < 7.1) }
        let shown = run.firstTime(of: .noSound(.mid))!
        XCTAssertEqual(shown, 5 + MicCue.noSoundMidTake, accuracy: 0.15)
        XCTAssertEqual(run.states.last { $0.state == .live && $0.time > shown }!.time, shown + MicCue.noSoundMidTakeShown, accuracy: 0.02)
        guard case .soundReturned(let gap) = run.changes.first(where: { if case .soundReturned = $0.change { return true }; return false })?.change
        else { return XCTFail("return not reported") }
        XCTAssertEqual(gap, 2.1, accuracy: 0.15)
    }

    func testASecondDropoutDuringTheHoldKeepsTheNotice() {
        let run = play(length: 14) { !(($0 >= 5 && $0 < 6.7) || ($0 >= 6.9 && $0 < 9)) }
        let mid = run.states.filter { $0.state == .noSound(.mid) }
        XCTAssertEqual(mid.count, 1, "one notice, kept through both gaps")
        XCTAssertEqual(run.changes.filter { $0.change == .noSoundShown(.mid) }.count, 2)
        XCTAssertEqual(run.state(at: 10), .noSound(.mid))
        XCTAssertEqual(run.state(at: 14), .live)
    }

    func testAShortGapShowsNothing() {
        let run = play(length: 10) { !($0 >= 5 && $0 < 5.6) }
        XCTAssertNil(run.firstTime(of: .noSound(.mid)))
    }

    func testStartingShowsOnlyForASlowMicAndNeverFlashes() {
        let quick = play(length: 2) { $0 >= 0.128 }
        XCTAssertEqual(quick.states.map(\.state), [.starting(captionShown: false), .live], "live within the grace: Starting never shows")

        let slow = play(length: 2) { $0 >= 0.384 }
        XCTAssertEqual(slow.firstTime(of: .starting(captionShown: true))!, StartingCue.grace, accuracy: 0.02)
        XCTAssertEqual(slow.firstTime(of: .live)!, StartingCue.grace + StartingCue.minimumShown, accuracy: 0.02)
    }

    func testTheNoticeNamesTheMicOrSaysTheMic() {
        XCTAssertEqual(SharedStrings.noSound(from: "Desk Mic (A02)"), "No sound from Desk Mic (A02)")
        XCTAssertEqual(SharedStrings.noSound(from: nil), "No sound from the mic")
        XCTAssertEqual(SharedStrings.noSound(from: " \n"), "No sound from the mic")
    }
}
