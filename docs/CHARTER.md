# GroqDictate Charter

## What it is

Emmanuel's personal dictation tool on macOS and iPhone, transcribing speech through Groq Whisper, or through Gemini Transcribe with Groq as its fallback (`docs/gemini.md`).

- **macOS:** one global shortcut (`Right ⌘` start/stop, `Esc` cancel/dismiss), non-activating floating HUD, clipboard-first auto-paste, and a compact Settings window.
- **iPhone:** a trustworthy long-form recorder whose audio cannot disappear when calls, alarms, screen locks, or offline networks interrupt capture; parts upload while recording and assemble into one auto-copied transcript.

Good enough means: fast, boring, zero-friction daily dictation where words don't silently disappear and shared logic lives in one tested place.

## Size

- **Users:** 1 daily user (Emmanuel) across 1 Mac mini and 1 iPhone XR (iOS 18, permanently), plus a public GitHub repo for anyone self-building.
- **Volume:** tens of dictations per day across Mac and iPhone, from 10 s quick replies up to 25+ min line-by-line review sessions.
- **Implications:** no multi-user backend, no cloud sync service, no plugin marketplace. Clarity, deletion of duplicated or dead code, and direct platform primitives beat speculative abstraction.

## Principles (in priority order)

1. **Reliability and audio safety first.** Never lose captured audio on iPhone; never steal typing focus or lose the clipboard copy on macOS; never discard retained audio on an invalid-key error before the user fixes the key.
2. **One owner per job, platform before custom code.** Shared Groq API transport, transcript cleanup, Silero VAD, audio clipping/rewrapping, and Keychain access live once in `Packages/GroqDictateCore`. Platform shells own only what is genuinely platform-specific.
3. **Invalid states are impossible by construction.** One workflow state machine per app; menu items, buttons, and HUD labels derive directly from state rather than parallel flags.
4. **The person waits least and does least.** Instant local Settings save (no blocking network round-trip on Save); work starts as soon as inputs exist (both Mac and iOS roll finished 5-minute parts and upload them while recording continues); permissions surface in Settings only when broken.
5. **Preserve existing on-device data.** Mac Keychain (`com.groqdictate` / `groq-api-key`, `WhenUnlocked`), iOS Keychain (`com.groqdictate.ios` / `groq-api-key`, `AfterFirstUnlockThisDeviceOnly`), `UserDefaults` keys (`mic-uid`, `spelling-fixes`; the retired `groq-model` and `input-gain` are left unread), and on-iPhone recording manifests stay compatible with zero migration or re-onboarding.
6. **Calm, minimal surfaces.** Fixed-height HUD, steady semantic colors (red recording, blue transcribing, green copied, orange attention/error), zero spinners, zero dead menu items.

## Owners

| Job | Owner | Not |
|---|---|---|
| Speech-to-text API, retries, `Retry-After`, stalled-connection flush, error classification | `GroqDictateCore.GroqClient` (`URLSession` + `async/await`, parameterized policy & telemetry hooks); Gemini's one-attempt request in `GroqDictateCore.GeminiClient` | Separate Mac/iOS HTTP stacks, `NSLock`/`DispatchWorkItem` callback wrappers, or a 1-to-1 `TranscriptionEngine` passthrough |
| One recording to text: Gemini and its voice check (a setting), else Groq, phantom-phrase removal, dropped-stretch resend (sent together), spelling fixes | `GroqDictateCore.PartTranscription.run` (the one entry point for Mac, iPhone app and keyboard) over `TranscriptCleanup` + `SpellingFixes` + `GeminiOutcome` | Per-surface copies of the pipeline, audio trimming/padding or Whisper vocabulary prompts |
| Voice activity detection | `GroqDictateCore.SpeechCheck` (Silero VAD Core ML, CPU-only, loaded from `Bundle.module`) | Apple SoundAnalysis (GPU-only, fails in iOS background) or loudness thresholds |
| Audio clipping / ADTS→M4A passthrough rewrap | `GroqDictateCore.AudioClip` (`AVAssetExportSession`) | Duplicated export helpers across targets |
| Recording format: one lossy encode per take, in the safest form each surface allows | iPhone app and keyboard: raw AAC (ADTS) at the upload bitrate while recording, since iOS can end them mid-take and each ADTS frame stands alone; Mac: lossless WAV per part from its proven AudioQueue recorder (macOS doesn't end it mid-take), encoded once to AAC when the part ends | FLAC or M4A while recording on iOS (unreadable when cut off), or a second lossy encode anywhere |
| Upload format | `GroqDictateCore.UploadAudio` (32 kbps AAC in an M4A; `UploadAudio.prepared` for both clients) | FLAC or WAV uploads, per-surface encoders |
| Model | `GroqClient.model` (`whisper-large-v3`), `GeminiClient.model` (`gemini-transcribe-1`); each surface's Transcription setting picks the engine (`TranscriptionEngine`) | A model setting or Turbo |
| What the surfaces show alike: waveform bars, loudness scale, take timings, Starting cue, no-sound notice | `GroqDictateCore` `Waveform.swift` (`WaveformShape`, `WaveformReadings`, `LoudnessScale`) + `TakeTiming.swift` (`TakeTiming`, `StartingCue`) + `MicCue.swift` (`MicCue`, `MicInput`; the Mac only, so far); iPhone views in `EmberTheme.swift` (`HairlineWaveform`, `EmberMark`) for the dock and keyboard | Per-surface drawing code, made-up shapes, copied timings |
| Error wording shown to the user | `GroqDictateCore` `TranscriptionMessages.swift` (`GroqError.presentation`: a short line and its remedy; `SharedStrings`) | Per-app copies of the same messages, Groq's raw text |
| API key persistence | `GroqDictateCore.KeychainStore` (parameterized by platform service ID & accessibility) | Separate Mac/iOS Keychain implementations or `kSecUseDataProtectionKeychain` changes |
| macOS audio capture & device selection | `AudioToolbox` `AudioQueue` (`AudioRecorder.swift`, lossless 16 kHz PCM WAV capture, each finished part stored and uploaded as AAC M4A, 5-minute rolling parts + Bluetooth wake-up cue) | `AVAudioEngine` (crashes `-10868` with mismatched BlackHole/HFP/A2DP sample rates) or lossy capture |
| macOS global hotkeys, focus & auto-paste | `CGEventTap` (`HotkeyMonitor`) + `FocusTracker` + `NSPasteboard` + `CGEvent` Cmd+V | Requiring AX editable-field inspection (`PasteTargetInspector` deleted) |
| macOS / iOS diagnostics | Mac: `AppLog.swift` (`diagnostics.jsonl`); iOS: `TimingDiagnostics.swift` (`timing.jsonl`) | Forcing two different telemetry schemas into one fake abstraction |
| iPhone keyboard microphone | `WebMicrophone` (`WKWebView` `getUserMedia`, Full Access) resampled by `AVAudioConverter` to a 16 kHz raw AAC (ADTS) take at the upload bitrate, readable even when iOS ends the keyboard mid-write | `AVAudioSession`/`AVAudioEngine` in the extension (iOS gives keyboards no microphone of their own) |
| Settings the keyboard reads (API key, spelling fixes) | `SharedKeychain`: the app's own keychain group, written by the app only | App Groups (a free Apple team has none) or a second settings store the keyboard writes |
| iOS crash-safe multi-part capture & recovery | `AudioCaptureService` (raw ADTS AAC) + `SessionStore` actor | `AVAudioRecorder` M4A (loses sample table on kill) |
| Xcode project definition & signed Mac install | `project.yml` (XcodeGen) + `Makefile` (`make install` verifies `DEVELOPMENT_TEAM`) | Ad-hoc `xcodebuild` / `codesign` commands |

## In, deferred, out

- **In:** `Packages/GroqDictateCore` local Swift Package (GroqClient, PartTranscription, TranscriptCleanup, SpeechCheck + bundled Silero Core ML model, AudioClip + UploadAudio, KeychainStore, and what every surface shows alike: waveform, timings, error wording); deleting duplicated Mac/iOS transport, Keychain, `TranscriptionEngine`, `GroqModelValidator`, and dead `PasteTargetInspector`; instant local Settings save on Mac (retaining audio on key error and auto-retrying after Save).
- **Deferred (evidence-gated):** Slimming `AudioRecorder.swift` (only with Bluetooth start-latency verification); Gemini Live streaming (only once Google completes every turn).
- **Out:** Pause-based chunk splitting (measured worse punctuation and 3× API calls on 3 real captures, 3 Dec 2026); trailing digital silence padding (audio already ends in silence and Whisper hallucinates on silence); cloud accounts/sync, always-on meeting recorder, clipboard restoration, multi-window Mac UI.

## Decisions

- **2026-11:** iPhone color/layout contract locked (`docs/product.md`).
- **2026-11:** Silero VAD Core ML CPU-only + dropped-stretch resend + post-transcription `SpellingFixes` (`docs/transcript-cleanup.md`).
- **2026-12-03:** Align macOS HUD, Settings, and menu bar with iOS GroqDictate and CallAssist minimalism; `make install` enforces `TeamIdentifier=G729H95F8U`.
- **2026-12-03:** Empirical real-audio test (3 Mac captures, 84–137 s) confirmed `whisper-large-v3` fixes multiple `turbo` errors (`shared core`, `control my Mac`, `diagnostic.jsonl`, `vanishes under`) while pause-splitting hurt punctuation and silence padding added nothing.
- **2026-12-08:** iPhone faster entry is a keyboard extension (no app switch, text inserted at the cursor), chosen by Emmanuel over the Control Centre button, which still opens the app (7 Dec spike).
- **2026-12-08:** The keyboard sits beside Apple's rather than replacing it (replacing it would lose swipe typing, and iOS falls back to its own keyboard anyway). Its look is the one Emmanuel picked from four other models' designs (Carbon v3): a Mac-panel readout card, Cancel/Undo as a fixed key, delete above the record button and away from return (`docs/product.md`).
- **2026-12-09:** The keyboard becomes the app's dock over one key bar, delete at the far left (his pick of three placements on the XR; keeping return, since search fields have no other way to submit).
- **2026-12-09:** The iPhone dock becomes the keyboard's readout beside the record disc, picked by Emmanuel on the XR from six designs by four models (`docs/product.md`).
- **2026-12-03:** Consolidate shared code into `Packages/GroqDictateCore`, drop `GroqModelValidator` ("Checking Groq…") with Mac invalid-key audio retention + auto-retry on Save, and keep Mac's proven lossless `AudioQueue` capture instead of `AVAudioEngine`.
- **2026-12-10:** The Mac's input-gain setting is gone. It multiplied the samples after capture, which raises the voice and the background noise together, so nothing new becomes audible to Whisper (trained on recordings at every loudness), and above 1× it only risked clipping. Input level belongs to macOS (Sound › Input), which acts before the audio is captured.
- **2026-12-10:** Every surface uploads 32 kbps AAC (M4A), after 11 of Emmanuel's Mac recordings sent both ways: the text was identical on all six under about a minute, about 5% of words differed on the 5-minute parts with wins both ways, at a quarter of FLAC's bytes; the wait after Stop is mostly the upload. `whisper-large-v3` only, with the model setting removed (Turbo differed on 11% of words, mostly errors, and wasn't faster). Waveform, loudness scale, take timings, "Starting…" (0.3 s grace, 0.5 s minimum) and error wording move into `GroqDictateCore`, so the Mac panel, iPhone dock and keyboard show them alike; no speech is a calm outcome with no Retry everywhere.
- **2026-12-11:** The Mac can transcribe with Gemini Transcribe (Settings › Transcription), after a bench on 166 of Emmanuel's takes: names and work words right about 50 times to Groq's 4, no more dropped words, as fast at Stop. Groq is the fallback for a failed request or text that doesn't fit the voice Silero hears; Live streaming isn't used (`docs/gemini.md`).
- **2026-12-11:** A mic that sends only exact zeros says so on the Mac ("No sound from <mic>") instead of Starting forever, after 10 Dec's hour of dead Desk Mic takes. The rule is `MicCue` in the core, fed by the recorder's `MicInput` and drawn by the panel, which replaced the push from the recorder's ready handler. Parts without sound are never uploaded (`docs/no-sound.md`).
- **2026-12-12:** Gemini on the iPhone app and keyboard too, the same shape as the Mac: Settings › Transcription, keys and choice in the shared Keychain. Nothing argued for waiting: the fallback covers the risks, and in a six-engine comparison on the same takes Gemini made the fewest mistakes.
