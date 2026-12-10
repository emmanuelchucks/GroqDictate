import XCTest
@testable import GroqDictate

final class SetupConfigurationControllerTests: XCTestCase {
    func testMakeState_filtersAggregateDevicesAndRestoresSavedSelections() {
        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            loadSelectedMicrophoneID: { "usb-mic" },
            loadInputGain: { 4.2 },
            loadInputDevices: {
                [
                    AudioDevice(uid: "CADefaultDeviceAggregate-1", name: "System Aggregate", deviceID: 1),
                    AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 2),
                    AudioDevice(uid: "usb-mic", name: "USB Mic", deviceID: 3)
                ]
            }
        )

        let state = controller.makeState()

        XCTAssertEqual(
            state,
            SetupConfigurationState(
                existingAPIKey: "gsk_existing",
                microphoneOptions: [
                    .init(id: "built-in", title: "MacBook Microphone"),
                    .init(id: "usb-mic", title: "USB Mic")
                ],
                selectedMicrophoneID: "usb-mic",
                inputGain: 4.2
            )
        )
    }

    func testMakeState_fallsBackWhenSavedMicIsNoLongerAvailable() {
        let controller = makeController(
            loadSelectedMicrophoneID: { "missing-mic" },
            loadInputGain: { 0 },
            loadInputDevices: {
                [AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 1)]
            }
        )

        let state = controller.makeState()

        XCTAssertNil(state.selectedMicrophoneID)
        XCTAssertEqual(state.inputGain, Config.DefaultValue.inputGain)
    }

    func testSave_rejectsInvalidKeysWithoutPersisting() {
        var savedAPIKeys: [String] = []
        var savedPreferences: [(String?, Float)] = []

        let controller = makeController(
            saveAPIKey: { key in
                savedAPIKeys.append(key)
            },
            savePreferences: { mic, gain in
                savedPreferences.append((mic, gain))
            }
        )

        assertResult(
            controller.save(.init(apiKey: "   ", selectedMicrophoneID: nil, inputGain: 5)),
            equals: .failure(.emptyAPIKey)
        )
        assertResult(
            controller.save(.init(apiKey: "abc123", selectedMicrophoneID: nil, inputGain: 5)),
            equals: .failure(.invalidAPIKey)
        )
        XCTAssertTrue(savedAPIKeys.isEmpty)
        XCTAssertTrue(savedPreferences.isEmpty)
    }

    func testSave_persistsLocallyWithoutNetworkRoundTrip() {
        var savedAPIKey: String?
        var savedMicrophone: String?
        var savedGain: Float?
        var savedFixes: String?

        let controller = makeController(
            loadInputDevices: {
                [AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 1)]
            },
            saveAPIKey: { key in
                savedAPIKey = key
            },
            savePreferences: { mic, gain in
                savedMicrophone = mic
                savedGain = gain
            },
            saveSpellingFixes: { savedFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "  gsk_live_key  ",
                selectedMicrophoneID: "missing-mic",
                inputGain: 3.5,
                spellingFixes: "  Groq: grog  "
            )
        )

        assertResult(result, equals: .success(()))
        XCTAssertEqual(savedAPIKey, "gsk_live_key")
        XCTAssertNil(savedMicrophone)
        XCTAssertEqual(savedGain, 3.5)
        XCTAssertEqual(savedFixes, "Groq: grog")
    }

    func testSave_skipsKeychainWriteWhenKeyIsUnchanged() {
        var savedSpellingFixes: String?
        var savedGain: Float?

        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            loadInputGain: { 1.0 },
            saveAPIKey: { _ in XCTFail("Should not rewrite unchanged key") },
            savePreferences: { _, gain in savedGain = gain },
            saveSpellingFixes: { savedSpellingFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "gsk_existing",
                selectedMicrophoneID: nil,
                inputGain: 2.5,
                spellingFixes: "Groq: grog"
            )
        )

        assertResult(result, equals: .success(()))
        XCTAssertEqual(savedGain, 2.5)
        XCTAssertEqual(savedSpellingFixes, "Groq: grog")
    }

    private func assertResult(
        _ received: Result<Void, SetupSaveError>,
        equals expected: Result<Void, SetupSaveError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch (received, expected) {
        case (.success, .success):
            break
        case (.failure(let receivedError), .failure(let expectedError)):
            XCTAssertEqual(receivedError, expectedError, file: file, line: line)
        default:
            XCTFail("Expected \(expected), received \(received)", file: file, line: line)
        }
    }

    private func makeController(
        loadAPIKey: @escaping () -> String? = { nil },
        loadSelectedMicrophoneID: @escaping () -> String? = { nil },
        loadInputGain: @escaping () -> Float = { 0 },
        loadInputDevices: @escaping () -> [AudioDevice] = { [] },
        saveAPIKey: @escaping (String) throws -> Void = { _ in },
        savePreferences: @escaping (String?, Float) -> Void = { _, _ in },
        loadSpellingFixes: @escaping () -> String = { "" },
        saveSpellingFixes: @escaping (String) -> Void = { _ in }
    ) -> SetupConfigurationController {
        SetupConfigurationController(
            loadAPIKey: loadAPIKey,
            loadSelectedMicrophoneID: loadSelectedMicrophoneID,
            loadInputGain: loadInputGain,
            loadInputDevices: loadInputDevices,
            saveAPIKey: saveAPIKey,
            savePreferences: savePreferences,
            loadSpellingFixes: loadSpellingFixes,
            saveSpellingFixes: saveSpellingFixes
        )
    }
}
