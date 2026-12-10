# Consolidation Design: `GroqDictateCore` + Deduplicated macOS/iOS Clients

## Goal

Move all genuinely shared logic into one local Swift Package (`Packages/GroqDictateCore`) compiled into both macOS and iOS targets, delete the duplicated transport, Keychain, validator, and dead code (~1,500+ lines removed net), and remove the blocking `"Checking Groq…"` network check on macOS Settings Save while keeping Mac audio safe across key fixes.

## Package & Target Shape

```text
Packages/GroqDictateCore/
├── Package.swift                       (macOS 14+, iOS 17+, Swift 5.9, .copy("Resources/silero-vad.mlmodelc"))
├── Sources/GroqDictateCore/
│   ├── Models.swift                    (TranscriptSegment, GroqTranscript, GroqModelOption, GroqError, DurationFormatting)
│   ├── GroqClient.swift                (async/await upload, parameterized Policy, Retry-After, flush-on-stall, extension-based MIME/filename, event + per-attempt delegate hooks)
│   ├── TranscriptCleanup.swift         (PhantomPhrases, TranscriptCleanup, SpellingFixes — moved from Shared/)
│   ├── SpeechCheck.swift               (Silero Core ML CPU-only VAD — loads silero-vad.mlmodelc from Bundle.module)
│   ├── AudioClip.swift                 (AVAssetExportSession M4A range slicing + ADTS passthrough rewrap)
│   ├── KeychainStore.swift             (Generic password store parameterized by service & accessibility)
│   └── Resources/
│       └── silero-vad.mlmodelc         (Single copy bundled via Bundle.module for swift test, macOS, and iOS)
└── Tests/GroqDictateCoreTests/
    ├── GroqClientTests.swift           (HTTP status mapping, Retry-After, multipart/MIME, error parsing, policy behavior)
    └── TranscriptCleanupTests.swift    (Moved from Tests/GroqDictateTests/ — verifies Silero Bundle.module loading too)
```

## Exact Deletions

| Deleted file | Lines | Replacement |
|---|---:|---|
| `Sources/Services/GroqAPI.swift` | 803 | `GroqDictateCore.GroqClient` (`Policy.macOS`) |
| `Sources/Services/TranscriptionEngine.swift` | 177 | Small async closure/protocol adapter inside `DictationWorkflowCoordinator` (~15 lines) |
| `Sources/Services/GroqModelValidator.swift` | 92 | Removed — instant local `gsk_` check on Save; retained audio auto-retries if saved after invalid-key error |
| `Sources/Services/PasteTargetInspector.swift` | 72 | Dead code (instantiated, never called) |
| `Sources/Core/KeychainHelper.swift` | 79 | `GroqDictateCore.KeychainStore` (`service: "com.groqdictate"`, `accessibility: kSecAttrAccessibleWhenUnlocked`) |
| `iOS/Sources/Services/GroqIOSClient.swift` | 230 | `GroqDictateCore.GroqClient` (`Policy.iOS`) |
| `iOS/Sources/Services/IOSKeychainStore.swift` | 47 | `GroqDictateCore.KeychainStore` (`service: "com.groqdictate.ios"`, `accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) |
| `Shared/` (3 files + model folder) | 535 | Moved into `Packages/GroqDictateCore` |
| `Tests/GroqDictateTests/GroqAPI*.swift`, `GroqTranscriptionEngineTests.swift`, `TranscriptCleanupTests.swift` | ~700 | Consolidated into `Packages/GroqDictateCore/Tests/GroqDictateCoreTests/` |

*(Kept in place: `Sources/Services/AudioRecorder.swift` & `AudioPreprocessor.swift` — proven lossless `AudioQueue` + Bluetooth wake-up cue; `iOS/Sources/Services/AudioExport.swift` trimmed to `SharedAudio` Transferable only; `AppLog.swift` and `TimingDiagnostics.swift` remain platform-owned.)*

## Key Design Contracts

1. **`GroqClient` parameterized policy & telemetry:**
   - `Policy.macOS`: `requestTimeout: 12`, `resourceTimeout: 30`, `sessionMode: .ephemeralPerAttempt`, `maxRateLimitWait: 20`, `maxBytes: 25 * 1024 * 1024`.
   - `Policy.iOS`: `requestTimeout: 45`, `resourceTimeout: 45`, `sessionMode: .sharedWithFlushOnTransportError`, `maxRateLimitWait: 20`, `maxBytes: 24 * 1024 * 1024`.
   - **Retry rules (unified):** up to 3 attempts; retries `498` (capacity), `500...599`, `424` when transient, `429` when `Retry-After <= maxRateLimitWait` (or brief backoff if absent), and transient transport errors (never `CancellationError` or `URLError.cancelled`, never `DecodingError`).
   - **Empty text:** `GroqClient` returns `GroqTranscript(text: "", ...)` as success. iOS treats empty text as a completed silent segment; macOS shows a calm "No speech detected" notice with nothing to retry and resolves the take's audio.
   - **Extension-based MIME & filename:** `.flac` → `audio.flac` / `audio/flac`, `.m4a` → `audio.m4a` / `audio/mp4`, `.wav` → `audio.wav` / `audio/wav` (fixing the existing Mac bug where `.m4a` cleanup clips were sent as `audio/wav`).
   - **Upload format:** every upload is 32 kbps AAC in an M4A. `.aac` files are passthrough-rewrapped to `.m4a` via `AudioClip.rewrapToM4A` (failure throws `.unreadableAudio`, non-retryable, identical to Groq `invalid_media_file`); `.m4a` goes as it is; anything else is encoded by `UploadAudio`, and the original goes up only if encoding fails.
   - **Telemetry hooks:** `onEvent: ((Event) -> Void)?` reports `attemptStarted`, `responseReceived`, `attemptSucceeded`, `attemptFailed`, `retryScheduled` (with request ID, attempt, elapsed, status/URLError code, `x-request-id`) and `makeTaskDelegate: ((UUID, Int) -> URLSessionTaskDelegate?)?` creates iOS's per-attempt `UploadMetricsDelegate`.
   - **User-facing copy:** `GroqError.presentation` (`TranscriptionMessages.swift`) gives every surface the same short line and remedy; the apps keep only their own non-transcription strings.

2. **Instant Settings Save on Mac (matching iOS audio safety):**
   - `SetupConfigurationController.save(_:)` becomes synchronous (`Result<Void, SetupSaveError>`): validates non-empty + `gsk_` prefix, saves to Keychain + `UserDefaults`, returns immediately.
   - On `.invalidKey` / `.restrictedAccount` error in `DictationWorkflowCoordinator`, opening Settings keeps `lastAudioFileURL` intact; when Settings saves, if `lastAudioFileURL` is still on disk from a key error, `DictationWorkflowCoordinator` automatically retries that recording (matching iOS's `retryAll()`).

3. **XcodeGen (`project.yml`) + Package Linking:**
   - Declare `packages: GroqDictateCore: { path: Packages/GroqDictateCore }`.
   - Link `package: GroqDictateCore` into `GroqDictate` and `GroqDictateIOS` **only** (never into `GroqDictateTests` or `GroqDictateIOSTests` hosted bundles).
   - Remove the old `Shared` source entries and duplicate `silero-vad.mlmodelc` resource entries from `project.yml`.

## Verification

1. `swift test --package-path Packages/GroqDictateCore` on Mac mini (verifying `GroqClient`, `TranscriptCleanup`, `SpellingFixes`, and `Silero.model != nil` via `Bundle.module`).
2. `make test` (signed macOS unit tests + `verify-generated-project`) and `make ios-build` + iOS unit tests.
3. `make install` on Mac mini (`TeamIdentifier=G729H95F8U`, clean `GitCommit`), verifying live:
   - Existing Keychain API key loads with zero prompts.
   - All 4 TCC permissions green + `hotkey_monitor_start: ready: event tap active`.
   - `Silero` model bundle exists inside `/Applications/GroqDictate.app/Contents/Resources/`.
   - Live Settings instant Save + `Diagnostics…` verified via `cua-driver`.
