# No sound from the mic (Mac)

Status: built 11 Dec. Reviewed once before building (Gemini 4 Neon); its findings are folded in below.

## The problem

On 10 Dec the Mac's default input (Desk Mic (A02)) delivered only exact zeros for an hour after a rebuild of the bridge that feeds it. The panel showed "Starting…" for the whole of each take, with no end and no reason: he spoke 19 s and 37 s into it, cancelled, changed the mic in Settings and relaunched the app before anything pointed at the mic. "Starting…" means "the mic is waking up", and nothing ever says "the mic is dead".

What the record shows (556 Mac takes since 3 Nov in `diagnostics.jsonl`; 685 saved captures in `AudioCaptures`, scanned for exact-zero runs):

| | takes | exact zeros |
|---|---|---|
| Working takes | 550 | at the start: 0 ms median, 1.1 s at p99, 2.4 s at most (Bluetooth waking, 3 Nov); inside a take: 0.03 s at most |
| All-zero takes | 6 (5 Dec, 10 Dec ×5) | the whole take, 2.9–37 s; every one on the A02 path |
| Sound arrived late | 2 | 6.9 s (3 Nov) and 16.9 s (4 Dec, then 70 s of speech transcribed fine) |
| Dropped mid-take | 4 (3, 8, 10 Dec) | 0.6, 2.1, 3.0 and 20.8 s inside takes, since the A02 mic arrived |

A working mic never produces exact digital zeros for long: its noise floor is never zero. A long run of exact zeros means no audio is reaching the app. This doesn't depend on loudness, so it's no loudness threshold, and quiet rooms or quiet voices can't trip it.

## What he sees

The status line already says when the mic isn't live yet. It now also says when there's no sound at all, and which mic is meant, in the same slot. Nothing else in the panel moves.

| Moment | Status line | Timer | Waveform |
|---|---|---|---|
| Start, no sound yet, under 0.3 s | (empty, as today) | 0:00 grey | dotted |
| Start, no sound yet, 0.3–3 s | Starting… (as today) | 0:00 grey | dotted |
| Start, still no sound at 3 s | ⚠ No sound from Desk Mic (A02) | 0:00 grey | dotted |
| Sound arrives at the start | Recording at once (Starting's 0.5 s minimum still applies) | runs from the first sound | live |
| Mid-take, 1.5 s with no sound | ⚠ No sound from Desk Mic (A02) | keeps running; part ticks stay | flattens to the baseline |
| Sound returns mid-take | Recording, once the notice has shown for 2 s | runs | live |

- The ⚠ is the amber symbol the panel uses for attention (`EmberHUDPalette.need`). The words are in full ink, not the status line's usual grey, and never amber, as the palette rule requires.
- The take keeps recording through it. The mic may come back (4 Dec: 17 s late, then a good take). He can also switch the input in Control Centre: a queue on System Default usually follows the switch (3 of 4 runs, STATE.md), and the notice clears when sound arrives.
- **The mic named** is the one the take is really using: the picked device if picking it succeeded, otherwise the current default input. The name is read again every second while the notice shows, so after a switch it names the new mic if that one is silent too. With no readable name it says "No sound from the mic".
- The notice holds for 2 s mid-take: a short dropout should still be seen, because those words are gone and he should say them again. At the start there's no such hold: once sound arrives he should see Recording, since that's his cue to speak.

### Stop and Esc

- **Stop (Right ⌘) on a take that never had sound:** it stops at once, with no "Transcribing" in between, no wait for the last buffers and no encode. Nothing is uploaded, since Whisper invents text on silence. The panel shows "⚠ No sound from Desk Mic (A02)" with nothing to retry and stays until Esc, or until Right ⌘ starts a new take, as errors do. "No speech detected" vanishes after 1.2 s, but here the mic's name is the point and he must have time to read it. It's checked before the API key, so a missing key can't hide it.
- **A part with no sound is never uploaded:** a five-minute part that rolls over silent, or a silent final part after parts with speech. The parts with speech are transcribed and pasted as usual. That way a mic that dies at minute 5:01 keeps the first five minutes, and Whisper gets no silence with a prompt that invites it to echo the earlier text.
- **Esc on a take that never had sound** drops it at once, whatever its length. There's nothing to Undo. Today a 19 s silent take offered Undo.
- A take with a dropout inside a part that also has speech is transcribed as normal. The notice during the take is what tells him to repeat himself.

## Shape

One fact, one rule, one renderer. Every time stamp is on `ProcessInfo.systemUptime`, the clock the waveform readings already use.

- **The fact: `AudioRecorder`.** One per-buffer pass over the samples already finds non-zero samples. It now also does the zero-run tracking that `observeWrittenPCM` does in a second pass today, so that second pass goes. Two things come out of it:
  - `MicInput` (`firstSoundAt`, `lastSoundAt`: when the first and newest buffers holding a non-zero sample arrived). It's kept under `levelLock` with `liveReadings` and reset in `start()` and `cleanup()`. A buffer from a finished take can't stamp the next one, because writes check the session.
  - Whether the part being written has had sound. A part without any is deleted at rollover or Stop rather than handed over, so the coordinator never sees a silent part, and a take had sound exactly when `MicInput.firstSoundAt` is set.

  Since the times only move forward when sound arrives, buffers that stop arriving altogether look the same as buffers of zeros, and that needs no timer of its own.
- **The rule: `GroqDictateCore`, `MicCue`.** A small value made per take from its start time, fed `(now, MicInput)` each frame. It returns `.starting(captionShown:)`, `.live`, or `.noSound(.start | .mid)`, and reports each change with the exact silent gap when sound returns. It reads `StartingCue.grace` and `StartingCue.minimumShown` rather than copying them; the phone keeps using `StartingCue` as it does now. Its own values are 3 s at the start, 1.5 s mid-take and the 2 s mid-take hold. It has no clock of its own, so tests drive it with plain numbers. The wording is `SharedStrings.noSound(from: String?)`, which treats a missing or blank name as "the mic".
- **The renderer: `WaveformView`.**
  - The panel gets one recording display state that carries the cue, replacing the separate `.startingMic` and `.recording`, and one entry point, `setRecording(levelSource:)`.
  - It asks `MicCue` on the display-link tick it already runs, and asks the recorder for the mic's name while the notice shows.
  - It passes each cue change to the coordinator through a callback, so the coordinator logs it with the workflow's id. The view doesn't log on its own.
- **What goes:** Starting→Recording is pushed today. The recorder's ready handler calls the coordinator, which calls `ui.showRecording`, which calls `setRecording`, and the panel keeps its own `startingSince`, `startingLabelShownAt` and `recordingShowsAt` for the hold. Left in place, that push would be a second writer beside the pulled rule, so all of it goes: `setRecordingReadyHandler`, `UI.showStartingMic`/`setStartingMic`, and the three timestamps. The coordinator's `recordingStartedAt` (reset at first sound, used for the Undo threshold) reads the recorder's `firstSoundAt` instead. The simulated recordings that tests use set their own start and `hadSound` (true unless a test says otherwise).
- **Device name: `AudioRecorder.inputName()`** reads CoreAudio directly. With a picked device it translates the UID; with System Default it reads the default input. It doesn't use `availableInputDevices()`, which leaves hidden devices out. `preparedDeviceUID` is set only once `setInputDevice` succeeds. Today it's set before, so a failed pick that quietly fell back to the default would be named wrongly.
- **Waveform (core `WaveformShape`):** live bars pad from the newest reading up to now with baseline bars. Without that, buffers that stop arriving make every bar scroll off and leave a blank panel. A held take that heard nothing draws the dotted line at any time. This reaches the phone's waveform too, harmlessly: it only fills a case that draws nothing today.
- `DictationState` gains no case. `.recording` stays one state, and the panel's mic cue is derived from it, as Starting is today.

## Diagnostics

- `audio_capture_quality` is logged for every take, including one where no buffer arrived (today it's skipped when no samples were written). It adds `had_sound`, `parts_without_sound`, and `longest_zero_gap_ms`: the longest run of exact zeros after the first sound, counting one still running at Stop. Leading zeros keep their own `leading_exact_zero_ms`, so a Bluetooth wake isn't counted as a dropout.
- The coordinator logs `mic_live elapsed_ms`, `no_sound_shown phase=start|mid device=<name>`, `sound_returned gap_ms` and the outcome `no_sound`, all with the workflow's metadata. `mic_live` replaces `recording_input_ready`, which went with the ready handler.
- The recorder logs `audio_part_without_sound_skipped part_index` for each part it drops.
- The next dead mic is then one `grep` away, and `audio_recording_first_live_buffer` beside it says whether buffers were arriving at all.

## Not doing

- **Stopping the take at the deadline:** the 4 Dec take came back after 17 s and transcribed 70 s of speech.
- **Restarting the AudioQueue to recover:** every episode on record started upstream, at the A02 link (bridge stats agree where checked), so a restart would not have helped. The proven queue (charter: slimming needs Bluetooth verification) shouldn't gain a recovery path without a case it fixes. If buffers ever stop arriving, the diagnostics will show it.
- **A loudness threshold or the queue's level meter:** quiet is legitimate. `kAudioQueueProperty_CurrentLevelMeterDB` can't tell exact zero from very quiet, and the sample scan already runs.
- **Knowing about the A02 bridge in the app:** the rule holds for any mic, and the bridge has its own log.
- **The menu bar icon:** it doesn't change. His eyes are on the panel when he dictates.
- **iPhone app and keyboard:** no zero-input episode is known there. `MicCue` and the wording sit in the core, so wiring them in later is small.

## Checks

- **`MicCue` unit tests, from the real cases:**
  - a 2.4 s Bluetooth wake never shows the notice;
  - 16.9 s late shows it at 3 s, then goes live at once at 16.9 s;
  - an all-zero 37 s take shows it from 3 s to Stop;
  - a 2.1 s mid-take gap shows it at +1.5 s, holds 2 s and reports a 2.1 s gap;
  - a second dropout during the hold works;
  - a 0.6 s gap shows nothing;
  - a stalled buffer stream shows it.

  The Starting rule it takes over keeps its own tests: live before 0.3 s never shows Starting; live at 0.35 s holds Starting until 0.8 s. Also `noSound(from:)` with nil, "" and whitespace.
- **Recorder diagnostics, as plain tests on the per-buffer pass:** `hadSound` per part and per take, zero runs across buffer boundaries, leading vs. inside vs. trailing zeros, and a take with no buffers.
- **Coordinator tests:**
  - Stop on a silent take never shows Transcribing, never calls `transcribe`, ends `no_sound` even with no API key, and cleans up its files.
  - A voiced part 0 and a silent final part paste part 0 and never upload part 1.
  - A silent take past a rollover uploads nothing, and Esc offers no Undo.
  - The existing Undo, Retry and multi-part tests pass unchanged.
- **Replay before enabling:** run `MicCue` over the zero-run structure of every saved capture and the journal's 556 takes. No working take shows the notice. Ten do during the take: five all-zero takes over 3 s, the two late starts, and the 2.1, 3.0 and 20.8 s dropouts. The 2.9 s all-zero take ends in the Stop outcome instead, and the 0.6 s gap shows nothing.
- **On the Mac, `scripts/verify/no-sound.sh`.** It refuses to run unless Desk Mic (A02) is the active input, GroqDictate is idle, no Call Assist call is live and the keyboard has been idle. It silences Desk Mic as on 10 Dec: a rule in its own pf anchor (`com.apple/900.groqdictate-verify`) drops the A02's packets both ways, so the bridge keeps running and writes exact zeros. Stopping the bridge instead doesn't reproduce it: the next take opens with a moment of stale audio. An `EXIT` trap always removes the rule. Then:
  1. Silence the mic, start a take from Ghostty, and assert `no_sound_shown phase=start device=Desk Mic (A02)` by 3.6 s.
  2. Restore the mic. Assert `mic_live`.
  3. Silence it for about 1.5 s mid-take. Assert `phase=mid`, then `sound_returned` with its gap, then Esc offers Undo.
  4. Run a silent take stopped with Right ⌘. Assert `no_sound`, `had_sound=false`, no Groq request, the notice still there 1.5 s later, and Esc dismissing it.

  Finally it checks the rule is gone and the A02's packets arrive again. It passed all 14 checks on 11 Dec against the installed `837573f`.
- **Known edge, seen while building the check:** the bridge fades its last audio out for a moment after packets stop, and the first buffer after the mic restarts can carry a few samples left over from the take before. A take started within seconds of the mic dying can therefore count as "had sound". It then shows the mid-take notice at 1.5 s, and Stop transcribes the silence ("No speech detected") instead of ending `no_sound`. The check runs and cancels one short take first to clear this. After the first take on a dead mic, takes are exact zeros, as all of 10 Dec's were.
- **How it looks:** `--qa-render <dir> 1x` gains the start notice, the mid-take notice with part ticks, the Stop outcome, and a long device name, to see where it cuts off. It's built with the installed app's SDK stamp and judged on 1x pixels, including the ⚠'s alignment with the text.
- **Then** a signed `make install`, and his own takes.
