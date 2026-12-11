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

    func testReadingsKeepTheLatestOldestFirst() {
        var readings = WaveformReadings()
        let total = WaveformReadings.count + 6
        for value in 1...total { readings.append(Float(value) / 1000, at: Double(value) * WaveformReadings.interval) }
        XCTAssertEqual(readings.values.count, WaveformReadings.count)
        XCTAssertEqual(readings.values.first!, 0.007, accuracy: 1e-6)
        XCTAssertEqual(readings.values.last!, Float(total) / 1000, accuracy: 1e-6)
        XCTAssertEqual(readings.newestAt, Double(total) * WaveformReadings.interval, accuracy: 1e-9)
    }

    /// The Mac's recorder delivers its readings two or three at a time, every
    /// 128 ms; the left edge must stay filled while the bars glide.
    func testTheLeftEdgeStaysFilledAsReadingsArriveInBursts() {
        for width in [190.0, 270.0, 300.0] {
            var readings = WaveformReadings(endingAt: 0)
            var delivered = 0.0
            var nextReading = WaveformReadings.interval
            for frame in 0..<600 {
                let now = Double(frame) / 60
                while delivered + 0.128 <= now {
                    delivered += 0.128
                    while nextReading <= delivered {
                        readings.append(0.5, at: nextReading)
                        nextReading += WaveformReadings.interval
                    }
                }
                guard now > 1 else { continue }
                let bars = WaveformShape.bars(.live, readings: readings, at: now - WaveformReadings.displayLag, width: width, pitch: 3)
                XCTAssertLessThanOrEqual(bars.first!.x, WaveformShape.strokeWidth / 2 + 3, "width \(width), frame \(frame)")
            }
        }
    }

    func testARiseShowsAtOnceAndAFallEases() {
        var readings = WaveformReadings()
        readings.append(1, at: 0.05)
        readings.append(0, at: 0.10)
        XCTAssertEqual(readings.values[readings.values.count - 2], 1)
        XCTAssertEqual(readings.values[readings.values.count - 1], 0.7165, accuracy: 0.001, "falls over about 0.15 s, so a gap between syllables doesn't flicker")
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
        for k in 1...WaveformReadings.count { readings.append(Float(k % 5) / 5, at: Double(k) * WaveformReadings.interval) }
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
        for k in 1...WaveformReadings.count { readings.append(Float(k % 8) / 8, at: Double(k) * WaveformReadings.interval) }
        let held = WaveformShape.bars(.held, readings: readings, at: readings.newestAt, width: 140)
        let sweep = WaveformShape.bars(.sweep(elapsed: 0.7), readings: readings, at: readings.newestAt, width: 140)
        XCTAssertEqual(held.map(\.height), sweep.map(\.height), "the sweep only lights the held bars")
        XCTAssertGreaterThan(Set(held.map(\.height)).count, 5, "the bars follow the readings")
        XCTAssertGreaterThan(sweep.map(\.opacity).max()!, sweep.map(\.opacity).min()! + 0.5, "a light passes over")
    }

    func testATakeThatHeardNothingIsADottedLineNotAMadeUpShape() {
        var silent = WaveformReadings()
        for k in 1...WaveformReadings.count { silent.append(0.01, at: Double(k) * WaveformReadings.interval) }
        for mode in [WaveformShape.Mode.held, .sweep(elapsed: 0.4), .rest] {
            let bars = WaveformShape.bars(mode, readings: silent, at: silent.newestAt, width: 120)
            XCTAssertFalse(bars.isEmpty)
            XCTAssertTrue(bars.allSatisfy { $0.height == 0 }, "\(mode)")
        }
    }

    /// A mic whose buffers stop arriving: the line flattens, it doesn't empty.
    func testLiveBarsKeepABaselineWhenAudioStopsArriving() {
        var readings = WaveformReadings(endingAt: 0)
        for k in 1...WaveformReadings.count { readings.append(0.6, at: Double(k) * WaveformReadings.interval) }
        for stalled in [1.0, 5.0, 60.0] {
            let bars = WaveformShape.bars(.live, readings: readings, at: readings.newestAt + stalled, width: 190, pitch: 3)
            XCTAssertLessThanOrEqual(bars.first!.x, WaveformShape.strokeWidth / 2 + 3, "\(stalled) s")
            XCTAssertEqual(bars.last!.x, 190 - WaveformShape.strokeWidth / 2, accuracy: 1e-6, "\(stalled) s")
            XCTAssertEqual(bars.count, 63, accuracy: 1, "one bar per pitch, no gaps, \(stalled) s")
            XCTAssertTrue(bars.suffix(10).allSatisfy { $0.height <= 0.08 }, "the newest are baseline, \(stalled) s")
        }
        let afterAnHour = WaveformShape.bars(.live, readings: WaveformReadings(endingAt: 0), at: 3600, width: 190, pitch: 3)
        XCTAssertEqual(afterAnHour.count, 63, accuracy: 1, "only what fits is drawn")
    }

    func testATakeThatHeardNothingIsDottedEvenWhenItsReadingsAreOld() {
        let silent = WaveformReadings(endingAt: 0)
        for mode in [WaveformShape.Mode.held, .sweep(elapsed: 0.4)] {
            let bars = WaveformShape.bars(mode, readings: silent, at: 30, width: 120, pitch: 3)
            XCTAssertEqual(bars.count, 40, accuracy: 1, "\(mode)")
            XCTAssertTrue(bars.allSatisfy { $0.height == 0 }, "\(mode)")
        }
    }

    func testStartingShowsOnlyForASlowMicAndNeverFlashes() {
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: nil), 0, "never shown: straight to Recording")
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: 0.02), 0.48, accuracy: 0.0001, "just shown, so it stays half a second")
        XCTAssertEqual(StartingCue.holdAfterLive(shownFor: 1.7), 0)
    }

    func testSavedReadingsComeBackAsAFullSet() throws {
        let short = try JSONDecoder().decode(WaveformReadings.self, from: Data(#"{"values":[0.5,0.25]}"#.utf8))  // a take saved with fewer readings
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
