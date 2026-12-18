# Architecture Notes

This document captures non-obvious implementation decisions and runtime constraints. It is not a file-by-file code map.

## Code ownership

- `Packages/GroqDictateCore/` is the local Swift package shared by macOS and iOS. It owns the Groq Whisper HTTP client (`GroqClient`, `GroqError`, `GroqTranscript`, `GroqModelOption`), the Gemini Transcribe request the Mac can use instead (`GeminiClient`, `GeminiOutcome`; `docs/gemini.md`), phantom-phrase and dropped-speech recovery (`TranscriptCleanup`, `SpeechCheck` with its bundled `silero-vad.mlmodelc`, `AudioClip`, `SpellingFixes`), `KeychainStore`, and `DurationFormatting`.
- `Sources/App/` coordinates macOS app lifecycle, workflow state, and cross-service decisions.
- `Sources/Core/` owns macOS constants, strings, config, and diagnostics primitives.
- `Sources/Services/` owns macOS integrations with audio (`AudioRecorder`, `AudioPreprocessor`), focus, hotkeys, and permissions.
- `Sources/UI/` renders the macOS floating panel and Settings UI.
- `iOS/Sources/` owns the iPhone capture, durable ADTS session store, background/interruption handling, timing diagnostics, and SwiftUI views.

Keep business transitions out of UI views. Keep user-facing copy out of low-level services and `GroqDictateCore`.

## iOS target

The iPhone app is a separate `GroqDictateIOS` target in the same repository. It owns a materially different capture workflow under `iOS/Sources/` rather than adding iOS conditionals to the macOS menu-bar code.

Its durable unit is a recording session: ordered five-minute segments (parts) and an atomically written JSON manifest. Audio is recorded in takes. A take is one run of the recorder, from Record or Resume to Stop or a pause, written to one raw AAC (ADTS, `take-NN.aac`) file. Every ADTS frame carries its own header and length, so a take can be read up to its last whole frame while the recorder is still writing it or after the app was killed, where an M4A from `AVAudioRecorder` has no sample table until `stop()`. A part is a byte range of its take (`startByte`, `endByte`; nil is the file's start or end). Recordings from before 14 Nov have a file per part, and those read as whole files.

The recorder is never stopped or started at a five-minute rollover. iOS refuses to start recording from the background (`CMSUtility_IsAllowedToStartRecording … is in the background`), and Auto-Lock often lands on the rollover, so stopping one recorder and starting the next at a rollover would end the recording there. A rollover is one `SessionStore.rollOver` step: it ends the live part at the last whole frame on disk and starts the next part at that frame, so neighbouring parts share one frame (AAC frames overlap when decoded, so each part's edges decode cleanly). If nothing new is on disk, it tries again five seconds later. When the recorder stops (Stop, a pause, a lost route, a kill), the live part ends at its last whole frame; a part holding only the shared frame is complete with no text. For the upload, the speech check and the second request, `SessionStore.partAudio` copies a part of a take to a temporary file (a whole-file part is used as it is). Groq doesn't accept ADTS, so each upload first rewraps that file as a temporary M4A with a passthrough `AVAssetExportSession` (no re-encoding). Groq's `invalid_media_file` marks a segment unreadable instead of retryable. Completed segments move through `pending`, `transcribing`, `complete`, or retryable `failed`; a take with no audio becomes non-retryable `unavailable`. Source audio is never deleted automatically; the user can delete a recording that isn't recording or transcribing, and the recording's detail shares each take's file. On relaunch, interrupted capture and upload states are reconciled against the files that actually exist, and a session left recording or paused becomes finished with its saved parts pending.

Every manifest change goes through `SessionStore.update`, which applies one change to the latest saved copy inside the store actor, so recorder and transcription writes can't overwrite each other. Writers address segments by id. While a session is the current recording, its session-level state belongs to the recorder; transcription only sets it after stop. Transcription runs one pass per session at a time (`SerialRunner`); a request made during a pass gets another pass, so a segment that becomes pending mid-pass isn't skipped. A pass claims the earliest `pending` segment from the latest saved state each round, so segments that become pending mid-pass are included; retry and Stop turn `failed` back into `pending`. Each finished segment is transcribed at rollover while the next one records, so at Stop only the last segment is left. Its Whisper prompt is the last ~200 characters of the previous segment's cleaned text, so a segment that starts mid-sentence continues it. Each segment stores Groq's text (`rawTranscript`) and the cleaned text (`transcript`): phantom phrases and prompt echoes over stretches with no voice are removed, and one with a voice under it is sent to Groq again on its own in case Whisper replaced real words (`docs/transcript-cleanup.md`). Silence is a completed segment with empty text.

Audio-session interruptions and a lost audio route finalize the active segment and pause the session. Resume has one gate, `RecordingLifecycle.beginResume()`, which only `interrupted` passes. Three things go through it: the Resume button; iOS's interruption-ended notice when it says the app should resume; and returning to the app. The return path exists because alarms and timers often send no ended notice (seen on the iPhone XR, iOS 18.5). It's skipped while CallKit reports a call, since a call keeps the mic, and it fails quietly. A refused restart removes its reserved take, keeps the session paused and logs iOS's error code. This preserves pre-interruption audio but cannot capture through an accepted phone call, which owns the microphone. Five-minute rollover is not an interruption and never touches the recorder or the audio session.

The app records from its in-app control using a mixable audio-session configuration (`.playAndRecord`, `.default`, `.allowBluetoothHFP` plus `.mixWithOthers`). Apple supports explicit `.mixWithOthers` with `.playAndRecord`, but not with `.record`. Capture activates the session explicitly before `record()`, which only reports a Bool, so a refusal comes with iOS's reason; stop deactivates the session normally, and the app does not keep an idle recording session active.

The first iOS version sends bounded segments directly to Groq using a Keychain-stored API key. Spelling fixes are an ordinary local setting, applied when a transcript is shown or copied, so editing them fixes older recordings too; the recording's detail offers "Copy original" when cleanup removed something. When every segment of the session just stopped completes while the app is active, the assembled nonempty transcript is automatically written to the system clipboard; the recorder card says so for two seconds (`TakeTiming.resultShownOnPhone`) with a success haptic, then returns to idle, and the list row marks the recording while its text is still on the clipboard (by the pasteboard's change count). iOS silently drops `UIPasteboard.general` writes from the background (and can still bump `changeCount` locally while leaving the system clipboard unchanged), so the app never writes to the pasteboard unless `UIApplication.shared.applicationState == .active`. Instead, Stop persists a pending clipboard copy (which expires after an hour) and, if transcription finishes while the app is not active, posts a persistent "Tap to copy" notification with sound/vibration; returning to the app (including after a background kill) writes the clipboard on `didBecomeActiveNotification`, plays the success haptic, and clears the notification. Manual copy remains available from session detail. Each transcription run holds a UIKit background task, since leaving the app to paste is the usual next step. Rate limits honour Groq's `retry-after` seconds up to 20 seconds, then leave the segment for manual retry. A backend may later own credentials and background jobs, but it must preserve the local durable queue and recovery contract.

iOS keeps bounded, local timing diagnostics in `Library/Application Support/GroqDictate/Diagnostics/` (`timing.jsonl` and one rotated file, at most 256 KiB each, excluded from backups). Events correlate recording and request UUIDs with attempt timing, HTTP status, retry decisions, transport phases, and app lifecycle transitions. They never include audio, transcript, spelling fixes, credentials, response bodies, arbitrary errors, addresses, URLs, or unrestricted headers. Uploads share one `URLSession` so later segments and retries can reuse a warm connection. A request with nothing received for 45 s times out (the slowest that worked on cellular took 23 s, 18 s of it connecting); a retry after a transport failure calls `flush()` first so it opens a new connection rather than reusing a stalled one. `transcriptReady` records seconds from stop to text and the audio length; its code is 1 when copied immediately while active, 10 when deferred in the background ("Tap to copy"), and 2 when a deferred copy completes on returning to the app. Transaction metrics record enough metadata to distinguish connection, upload, and response stalls without exposing request content.

Recorder UI is one `DockState`, derived from an explicit `idle`, `starting`, `recording`, `stopping`, `interrupted` or `resuming` lifecycle, and after stop from the stopped session (transcribing, copied, no speech, or not transcribed with Retry); `stopping` already reads as transcribing. `RecorderDock` draws only that value, with every line always laid out so nothing moves between states. Resume is available only for `interrupted`; a normal stop enters `stopping` synchronously before recorder finalization so asynchronous persistence cannot momentarily present interruption UI. The model alone decides what the dock says while the mic opens: "Starting…" appears only once `starting` has lasted `StartingCue.grace` (0.3 s), and if it appeared, the dock keeps it up to `StartingCue.minimumShown` (0.5 s) after the recorder goes live (`holdsStartingCue`, display only: the lifecycle is already `recording`). A quick start goes straight to Recording without a flicker; the Mac panel and the keyboard each keep the same rule in one place too. The recording clock (`RecorderClock`) and the mic levels for the waveform (`RecorderLevels`, `AVAudioRecorder` metering read every `WaveformReadings.interval`, 20 times a second, while the app is on screen) are their own small observable objects, so while recording only the dock and the live row redraw, not the list. Cancel ends capture the same way Stop does, so the recording is saved finished and waiting to transcribe; while its Undo is offered (`discardedTake`) the row is hidden, and when Undo expires the recording is deleted. Undo continues exactly as Stop would, and a kill during the window leaves a recording that transcribes on relaunch rather than one that's lost.

### iPhone keyboard

`GroqDictateKeyboard` is a keyboard extension for short dictations inside other apps: one take at a time, inserted at the cursor with `textDocumentProxy` and also put on the clipboard. iOS gives keyboard extensions no microphone of their own (`AVAudioSession` refuses), but WebKit's `getUserMedia` runs in its own process and is allowed once the keyboard has Full Access, so `WebMicrophone` keeps a 1-point `WKWebView` in the keyboard's view (WebKit pauses pages outside a window), takes 16-bit PCM chunks from a `ScriptProcessor` at the page's sample rate, and resamples them with `AVAudioConverter` to 16 kHz mono, written as raw AAC (ADTS) at the upload bitrate. Each ADTS frame stands alone, so a take stays readable when iOS ends the keyboard before the file is closed, which happens when you leave mid-take and come back in another app; a FLAC take cut off that way couldn't be read. While recording, the take's readings and length are saved about once a second, so that's what a reopened keyboard finds. The take goes through the same `PartTranscription.run` (Groq, then cleanup) and `SpellingFixes` as a part in the app; `GroqClient` uploads it as AAC, as every surface does.

A free Apple team has no App Groups, so the keyboard can't see the app's files or `UserDefaults`. It reads the app's keychain group instead (`keychain-access-groups` lists `<team>.com.groqdictate.ios`, which is where the app's items already live, so nothing moved): the API key, and a copy of the spelling fixes that the app writes on launch and on save. Only the app writes these items.

The keyboard lives only while it's on screen: iOS ends its mic when it closes. Closing it mid-take ends the take and posts a notification from the keyboard ("Dictation stopped", using the app's notification permission); closing it while transcribing stops waiting. A take that wasn't inserted stays in the keyboard's own container, with its readings, length, the text before the cursor when it began, and whether Retry can help beside it (`take.json`). The next time the keyboard opens it transcribes that take at once ("Stopped when you left" when that's why), and inserts it if the text before the cursor is still what it was when the take began; otherwise it waits behind one Insert tap, already on the clipboard. The one exception is a take the keyboard was ended while transcribing: iOS ends a keyboard that uses more than its memory limit (77 MB on the XR), and trying that take again on every open could keep the keyboard from opening at all, so it waits for Retry instead (`transcribing` in `take.json`, saved while a transcription runs and cleared when it ends or the keyboard closes). The keyboard logs its peak memory after each transcription. A take Retry can't help shows its reason instead. Closing it while a cancelled take offers Undo deletes that take. Long recordings belong in the app, whose parts survive anything.

Cancel while recording stops the microphone; a take of 10 seconds or more shows Discarded with Undo for 5 seconds (`TakeTiming`, as in the app and on the Mac) and is deleted after, and a shorter one is deleted at once. Cancel while transcribing cancels the request and keeps the take for Retry. A take with no speech settles to Ready with nothing to retry; a failure offers Retry only when retrying can help (`GroqError.presentation`). After an insert, `KeyboardDictation` remembers exactly what went in (with its leading space), and Undo deletes that many characters only if the text before the cursor still ends with it; any key typed since turns Undo off. The live waveform comes from `WebMicrophone`, which hands each chunk of raw mic audio (about 85 ms) to the shared `WaveformReadings`, read on `LoudnessScale.webKitMic` (-70 to -30 dBFS, since WebKit gives it the raw mic with no gain control; the app's recorder and the Mac use `LoudnessScale.mic`, -50 to -10).

Visual identity is shared with macOS: the waveform icon, near-black base, orange accent, compact status language, and calm actionable errors. What the three surfaces must show alike lives in `GroqDictateCore`: the waveform (`WaveformReadings`: one reading every 50 ms, each the average loudness of its 50 ms, eased so a rise shows at once and a fall settles over 0.15 s, stamped with its time; `WaveformShape` places each bar by the time since its reading, so live bars glide on the frame clock drawn 0.2 s behind now, while the newest audio is still arriving, and a stopped take holds its last ~3 s still and swept while transcribing, dots when nothing was heard; each renderer snaps bars and their spacing to whole pixels so they stay crisp as they move), the loudness scales, `TakeTiming`, `StartingCue`, and the error lines (`GroqError.presentation`, `SharedStrings`). On the iPhone the dock and the keyboard draw the same `HairlineWaveform` and `EmberMark` from `EmberTheme.swift`, which both targets compile. Controls remain platform-native rather than reproducing the macOS floating panel literally.

## Runtime surfaces

GroqDictate is an accessory/menu bar app. The normal user-facing surfaces are:

- menu bar item;
- floating non-activating panel for recording, processing, notices, and errors;
- Settings window.

The panel should not steal typing focus from the app the user is dictating into.

## Focus model

The app maintains two separate focus concepts:

- `settingsReturnApp`: where to return after closing Settings.
- `dictationTargetApp`: where dictation output should go.

They are intentionally independent. Reopening Settings, closing Settings, or bringing the panel forward must not accidentally rewrite the dictation target.

During recording and processing, the dictation target follows the latest non-GroqDictate app the user activates. This matches user intent when they start recording in one app and switch to another before the transcript is ready.

## Clipboard-first insertion

Successful transcription writes to the clipboard before any paste attempt. This is intentional because:

- users may want to paste/reuse the transcript manually;
- clipboard history tools can capture it;
- clipboard fallback is reliable when auto-paste is blocked.

Current insertion is best-effort simulated Cmd+V after reactivating the target app. Do not require Accessibility to prove the focused element is editable before pasting; browser text fields often do not expose stable editable attributes even though normal Cmd+V works. If PostEvent permission prevents auto-paste, the transcript remains in clipboard and the user gets a notice.

Future direct insertion through Accessibility must stay additive:

1. write clipboard first;
2. try Cmd+V as the normal cross-app path;
3. use direct insertion only where it is clearly safer or more reliable;
4. fall back to clipboard-only notice.

Do not restore the previous clipboard by default.

## macOS audio pipeline

The app records 16 kHz mono 16-bit PCM WAV (`part-00.wav`, `part-01.wav`, …). Each finished part is encoded to 32 kbps AAC in an M4A (`part-00.m4a`, by the core's `UploadAudio`, the iPhone's format and about a quarter of FLAC's size), the WAV is deleted, and the M4A is what is checked for voice, kept and uploaded; if encoding fails, the WAV is kept and `GroqClient` encodes it at upload. Recordings under five minutes are one part sent on Stop. Recordings longer than five minutes roll seamlessly into a new WAV part file at each five-minute boundary without stopping the AudioQueue; each finished part is encoded and transcribed in the background (with the previous part's last ~200 characters as the Whisper `prompt` and Silero VAD cleanup) while recording continues, so on Stop only the final remainder is left to upload before the parts stitch and auto-paste. With Settings › Transcription on Gemini, each part goes to Gemini first, with the names in the spelling fixes as its vocabulary and Silero's count of voice in the part as its check, and to Groq when that fails (`docs/gemini.md`).

The input AudioQueue is briefly prepared during runtime bootstrap, then stopped while idle so macOS does not show a persistent microphone indicator. Recording start restarts the prepared queue and shows the fixed-height waveform panel immediately in a quiet starting state (a dotted line, with "Starting…" only after `StartingCue.grace`). The recorder notes when each buffer holding a non-zero sample arrives (`MicInput`), and the panel feeds that to the take's `MicCue` on every frame; it is the one rule for what the status line says about the mic, so there is no second push from the recorder. When nonzero input is observed, the status line switches to `Recording` + elapsed duration (counted from the first sound) and the waveform animates live (after `StartingCue`'s hold if "Starting…" had shown), its bars gliding through the recorder's `WaveformReadings` (each 128 ms buffer adds its 50 ms readings) as on the iPhone, making waveform movement and the red indicator the speak-now cue for wireless devices that wake slowly. A constant warm input stream was tested and was reliable, but intentionally rejected as the default because it keeps macOS's microphone indicator on while idle.

A working mic never sends exact digital zeros for long, so a take that has none but zeros, or whose buffers stop arriving, has no audio reaching the app (`docs/no-sound.md`). `MicCue` then shows "No sound from <mic>" (3 s at the start, 1.5 s mid-take), with the name read from CoreAudio for the device the queue really uses. The recorder deletes a part without sound at rollover or Stop instead of handing it over, and a Stop on a take that never had sound skips the drain, encode and upload. `audio_capture_quality` is logged for every take with `had_sound`, `longest_zero_gap_ms` and `parts_without_sound`; the coordinator logs `mic_live`, `no_sound_shown` and `sound_returned` with the workflow id.

Normal stop drains a small number of input buffers before finalizing the active part WAV, waits for any in-flight rollover encoding to finish, then stops idle input again. Cancel paths discard the active session promptly and stop idle input. Full input queue teardown is reserved for app shutdown or device reconfiguration.

Captured leading/trailing speech and interior pauses are preserved because dictation reliability is more important than shaving small uploads. Do not use local speech-boundary trimming; it can clip quiet first/last words. Temp files are cleaned on success, cancel, and non-retryable cleanup paths. Retryable transcription failures (and invalid/restricted key errors) preserve completed part transcripts and any failed part audio so Retry or a Settings key update only re-uploads the failed part(s) without re-recording or re-sending already-transcribed parts.

## Groq transcription request decisions

The app uses Groq's OpenAI-compatible transcription endpoint:

```text
POST https://api.groq.com/openai/v1/audio/transcriptions
```

Durable request choices:

- `response_format = verbose_json` because segment metadata helps diagnostics without changing the returned transcript.
- `temperature = 0` because Groq recommends the default `0` for STT and deterministic dictation is desirable.
- set `language = en` for the default English dictation path because Groq documents that providing the input language improves accuracy and latency.
- `whisper-large-v3` on every surface (`GroqClient.model`), with no model setting: on real dictations Turbo changed about one word in ten, mostly wrongly, and answered no faster, since the upload is most of the wait.
- upload 32 kbps AAC in an M4A from every surface: `GroqClient` rewraps an iPhone ADTS take without re-encoding, sends an M4A as it is, and encodes anything else with `UploadAudio`.
- clean the returned segments, never the audio: `PartTranscription.run` in `Packages/GroqDictateCore` (the one entry point for the Mac, the iPhone app and the keyboard) removes phantom phrases where Silero VAD hears no voice, re-sends the voiced ones together and applies their answers in order, then each surface applies the user's spelling fixes. The Mac offers "Copy Original Transcript" in the menu after a removal (`docs/transcript-cleanup.md`).

Avoid hidden defaults/overrides for product behavior. If a future setting matters to users, it should be visible and understandable.

## Error and retry posture

Errors should become concise, actionable UI states, worded once for all three surfaces (`GroqError.presentation`: one short line and its remedy, never Groq's own text). Diagnostics can keep sanitized technical details.

Important classes:

- auth/config: invalid key, restricted account;
- upload/input: too large, unprocessable audio; no speech is an outcome, not an error, and offers no Retry (Groq answers the same audio the same way);
- transient network/service: timeout, connection loss, rate limit, capacity, server errors;
- local system: microphone, permissions, clipboard, focus/paste automation.

Automatic retries should be bounded and cancellation-safe. Respect `Retry-After` for rate limits. After final failure, preserve the manual retry path for retryable transcription errors. Offline/DNS/connectivity failures should use compact retryable copy (`Check connection`) rather than falling through to a generic unexpected error.

## Diagnostics philosophy

Diagnostics exist to explain real support/debugging questions, not to collect noise.

They should help answer:

- Did the hotkey arrive, and in which state?
- Which app was the dictation target?
- Was the clipboard write successful?
- Why did paste auto-execute or fall back?
- Was audio silent, clipped, too long, or too large?
- What Groq status/request id/retry/rate-limit context was observed?
- Were Settings edits persisted cleanly, and did local key validation reject empty/malformed keys?

Privacy rules:

- never log raw API keys;
- never log raw transcript text;
- never log prompt or spelling-fix text;
- sanitize sensitive paths and backend messages before persistence.

The JSONL diagnostics journal lives at:

```text
~/Library/Application Support/GroqDictate/Diagnostics/diagnostics.jsonl
```

Debug logging can be enabled for local runs with:

```bash
make dev RESET=1 FORCE=1 DEBUG_PERSIST=1
```
