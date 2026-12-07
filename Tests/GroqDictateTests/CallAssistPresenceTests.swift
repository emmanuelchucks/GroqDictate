import Darwin
import Foundation
import XCTest
@testable import GroqDictate

final class CallAssistPresenceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gd-callassist-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testMissingSentinelReturnsFalse() {
        let missing = tempDir.appendingPathComponent("call-active.pid")
        XCTAssertFalse(CallAssistPresence.isLiveCallActive(sentinelURL: missing))
    }

    func testLiveCurrentProcessPIDReturnsTrue() throws {
        let sentinel = tempDir.appendingPathComponent("call-active.pid")
        try "\(getpid())\n".write(to: sentinel, atomically: true, encoding: .utf8)
        XCTAssertTrue(CallAssistPresence.isLiveCallActive(sentinelURL: sentinel))
    }

    func testStaleOrDeadPIDReturnsFalse() throws {
        let sentinel = tempDir.appendingPathComponent("call-active.pid")
        try "42424\n".write(to: sentinel, atomically: true, encoding: .utf8)
        XCTAssertFalse(
            CallAssistPresence.isLiveCallActive(
                sentinelURL: sentinel,
                isProcessAlive: { _ in false }
            )
        )
    }

    func testInvalidSentinelContentReturnsFalse() throws {
        let sentinel = tempDir.appendingPathComponent("call-active.pid")
        for bad in ["", "not-a-pid", "0", "-5"] {
            try bad.write(to: sentinel, atomically: true, encoding: .utf8)
            XCTAssertFalse(
                CallAssistPresence.isLiveCallActive(
                    sentinelURL: sentinel,
                    isProcessAlive: { _ in true }
                ),
                "Expected false for \(bad)"
            )
        }
    }
}
