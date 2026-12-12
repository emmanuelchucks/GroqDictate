# Gemini transcription

The Mac, the iPhone app and its keyboard can send each part to Google's Gemini Transcribe instead of Groq Whisper. It writes names and work words right far more often on Emmanuel's dictations and was as fast at Stop. Groq stays as the fallback.

## What was measured (11 Dec 2026, 166 of his Mac takes, 174 min)

Bench and results live in the project home (`bench/gemini/RESULTS.md`), outside the repo, since the audio is his.

- **Names.** Reading all 126 differences that involve a name or work word on 108 takes run through both: Gemini right about 50 times (client and product names, file names like `charter.md`, people's names, app names), Groq about 4.
- **Dropped words.** Counting only stretches of four or more words a third hearing also heard: Groq dropped 121 words in 16 takes (mostly repeats it smoothed over, but also a lost ending), Gemini about 55 real words in 3 takes.
- **Words nobody said.** Gemini never wrote a stock phrase ("Thank you.") on 166 takes. It wrote a sentence over near-silence twice (once with no voice under it at all).
- **Stop to text, from the Mac.** Last part, Groq with cleanup median 1.58 s (p90 3.80 s), Gemini 1.45 s (p90 2.85 s).
- **Vocabulary.** Every name sent as vocabulary moves the rest of the text a little (adding three names misspelled another name 3 times), so the list holds names an engine actually misses and the spelling fixes still run after.
- **Live streaming** (`gemini-transcribe-live-1`) matched the words when cut into 40–70 s stretches, but in 4 of 25 long takes the last stretch never completed, and Google closes a session after 60 s without audio. Not used.

## Shape

- **Setting.** Settings › Transcription: Groq Whisper (default) or Gemini. Choosing Gemini shows a Gemini API key field. The Groq key stays required, since Groq is the fallback. On the Mac: `transcription-engine` in `UserDefaults` and `gemini-api-key` in the Keychain beside `groq-api-key` (service `com.groqdictate`, `WhenUnlocked`). On the iPhone both live in the Keychain beside `groq-api-key` (service `com.groqdictate.ios`, `AfterFirstUnlockThisDeviceOnly`), the one store the keyboard can read without App Groups; the app writes them, the keyboard only reads.
- **When.** The same moments and order as Groq today: each 5-minute part as it rolls, the last at Stop, one at a time, so a part that falls back to Groq still gets the previous part's text as its prompt.
- **Request.** `GeminiClient` in `GroqDictateCore`: `POST https://generativelanguage.googleapis.com/v1beta/interactions` with header `x-goog-api-key`, body `{"model": "gemini-transcribe-1", "store": false, "input": [{"type": "audio", "data": <base64 M4A>, "mime_type": "audio/m4a"}], "generation_config": {"transcription_config": {"language_codes": ["en"], "custom_vocabulary": [names]}}}`. Text is the `text` of every content item in `steps`, joined. `store: false` keeps the request and answer off Google's interaction history. An answer whose `status` is `failed`, or without `steps`, is a failure. One attempt, on a fresh ephemeral session: on the Mac 20 s without data or 45 s in all ends it; on the iPhone 45 s either way, as for Groq there. The upload is the same 32 kbps AAC M4A Groq gets (`UploadAudio.prepared`), its MIME type from the prepared file.
- **Vocabulary.** The names in his spelling fixes: the name before the colon in each `Right: wrong, wrong` line, and a line with a name alone (`Mac`), which adds a name without a wrong form (for names whose mishearings are real words). Spelling fixes are applied at paste for both engines, unchanged.
- **Voice check instead of phantom cleanup.** Gemini has no segments, so the phantom-phrase cleanup (`docs/transcript-cleanup.md`) can't run on its answer. Instead Silero counts the seconds of voice in the whole part (`SpeechCheck.voicedSeconds(in:)`, the app's own 256 ms Core ML windows), started alongside the request so it adds no wait, and stopped if the take is cancelled. Words are counted as the cleanup counts them (punctuation alone is none). The part goes to Groq instead (the full Groq path, prompt and cleanup included) when Gemini's text has:
  - any words over no voice at all, or more than 6 words per second of voice plus 2 (text over silence), or
  - fewer than 0.5 words per second of voice with 1 s of voice or more (speech Gemini skipped).

  Replayed with the app's own `SpeechCheck` on the Mac over the 179 bench parts and all five Gemini runs (895 answers), this sends two to Groq: a sentence written over no voice, and an empty answer. His real parts ran 0.8 to 4.2 words per second of voice, so neither line comes near them. The 256 ms windows count more voice than the bench's 32 ms ones (median 1.2 times, up to 4), so the other invented sentence (over a near-silent part) has 1.28 s of voice under it, as many words a second as his fastest replies, and stays; a rule tight enough to catch it would sit within a word of his real speech. Groq wrote the same words in another take, so it may have been said in the room.
  If Silero can't read the audio, Gemini's text stands.
- **Failure.** Any Gemini failure (network, timeout, 4xx, 5xx, unreadable answer) sends that part to Groq. Cancellation (Esc, Discard) is not a failure: it ends the part with no Groq request. Errors the user sees are Groq's, as now. A broken Gemini key therefore degrades to Groq silently; each fallback is logged with its reason.
- **Owner.** `PartTranscription.run` stays the one entry point. It takes an optional Gemini transcriber: with one, Gemini first, then the voice check, then Groq when needed; without, Groq as today. The Mac's coordinator, the iPhone app's part loop and the keyboard pass it when the setting is Gemini and a Gemini key is saved (`SharedKeychain.gemini(fixes:)` on the iPhone).
- **Records.** `rawText` equals the text for a Gemini part (nothing removed). Diagnostics log the engine per part and a `gemini_part` metric: elapsed time, words, voiced seconds, outcome (`kept`, `too_dense`, `too_sparse`, `failed:<code>`). The iPhone app writes the same as a `gemini` event in `timing.jsonl` (`code` = words, `audioSeconds` = voice, `outcome`); the keyboard logs the outcome and time to the device log (`com.groqdictate.ios.keyboard`, `take`). Transcript text is never logged.

## Invariants

- A part's text comes from one engine; the take may mix them.
- Every Gemini request carries `store: false`.
- Esc and Discard cancel a Gemini request like a Groq one (the task's cancellation ends the `URLSession` request).
- With the setting on Groq, nothing changes: same requests, same cleanup, same text.

## How it's checked

- Unit tests: the request body (model, `store: false`, vocabulary, base64), parsing an answer, the guard's thresholds, the vocabulary from fixes including name-only lines, the run's outcomes (kept, guard to Groq, failure to Groq, cancelled with no Groq request) with stub transcribers, and a take whose second part falls back to Groq with the first part's text as prompt.
- The guard replayed with the shipped `SpeechCheck` on the Mac over the bench's parts (above); the tool is `bench/gemini/voice-shipped/` in the project home.
- On the Mac with the release build: a real take on Gemini pastes its text, the diagnostics show `gemini_part … kept`, and a take with a wrong Gemini key falls back to Groq and pastes.
- On the XR: a take in the app and one in the keyboard on Gemini, with the `gemini` event or device-log line showing `kept`.
