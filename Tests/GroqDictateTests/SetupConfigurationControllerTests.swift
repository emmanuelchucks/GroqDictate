import XCTest
@testable import GroqDictate

final class SetupConfigurationControllerTests: XCTestCase {
    func testModelOptionsUseAccurateDefaultAndExcludeRemovedDistilModel() {
        XCTAssertEqual(Config.DefaultValue.model, "whisper-large-v3")
        XCTAssertEqual(Config.modelOptions.map(\.id), ["whisper-large-v3", "whisper-large-v3-turbo"])
        XCTAssertEqual(Config.resolvedModelID("distil-whisper-large-v3-en"), Config.DefaultValue.model)
    }

    func testMakeState_filtersAggregateDevicesAndRestoresSavedSelections() {
        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            loadSelectedModelID: { "whisper-large-v3" },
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
                selectedModelID: "whisper-large-v3",
                modelOptions: Config.modelOptions,
                microphoneOptions: [
                    .init(id: "built-in", title: "MacBook Microphone"),
                    .init(id: "usb-mic", title: "USB Mic")
                ],
                selectedMicrophoneID: "usb-mic",
                inputGain: 4.2
            )
        )
    }

    func testMakeState_fallsBackWhenSavedSelectionsAreNoLongerAvailable() {
        let controller = makeController(
            loadSelectedModelID: { "distil-whisper-large-v3-en" },
            loadSelectedMicrophoneID: { "missing-mic" },
            loadInputGain: { 0 },
            loadInputDevices: {
                [AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 1)]
            }
        )

        let state = controller.makeState()

        XCTAssertEqual(state.selectedModelID, Config.DefaultValue.model)
        XCTAssertNil(state.selectedMicrophoneID)
        XCTAssertEqual(state.inputGain, Config.DefaultValue.inputGain)
    }

    func testSave_rejectsInvalidKeysWithoutPersisting() {
        var savedAPIKeys: [String] = []
        var savedPreferences: [(String, String?, Float)] = []

        let controller = makeController(
            saveAPIKey: { key in
                savedAPIKeys.append(key)
            },
            savePreferences: { model, mic, gain in
                savedPreferences.append((model, mic, gain))
            }
        )

        assertResult(
            controller.save(.init(apiKey: "   ", selectedModelID: Config.DefaultValue.model, selectedMicrophoneID: nil, inputGain: 5)),
            equals: .failure(.emptyAPIKey)
        )
        assertResult(
            controller.save(.init(apiKey: "abc123", selectedModelID: Config.DefaultValue.model, selectedMicrophoneID: nil, inputGain: 5)),
            equals: .failure(.invalidAPIKey)
        )
        XCTAssertTrue(savedAPIKeys.isEmpty)
        XCTAssertTrue(savedPreferences.isEmpty)
    }

    func testSave_persistsLocallyWithoutNetworkRoundTrip() {
        var savedAPIKey: String?
        var savedModel: String?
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
            savePreferences: { model, mic, gain in
                savedModel = model
                savedMicrophone = mic
                savedGain = gain
            },
            saveSpellingFixes: { savedFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "  gsk_live_key  ",
                selectedModelID: "whisper-large-v3",
                selectedMicrophoneID: "missing-mic",
                inputGain: 3.5,
                spellingFixes: "  Groq: grog  "
            )
        )

        assertResult(result, equals: .success(()))
        XCTAssertEqual(savedAPIKey, "gsk_live_key")
        XCTAssertEqual(savedModel, "whisper-large-v3")
        XCTAssertNil(savedMicrophone)
        XCTAssertEqual(savedGain, 3.5)
        XCTAssertEqual(savedFixes, "Groq: grog")
    }

    func testSave_skipsKeychainWriteWhenKeyIsUnchanged() {
        var savedSpellingFixes: String?
        var savedGain: Float?

        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            loadSelectedModelID: { "whisper-large-v3" },
            loadInputGain: { 1.0 },
            saveAPIKey: { _ in XCTFail("Should not rewrite unchanged key") },
            savePreferences: { _, _, gain in savedGain = gain },
            saveSpellingFixes: { savedSpellingFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "gsk_existing",
                selectedModelID: "whisper-large-v3-turbo",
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
        loadSelectedModelID: @escaping () -> String? = { nil },
        loadSelectedMicrophoneID: @escaping () -> String? = { nil },
        loadInputGain: @escaping () -> Float = { 0 },
        loadInputDevices: @escaping () -> [AudioDevice] = { [] },
        saveAPIKey: @escaping (String) throws -> Void = { _ in },
        savePreferences: @escaping (String, String?, Float) -> Void = { _, _, _ in },
        loadSpellingFixes: @escaping () -> String = { "" },
        saveSpellingFixes: @escaping (String) -> Void = { _ in }
    ) -> SetupConfigurationController {
        SetupConfigurationController(
            loadAPIKey: loadAPIKey,
            loadSelectedModelID: loadSelectedModelID,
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
