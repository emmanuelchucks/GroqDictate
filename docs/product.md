# Product Direction

GroqDictate is a focused dictation product for macOS and iPhone. The macOS app should feel like a single global shortcut; the iPhone app should feel like a trustworthy recorder whose audio cannot disappear because transcription failed.

## iPhone workflow

1. Start and stop recording from the in-app control.
2. Persist ordered audio segments throughout long recordings.
3. Finalize the current segment when calls, alarms, or route changes interrupt capture.
4. Transcribe each completed segment with bounded automatic retries.
5. Keep retryable uploads pending, distinguish segments that were never recorded, and keep every existing audio file available to share.
6. Remove phantom phrases Whisper writes over silence, keep Groq's original text beside the cleaned text, and assemble successful segments into one transcript with the user's spelling fixes applied.
7. Automatically copy a fully completed transcript to the system clipboard while keeping manual copy available.

Decided (Dec 2026):

- While paused, the big button stays Stop (it means the same thing in every state) and Resume is the amber-filled capsule button.
- Each finished five-minute part is transcribed while recording continues on both iPhone and macOS, so long recordings have most of their text ready at Stop. On macOS, a subtle tick beside the timer shows when parts finish transcribing in the background.
- A part cut off by the app being killed mid-recording must stay recoverable.
- Audio retention ("Keep audio": 14 days default, 30 days, or forever): compressed audio for completed recordings is pruned automatically after the retention window while transcripts stay forever. Unfinished or failed recordings keep their audio until resolved. On the Mac, which has no list of recordings, a take is resolved once it is transcribed or discarded; one that failed and was dismissed, or was cut off by a quit, keeps its copy in `Diagnostics/AudioCaptures`.
- Ember on system parts, two signal colours only: vermilion (`#F44C00` / `#E24400`) while the mic is open (and on the iPhone idle button hairlines), amber (`#FFB224` / `#E08E00`) only as a symbol, paused-button border, or Resume fill when attention is needed (never colouring text), and system ink/labels for everything else (no blue or green). System San Francisco typeface throughout.
- The iPhone recorder sits at the bottom of the screen, under the thumb, with the list above it. It reads like the keyboard and the Mac panel, with no card: on the page's left margin the timer, the hairline waveform and a status line, and the keyboard's record disc under the right thumb. Nothing moves or changes height between states: every line is always laid out (the timer shows 0:00 at rest), and Resume or Retry take one fixed slot at the end of the status line, beside the state or failure reason they answer. The waveform is vermilion live while recording; once the take stops it holds the take's own last few seconds of readings, grey with a light passing over it while transcribing and still after, and a take that heard nothing is a dotted line. Record shows "Starting…" only when the mic is slow to open: a mic live within 0.3 seconds goes straight to Recording, and once Starting shows it stays half a second, so it never flickers. While recording, that slot holds Cancel, which works like Esc on the Mac: a take of 10 seconds or more (or with finished parts) shows Discarded with Undo for 5 seconds, and Undo keeps it as Stop would; a shorter one is dropped at once. It follows the recording just stopped until it's copied (2 seconds later it settles to Ready), has no speech (a calm "No speech detected" with nothing to retry: Groq answers the same audio the same way) or fails (it stays, with Retry); starting a new one takes it over. The list leads with each recording's transcript.
- The iPhone's faster entry is a keyboard: switch to it with the globe key, tap to record, tap to stop, and the text goes in at the cursor without leaving the app (it needs Full Access for the microphone and network). The app stays the place for long or important recordings. It adds to Apple's keyboard rather than replacing it, so swipe typing stays one globe tap away.
- The keyboard is the app's recorder dock over one bar of keys: a card with the timer, hairline waveform and status beside the record disc, and below it delete, space and return. Cancel, Undo and Retry take the one slot at the end of the status line, as in the dock: Cancel on a take of 10 seconds or more shows Discarded with Undo for 5 seconds (a shorter one is dropped at once), Undo also takes back the last insert, and Inserted or No speech shows for 2 seconds. A failed take keeps its waveform and length beside the reason. The keyboard can only record while it's open: leaving it mid-take stops the take and a notification says so, and reopening it finishes the saved take by itself ("Stopped when you left"), inserting it straight away when you're back where you started and behind one Insert tap when you're somewhere else. A take whose upload failed is tried again each time the keyboard opens. Delete sits at the far left, away from return, so a slip off delete can't hit return. Every key keeps its place in every state, and delete, space and return work in every state too, also while a take records or transcribes; the transcript goes in wherever the cursor is when it's ready.
- Screens use the system's own containers and margins: a recording's transcript is plain text on the page, not a card, and the Mac Settings window is the system's grouped form, the same as System Settings and Call Assist's Settings: one level of grouping, nothing hand-drawn round sections or controls.
- On macOS, `Esc` stops immediately; for takes of 10 seconds or more (or with rolled parts), audio is held for 5 seconds with `Discarded M:SS` / `Right ⌘ to undo` before permanent deletion. The panel's waveform, Starting rule and wording are the iPhone's: Transcribing holds the take's own bars under the passing light, Copied shows for 1.2 seconds (the panel sits over the app being typed into), and a take with no speech shows "No speech detected" with nothing to retry. When the mic sends only silence (exact zeros, which no working mic does), the status line says "No sound from" and names the mic, with the amber symbol: 3 seconds after the start (Starting… until then), or after 1.5 seconds without sound mid-take, held at least 2 seconds so a short dropout is still seen. The take keeps recording and goes back to Recording when sound arrives. A part with no sound is never uploaded; Stop on a take that never had sound uploads nothing and leaves the notice until `Esc` or a new take, and `Esc` drops such a take without Undo. While Call Assist has a live call, `Right ⌘` is its push-to-talk: GroqDictate lets the key through and neither starts nor stops dictation with it.

The iPhone app shares the macOS waveform icon, Ember two-signal palette, and the same short error lines (one shared table, never Groq's own text) while staying native to iOS system controls and light/dark appearance.

## macOS core workflow

1. Press **Right ⌘** to start recording.
2. Speak.
3. Press **Right ⌘** again to stop.
4. Transcribe with Groq Whisper, or Gemini when Settings › Transcription says so (`docs/gemini.md`).
5. Put the transcript where the user was working.
6. Leave the transcript in the clipboard for reuse and clipboard history.

The product should stay boring, fast, reliable, and easy to reason about.

## Product principles

- **One primary path**: one shortcut, one dictation flow, one small Settings surface.
- **Reliability over features**: improvements should make the core path more predictable, not turn the app into a dictation suite.
- **Clipboard persistence is intentional**: after successful transcription, the transcript should remain in the clipboard even if auto-paste or a future direct insertion path succeeds.
- **No clipboard restoration by default**: restoring the previous clipboard would break reuse and clipboard-history workflows.
- **User context wins**: if the user changes apps while recording/processing, the transcript should target the latest user context.
- **Compact copy is part of the character**: user-facing strings should be short, calm, and direct unless extra words are clearly needed for safety or setup.
- **Actionable errors**: UI copy should be friendly and brief; raw backend details belong in diagnostics.
- **macOS limits are real**: Secure Input and permissions can block hotkeys or automation. The app should degrade clearly rather than pretend those limits do not exist.

## Focus and paste behavior

GroqDictate tracks dictation target separately from Settings focus. Settings should not corrupt where dictation paste goes.

Paste behavior is clipboard-first:

1. Write the transcript to the clipboard.
2. Try the best allowed insertion path.
3. If insertion is unavailable, leave the transcript in clipboard and tell the user.

Future insertion methods, such as Accessibility/direct insertion, must be additive. They must not replace clipboard persistence.

## Scope boundaries

In scope:

- Menu bar dictation.
- Right Command start/stop.
- Esc cancel/dismiss where macOS allows it.
- Groq cloud speech-to-text.
- A compact Settings window for API key, microphone, audio retention and spelling fixes. Opening it doesn't use the mic: its level bar moves only after Test, until Stop or the window closes or loses focus, so the mic-in-use light means a dictation or a test. Input volume belongs to macOS (Sound › Input), not the app.
- Diagnostics that help explain real failures without exposing secrets or transcript text.

Out of scope unless explicitly reprioritized:

- Always-on meeting transcription.
- Local/offline speech models.
- Broad multi-provider configuration.
- Model or language choice in Settings.
- Automatic previous-clipboard restoration.
- Complex multi-window app surfaces.

## Groq STT product choices

- Use Groq cloud STT as the primary transcription path.
- Use `whisper-large-v3` everywhere, with no model setting: on his own recordings Turbo changed about one word in ten, mostly wrongly, and answered no faster, since the upload is most of the wait.
- Upload 32 kbps AAC (M4A) from every surface: about a quarter of FLAC's size, with text on real dictations that matched lossless as often as not.
- Do not keep the Distil Whisper option in the normal app.
- Send `language = en` by default for better English dictation accuracy and latency.
- Keep `temperature = 0`; Groq recommends the default `0` for transcription/translation, and predictable dictation is the desired behavior.
- Names are corrected after transcription with the user's visible "Spelling fixes" list, not with Whisper's prompt: a vocabulary prompt made Whisper drop or invent clauses. The iPhone's only prompt is the end of the previous five-minute part.
- Phantom phrases are removed from the text, never by cutting audio, and only where the built-in sound classifier hears no voice (`docs/transcript-cleanup.md`).
