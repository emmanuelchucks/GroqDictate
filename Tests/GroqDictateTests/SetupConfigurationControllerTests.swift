import XCTest
@testable import GroqDictate
import GroqDictateCore

final class SetupConfigurationControllerTests: XCTestCase {
    func testMakeState_filtersAggregateDevicesAndRestoresSavedSelections() {
        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            loadSelectedMicrophoneID: { "usb-mic" },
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
            )
        )
    }

    func testMakeState_fallsBackWhenSavedMicIsNoLongerAvailable() {
        let controller = makeController(
            loadSelectedMicrophoneID: { "missing-mic" },
            loadInputDevices: {
                [AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 1)]
            }
        )

        let state = controller.makeState()

        XCTAssertNil(state.selectedMicrophoneID)
    }

    func testSave_rejectsInvalidKeysWithoutPersisting() {
        var savedAPIKeys: [String] = []
        var savedPreferences: [String?] = []

        let controller = makeController(
            saveAPIKey: { key in
                savedAPIKeys.append(key)
            },
            savePreferences: { mic in
                savedPreferences.append(mic)
            }
        )

        assertResult(
            controller.save(.init(apiKey: "   ", selectedMicrophoneID: nil)),
            equals: .failure(.emptyAPIKey)
        )
        assertResult(
            controller.save(.init(apiKey: "abc123", selectedMicrophoneID: nil)),
            equals: .failure(.invalidAPIKey)
        )
        XCTAssertTrue(savedAPIKeys.isEmpty)
        XCTAssertTrue(savedPreferences.isEmpty)
    }

    func testSave_persistsLocallyWithoutNetworkRoundTrip() {
        var savedAPIKey: String?
        var savedMicrophone: String?
        var savedFixes: String?

        let controller = makeController(
            loadInputDevices: {
                [AudioDevice(uid: "built-in", name: "MacBook Microphone", deviceID: 1)]
            },
            saveAPIKey: { key in
                savedAPIKey = key
            },
            savePreferences: { mic in
                savedMicrophone = mic
            },
            saveSpellingFixes: { savedFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "  gsk_live_key  ",
                selectedMicrophoneID: "missing-mic",
                spellingFixes: "  Groq: grog  "
            )
        )

        assertResult(result, equals: .success(()))
        XCTAssertEqual(savedAPIKey, "gsk_live_key")
        XCTAssertNil(savedMicrophone)
        XCTAssertEqual(savedFixes, "Groq: grog")
    }

    func testSave_skipsKeychainWriteWhenKeyIsUnchanged() {
        var savedSpellingFixes: String?

        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            saveAPIKey: { _ in XCTFail("Should not rewrite unchanged key") },
            savePreferences: { _ in },
            saveSpellingFixes: { savedSpellingFixes = $0 }
        )

        let result = controller.save(
            .init(
                apiKey: "gsk_existing",
                selectedMicrophoneID: nil,
                spellingFixes: "Groq: grog"
            )
        )

        assertResult(result, equals: .success(()))
        XCTAssertEqual(savedSpellingFixes, "Groq: grog")
    }

    func testSave_geminiNeedsItsKeyAndSavesTheEngineAndKey() {
        var savedEngine: TranscriptionEngine?
        var savedGeminiKeys: [String] = []

        let controller = makeController(
            loadAPIKey: { "gsk_existing" },
            saveTranscriptionEngine: { savedEngine = $0 },
            loadGeminiAPIKey: { "old-gemini" },
            saveGeminiAPIKey: { savedGeminiKeys.append($0) }
        )

        assertResult(
            controller.save(.init(apiKey: "gsk_existing", selectedMicrophoneID: nil, transcriptionEngine: .gemini, geminiAPIKey: "  ")),
            equals: .failure(.emptyGeminiAPIKey)
        )
        XCTAssertNil(savedEngine)

        assertResult(
            controller.save(.init(apiKey: "gsk_existing", selectedMicrophoneID: nil, transcriptionEngine: .gemini, geminiAPIKey: "old-gemini")),
            equals: .success(())
        )
        XCTAssertEqual(savedEngine, .gemini)
        XCTAssertEqual(savedGeminiKeys, [], "an unchanged key isn't rewritten")

        assertResult(
            controller.save(.init(apiKey: "gsk_existing", selectedMicrophoneID: nil, transcriptionEngine: .groq, geminiAPIKey: " new-gemini ")),
            equals: .success(())
        )
        XCTAssertEqual(savedEngine, .groq)
        XCTAssertEqual(savedGeminiKeys, ["new-gemini"])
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
        loadInputDevices: @escaping () -> [AudioDevice] = { [] },
        saveAPIKey: @escaping (String) throws -> Void = { _ in },
        savePreferences: @escaping (String?) -> Void = { _ in },
        loadSpellingFixes: @escaping () -> String = { "" },
        saveSpellingFixes: @escaping (String) -> Void = { _ in },
        saveTranscriptionEngine: @escaping (TranscriptionEngine) -> Void = { _ in },
        loadGeminiAPIKey: @escaping () -> String? = { nil },
        saveGeminiAPIKey: @escaping (String) throws -> Void = { _ in }
    ) -> SetupConfigurationController {
        SetupConfigurationController(
            loadAPIKey: loadAPIKey,
            loadSelectedMicrophoneID: loadSelectedMicrophoneID,
            loadInputDevices: loadInputDevices,
            saveAPIKey: saveAPIKey,
            savePreferences: savePreferences,
            loadSpellingFixes: loadSpellingFixes,
            saveSpellingFixes: saveSpellingFixes,
            saveTranscriptionEngine: saveTranscriptionEngine,
            loadGeminiAPIKey: loadGeminiAPIKey,
            saveGeminiAPIKey: saveGeminiAPIKey
        )
    }
}
