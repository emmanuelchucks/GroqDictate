# Verification

Automated tests should cover high-value behavior and edge cases. Manual checks should focus on platform behavior tests cannot reliably prove: macOS permissions/focus/hotkeys and iPhone microphone, background, interruption, recovery, and real Groq transcription.

## Test philosophy

Prefer tests that verify observable behavior a user, caller, or maintainer depends on:

- accepted/rejected Settings saves;
- transcription request shape that affects Groq behavior;
- user-visible error mapping;
- retry/cancel outcomes;
- clipboard/paste disposition decisions;
- diagnostics sanitization and high-value metadata.

Avoid tests that mostly lock in private helpers, internal state, view structure, mocks, or code coverage without protecting product behavior.

## Standard commands

Run signed local tests:

```bash
make test
```

Run full automation validation:

```bash
make validate
```

Build the iPhone target:

```bash
make ios-build
```

Install a locally signed Release app to `/Applications/GroqDictate.app` (verifying `DEVELOPMENT_TEAM` before replacing the bundle so TCC permissions stay intact):

```bash
make install
```

Run a fresh macOS debug app with persistent diagnostics:

```bash
make dev RESET=1 FORCE=1 DEBUG_PERSIST=1
```

Use `project.yml` as the Xcode project source of truth. Run `make generate` only when target/project structure changes.

## iPhone manual checks

Run these on the physical target before treating the iPhone app as reliable:

1. Record, stop, and share the original audio without configuring Groq.
2. Configure a valid key; record and confirm transcript, clipboard copy, and retained source audio.
3. Record with the screen locked and while using a non-audio app.
4. Exercise a dismissed alarm, rejected call, and accepted call; confirm every pre-interruption segment remains available and capture resumes or clearly asks for one tap.
5. Disable networking before stop, restore it, and retry pending transcription.
6. Record beyond one five-minute rollover in both foreground and locked/background states, including the phone auto-locking at the rollover; confirm no part is "Not recorded", the finished part uploads during recording, and ordered transcription completes without manual retry. Launching with `-part-seconds 30` shortens parts for these checks.
6a. After Stop with the app in the background, the timing log's `speechChecked` code is 0 or more, not -1.
7. Terminate and relaunch during a recording; confirm finalized data is recovered and no existing session disappears.
8. Stop after returning from a locked/background recording and confirm no paused or Resume state appears during finalization.
9. Save spelling fixes and confirm the transcript, list row, clipboard and notification show the fixed names; confirm "Copy original" appears only on a recording where a phantom phrase was removed.
9a. Cancel while recording: a take under 10 seconds goes straight back to Ready with no row; a longer one shows Discarded with Undo, its row hidden, and is gone 5 seconds later; a longer one with Undo transcribes and copies as Stop would.
10. Keyboard: in another app's text field, dictate with the GroqDictate keyboard and confirm the text is inserted at the cursor (with a space after an existing word) and on the clipboard; close the keyboard mid-take and confirm it reopens with the take's waveform, length and Retry, which inserts the take; Cancel on a take under 10 seconds goes straight back to Ready, and on a longer one shows Discarded with Undo, which inserts it, or is gone 5 seconds later; Undo right after an insert removes exactly what went in; a silent take shows "No speech detected" with no Retry.
10b. A long keyboard take: `scripts/verify/keyboard-long-take.sh <take.aac>` (on the Mac, holding the XR) puts a real take, repeated to 10 minutes, in the keyboard's container and checks it goes in by itself with no new keyboard process (iOS ended the keyboard at its 77 MB limit on a 5.6-minute take while the voice check decoded audio whole), then that a take saved mid-transcription waits for Retry and goes in on Retry. It writes into Settings' search field, clears it, puts the clipboard back, and refuses while the keyboard holds an unsent take.
11. Human-review the compact UI, waveform branding, copy tone, and recording-state clarity. A simulator has no microphone: a Debug build launched with `-qa-recorder ready|starting|recording|paused|resuming|transcribing|copied|nospeech|failed|discarded` shows that recorder state for screenshots.
12. On the iPhone, the Mac and in the keyboard: a quick start goes from Ready straight to Recording with no "Starting…" frame, Transcribing holds the take's own bars (not a fixed shape) under the passing light, and the bars glide with speech, evenly spaced and crisp, at the same pace on all three; one bar never hops a whole place at a time.

## macOS manual checks

Run these against a Debug or release-candidate build when the touched area warrants it.

### Core dictation path

1. Launch with a saved valid Groq API key.
2. Confirm the app starts in the menu bar without opening Settings.
3. Focus an editable field in another app.
4. Press Right `⌘` to start recording.
5. Press Right `⌘` again to stop.
6. Confirm the transcript auto-pastes when permissions allow it.
7. Confirm the transcript remains in the clipboard / clipboard history after auto-paste.
8. Press `Esc` while recording and while processing; confirm the panel dismisses and late work is ignored.
9. Record speech, stop, and confirm Transcribing shows the take's own bars, the same shape Recording ended on; a quick mic goes straight to Recording without "Starting…" (`audio_recording_first_live_buffer` in `diagnostics.jsonl` gives the start time).
10. Record a few seconds of silence and confirm "No speech detected" shows with no Retry, then clears.
10a. A mic that sends no sound: `scripts/verify/no-sound.sh` (on the Mac) drops the A02's packets at the firewall for a few seconds at a time, so Desk Mic sends exact zeros as on 10 Dec, and checks the notice at the start, Recording when sound arrives, the notice and gap mid-take, and a silent Stop that uploads nothing and stays until Esc. It takes his mic for about a minute and refuses while he's busy.
11. In `diagnostics.jsonl`, `audio_preprocess` shows `output_format=m4a` for each part.

### How it looks

Judge Mac UI on the pixels the Mac it lives on really draws: a 1920×1080 monitor at standard resolution (1x), in dark and light. A 2x offscreen render hides things a real window shows, such as a scrollbar track that appears when a mouse is attached.

- Settings: a Debug build run as `GroqDictate --qa-window [light] [permission] [testing] [groq] [nokey]` holds the window with sample values (Gemini with both keys saved unless `groq` or `nokey`) behind every other window for 45 seconds without activating; capture it by window id (`cua-driver get_window_state`), which returns the real on-screen pixels. Compare it with System Settings captured the same way.
- Panel: `GroqDictate --qa-render <dir> 1x` draws each panel state at 1x and puts nothing on screen. Without `1x` it renders panel, Settings and menus at 2x and briefly shows windows.
- Panel alignment: `swift scripts/verify/panel-alignment.swift <dir>` measures those renders' pixels and fails if a symbol, a baseline or a centre line is off by more than half a pixel. A ⚠ placed by eye sat 2 px low beside its text, and the renders had been looked at; it takes measuring.
- Panel motion: `GroqDictate --qa-motion <dir> <pcm>` draws the live waveform 60 times a second into numbered PNGs, fed 128 ms buffers of a 16 kHz mono 16-bit recording on the recorder's schedule (`ffmpeg -i take.m4a -ac 1 -ar 16000 -f s16le take.raw` makes one). Watch them as a 60 fps video before shipping any change to how the waveform moves; still frames don't show stepping or shimmer.
- The build you look at must carry the same SDK stamp as the installed app (`otool -l <binary> | grep -A4 LC_BUILD_VERSION`, `sdk 27.2` today). macOS draws an app stamped with an SDK older than 26 in the previous style (outlined, small-radius form sections), so a wrongly stamped check build shows a window he will never see. `xcodebuild` stamps Xcode's SDK for Debug and Release alike; a SwiftPM build stamps the deployment target instead.

### Settings

1. Open Settings from the menu bar.
2. Confirm the API key field is focused immediately when no key is saved (and unfocused when a key is already configured).
3. Change the microphone; save; reopen Settings; confirm it persists.
3a. Opening Settings leaves the menu bar's mic-in-use light off; Test turns it on and moves the level bar, Stop or closing the window turns it off. On the Mac, after installing: `bash scripts/verify/settings-mic.sh` checks this through CoreAudio's per-process input state (what the light follows), from a Ghostty window for about 10 seconds, with the same refusals as the Right ⌘ check below.
4. Close Settings with the window close button after unsaved edits; confirm previous values remain unchanged.
5. Verify local key validation on Save (no network round trip):
   - empty key is blocked;
   - non-`gsk_` key is blocked;
   - a valid-format `gsk_` key saves immediately; if Groq later rejects it during transcription, the captured WAV stays intact and auto-retries when Settings saves a corrected key.

### Permission and degraded-mode paths

1. Deny **Input Monitoring** and relaunch.
2. Confirm startup diagnostics report degraded hotkey mode rather than app failure.
3. Verify Right `⌘` / `Esc` are best-effort: they may still work in normal apps, may still reach the focused app, and may fail in Secure Input or protected contexts.
4. Deny **Accessibility** and attempt a transcription into a text field.
5. Confirm GroqDictate avoids auto-paste, keeps the transcript in the clipboard, and does not imply paste succeeded.
6. Allow Accessibility but deny **PostEvent** when prompted.
7. Confirm GroqDictate keeps the transcript in the clipboard and shows the auto-paste-denied notice.

### Right ⌘ during a Call Assist call

On the Mac, after installing: `bash scripts/verify/call-assist-right-command.sh`. It posts real Right `⌘` and `Esc` events with and without a test `call-active.pid` and checks that the key reaches other apps only during a call, and that a press outside a call starts dictation (then cancelled). macOS drops events posted from an SSH session, so it runs itself in a Ghostty window for about 10 seconds. It refuses (exit 2) while GroqDictate isn't idle, the keyboard or mouse was used in the last 30 seconds, or a real call is live; loop it until it runs.

### Protected-context sanity

1. Put focus in a password field or another Secure Input context.
2. If degraded hotkey mode is active, confirm missing hotkey detection is treated as expected OS behavior.
3. Return to a normal editable app and confirm hotkeys recover there without relaunching.

### Diagnostics smoke check

After a debug run with `DEBUG_PERSIST=1`, inspect:

```text
~/Library/Application Support/GroqDictate/Diagnostics/diagnostics.jsonl
```

Confirm logs include useful context for the exercised path without exposing API keys, transcript text, prompt text, or sensitive paths.

### Release smoke checklist

1. Run `make validate`.
2. Re-run the core dictation path on the candidate build.
3. Re-run at least one denied permission path and one degraded hotkey path.
4. Confirm menu copy, notices, README, and docs match observed behavior.
