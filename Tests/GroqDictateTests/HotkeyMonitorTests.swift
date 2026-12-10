import XCTest
@testable import GroqDictate

final class HotkeyMonitorTests: XCTestCase {
    func testHandleRightCommandTransition_triggersOncePerPressUntilReleased() {
        let monitor = makeMonitor()
        var pressCount = 0
        monitor.onRightCommandPress = { pressCount += 1 }

        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        XCTAssertEqual(pressCount, 1)

        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: false, isFallback: false))
        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: false, isFallback: false))

        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: true, isFallback: true))
        XCTAssertEqual(pressCount, 2)
    }

    func testConsumeEscapeIfNeeded_onlyDispatchesWhenStateAllowsIt() {
        let monitor = makeMonitor()
        var escapeCount = 0
        monitor.onEscapePress = { escapeCount += 1 }

        monitor.shouldConsumeEscape = { false }
        XCTAssertFalse(monitor.consumeEscapeIfNeeded(isFallback: false))
        XCTAssertEqual(escapeCount, 0)

        monitor.shouldConsumeEscape = { true }
        XCTAssertTrue(monitor.consumeEscapeIfNeeded(isFallback: true))
        XCTAssertEqual(escapeCount, 1)
    }

    func testHandleFallbackEvent_reportsEscapeConsumptionForLocalSuppression() {
        let monitor = makeMonitor()
        monitor.shouldConsumeEscape = { true }

        XCTAssertTrue(
            monitor.handleFallbackEvent(type: .keyDown, keyCode: 53, commandModifierActive: false)
        )
    }

    func testHandleFallbackEvent_tracksRightCommandTransitionsInFallbackMode() {
        let monitor = makeMonitor()
        var pressCount = 0
        monitor.onRightCommandPress = { pressCount += 1 }

        XCTAssertTrue(
            monitor.handleFallbackEvent(type: .flagsChanged, keyCode: 54, commandModifierActive: true)
        )
        XCTAssertFalse(
            monitor.handleFallbackEvent(type: .flagsChanged, keyCode: 54, commandModifierActive: true)
        )
        XCTAssertEqual(pressCount, 1)

        XCTAssertTrue(
            monitor.handleFallbackEvent(type: .flagsChanged, keyCode: 54, commandModifierActive: false)
        )
        XCTAssertFalse(
            monitor.handleFallbackEvent(type: .flagsChanged, keyCode: 54, commandModifierActive: false)
        )
    }

    func testRightCommandPassesThroughWithoutDictationWhileCallIsLive() {
        let monitor = makeMonitor(isCallLive: { true })
        var pressCount = 0
        monitor.onRightCommandPress = { pressCount += 1 }

        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: false, isFallback: false))
        XCTAssertEqual(pressCount, 0)
    }

    func testReleaseFollowsItsPressWhenCallStartsOrEndsWhileHeld() {
        var callLive = false
        let monitor = makeMonitor(isCallLive: { callLive })
        var pressCount = 0
        monitor.onRightCommandPress = { pressCount += 1 }

        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        callLive = true
        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: false, isFallback: false))
        XCTAssertEqual(pressCount, 1)

        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        callLive = false
        XCTAssertFalse(monitor.handleRightCommandTransition(isDown: false, isFallback: false))
        XCTAssertEqual(pressCount, 1)

        XCTAssertTrue(monitor.handleRightCommandTransition(isDown: true, isFallback: false))
        XCTAssertEqual(pressCount, 2)
    }

    private func makeMonitor(isCallLive: @escaping () -> Bool = { false }) -> HotkeyMonitor {
        HotkeyMonitor(dispatchToMain: { work in work() }, isCallLive: isCallLive)
    }
}
