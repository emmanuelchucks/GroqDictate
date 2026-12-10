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
        for value in 1...70 { readings.append(Float(value) / 100) }
        XCTAssertEqual(readings.values.count, WaveformReadings.count)
        XCTAssertEqual(readings.values.first, 0.07)
        XCTAssertEqual(readings.values.last, 0.70)
    }

    func testTranscribingHoldsTheTakesOwnShape() {
        let readings: [Float] = (0..<64).map { Float($0 % 8) / 8 }
        let held = WaveformShape.bars(.held, readings: readings, count: 40)
        let sweep = WaveformShape.bars(.sweep(elapsed: 0.7), readings: readings, count: 40)
        XCTAssertEqual(held.map(\.height), sweep.map(\.height), "the sweep only lights the held bars")
        XCTAssertNotEqual(Set(held.map(\.height)).count, 1, "the bars follow the readings")
        XCTAssertEqual(held.count, 40)
        XCTAssertGreaterThan(sweep.map(\.opacity).max()!, sweep.map(\.opacity).min()! + 0.5, "a light passes over")
    }

    func testATakeThatHeardNothingIsADottedLineNotAMadeUpShape() {
        let silent = [Float](repeating: 0.01, count: 64)
        for mode in [WaveformShape.Mode.held, .sweep(elapsed: 0.4), .rest] {
            XCTAssertTrue(WaveformShape.bars(mode, readings: silent, count: 30).allSatisfy { $0.height == 0 }, "\(mode)")
        }
    }

    func testLiveBarsAreTheMostRecentReadingsInTheLiveColour() {
        var readings = [Float](repeating: 0, count: 64)
        readings[63] = 1
        let bars = WaveformShape.bars(.live, readings: readings, count: 20)
        XCTAssertTrue(bars.allSatisfy(\.isLive))
        XCTAssertEqual(bars.indices.max { bars[$0].height < bars[$1].height }, 19, "the newest reading is at the right")
        XCTAssertEqual(WaveformShape.barCount(width: 1000), 64)
        XCTAssertEqual(WaveformShape.barCount(width: 34), 16)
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
        empty.append(1)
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
