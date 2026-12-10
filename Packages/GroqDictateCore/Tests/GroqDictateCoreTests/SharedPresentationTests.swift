import XCTest
@testable import GroqDictateCore

final class SharedPresentationTests: XCTestCase {
    func testLoudnessIsFortyDecibelsAboveEachMicsFloor() {
        XCTAssertEqual(LoudnessScale.mic.level(dBFS: -50), 0)
        XCTAssertEqual(LoudnessScale.mic.level(dBFS: -30), 0.5)
        XCTAssertEqual(LoudnessScale.mic.level(dBFS: 0), 1)
        XCTAssertEqual(LoudnessScale.webKitMic.level(dBFS: -50), 0.5)
        XCTAssertEqual(LoudnessScale.mic.level(rms: 0.1), 0.75, accuracy: 0.001, "0.1 RMS is -20 dBFS")
        XCTAssertEqual(LoudnessScale.mic.level(rms: 0), 0)
    }

    func testReadingsKeepTheLatestSixtyFourOldestFirst() {
        var readings = WaveformReadings()
        for value in 1...70 { readings.append(Float(value) / 100, at: Double(value) * WaveformReadings.interval) }
        XCTAssertEqual(readings.values.count, WaveformReadings.count)
        XCTAssertEqual(readings.values.first, 0.07)
        XCTAssertEqual(readings.values.last, 0.70)
        XCTAssertEqual(readings.newestAt, 70 * WaveformReadings.interval, accuracy: 1e-9)
    }

    func testARiseShowsAtOnceAndAFallEases() {
        var readings = WaveformReadings()
        readings.append(1, at: 0.05)
        readings.append(0, at: 0.10)
        XCTAssertEqual(readings.values[62], 1)
        XCTAssertEqual(readings.values[63], 0.7165, accuracy: 0.001, "falls over about 0.15 s, so a gap between syllables doesn't flicker")
    }

    func testRawAudioBecomesOneReadingPerFiftyMilliseconds() {
        var readings = WaveformReadings(endingAt: 10)
        let loud = [Int16](repeating: 3277, count: 2048)  // -20 dBFS, one 128 ms Mac buffer
        loud.withUnsafeBufferPointer { readings.append(samples: $0, sampleRate: 16_000, endingAt: 10.128, scale: .mic) }
        XCTAssertEqual(readings.values.suffix(3).map { ($0 * 100).rounded() / 100 }, [0, 0.75, 0.75], "two whole 800-sample readings; the rest waits")
        XCTAssertEqual(readings.newestAt, 10.128 - 448.0 / 16_000, accuracy: 1e-6)
        loud.withUnsafeBufferPointer { readings.append(samples: $0, sampleRate: 16_000, endingAt: 10.256, scale: .mic) }
        XCTAssertEqual(readings.values.suffix(6).filter { $0 > 0.7 }.count, 5, "4096 samples make five readings")
    }

    func testLiveBarsGlideWithTimeRatherThanJump() {
        var readings = WaveformReadings(endingAt: 0)
        for k in 1...64 { readings.append(Float(k % 5) / 5, at: Double(k) * WaveformReadings.interval) }
        let now = readings.newestAt
        let before = WaveformShape.bars(.live, readings: readings, at: now, width: 190)
        let later = WaveformShape.bars(.live, readings: readings, at: now + WaveformReadings.interval / 4, width: 190)
        XCTAssertTrue(before.allSatisfy(\.isLive))
        XCTAssertEqual(before.last!.x, 190 - WaveformShape.strokeWidth / 2, accuracy: 1e-9, "the newest reading enters at the right edge")
        let shifts = zip(before.suffix(20), later.suffix(20)).map { $0.x - $1.x }
        XCTAssertTrue(shifts.allSatisfy { abs($0 - WaveformShape.pitch / 4) < 1e-9 }, "a quarter interval moves every bar a quarter pitch")
    }

    func testSpacingIsWholePixelsOnEachScreen() {
        XCTAssertEqual(WaveformShape.pitch(onScale: 1), 3)
        XCTAssertEqual(WaveformShape.pitch(onScale: 2), 3.5)
        XCTAssertEqual(WaveformShape.pitch(onScale: 3), 10.0 / 3, accuracy: 1e-9)
    }

    func testTranscribingHoldsTheTakesOwnShape() {
        var readings = WaveformReadings()
        for k in 1...64 { readings.append(Float(k % 8) / 8, at: Double(k) * WaveformReadings.interval) }
        let held = WaveformShape.bars(.held, readings: readings, at: readings.newestAt, width: 140)
        let sweep = WaveformShape.bars(.sweep(elapsed: 0.7), readings: readings, at: readings.newestAt, width: 140)
        XCTAssertEqual(held.map(\.height), sweep.map(\.height), "the sweep only lights the held bars")
        XCTAssertGreaterThan(Set(held.map(\.height)).count, 5, "the bars follow the readings")
        XCTAssertGreaterThan(sweep.map(\.opacity).max()!, sweep.map(\.opacity).min()! + 0.5, "a light passes over")
    }

    func testATakeThatHeardNothingIsADottedLineNotAMadeUpShape() {
        var silent = WaveformReadings()
        for k in 1...64 { silent.append(0.01, at: Double(k) * WaveformReadings.interval) }
        for mode in [WaveformShape.Mode.held, .sweep(elapsed: 0.4), .rest] {
            let bars = WaveformShape.bars(mode, readings: silent, at: silent.newestAt, width: 120)
            XCTAssertFalse(bars.isEmpty)
            XCTAssertTrue(bars.allSatisfy { $0.height == 0 }, "\(mode)")
        }
    }

    func testStartingShowsOnlyForASlowMicAndNeverFlashes() {
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: nil), 0, "never shown: straight to Recording")
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: 0.02), 0.48, accuracy: 0.0001, "just shown, so it stays half a second")
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: 1.7), 0)
    }

    func testSavedReadingsComeBackAsSixtyFour() throws {
        let short = try JSONDecoder().decode(WaveformReadings.self, from: Data(#"{"values":[0.5,0.25]}"#.utf8))
        XCTAssertEqual(short.values.count, WaveformReadings.count)
        XCTAssertEqual(short.values.suffix(2), [0.5, 0.25])
        var empty = try JSONDecoder().decode(WaveformReadings.self, from: Data(#"{"values":[]}"#.utf8))
        empty.append(1, at: 1)
        XCTAssertEqual(empty.values.last, 1)
        let long = try JSONDecoder().decode(WaveformReadings.self, from: JSONEncoder().encode(["values": [Float](repeating: 0.1, count: 90)]))
        XCTAssertEqual(long.values.count, WaveformReadings.count)
    }

    func testErrorsReadTheSameEverywhereAndNeverQuoteGroq() {
        XCTAssertEqual(GroqError.timedOut.presentation, GroqError.networkUnavailable.presentation)
        XCTAssertEqual(GroqError.timedOut.presentation, ErrorPresentation(message: "Check connection", remedy: .retry))
        XCTAssertEqual(GroqError.rateLimited(retryAfter: 11.2).presentation.message, "Rate limited (12s)")
        XCTAssertEqual(GroqError.rateLimited(retryAfter: nil).presentation.message, "Service at capacity")
        XCTAssertEqual(GroqError.invalidKey.presentation.remedy, .settings)
        XCTAssertEqual(GroqError.fileTooLarge.presentation.remedy, .newRecording)
        let groqText = "A very long explanation from the server that would never fit"
        for error in [GroqError.badRequest(groqText), .forbidden(groqText), .unprocessable(groqText), .other(groqText), .failedDependency(groqText)] {
            XCTAssertFalse(error.presentation.message.contains("explanation"), "\(error)")
            XCTAssertLessThanOrEqual(error.presentation.message.count, 24, "\(error)")
        }
    }
}
