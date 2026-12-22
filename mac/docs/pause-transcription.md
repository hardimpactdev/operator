# Transcribe during pauses

The optional **Transcribe during pauses** switch in Settings prepares dictation
text locally while recording continues. It defaults to off. It does not show or
paste partial text. On stop, the remaining audio is transcribed, cleanup runs on
the combined text, and the normal single history entry and paste complete.
Voice commands keep their existing full-recording path.

## Research and design

Whisper is not a native streaming recognizer. The whisper.cpp stream example
calls itself a proof of concept. Its maintainer describes partial words at chunk
boundaries and propagation of mistaken text when previous output becomes a
prompt: https://github.com/ggml-org/whisper.cpp/issues/432.
WhisperStreaming uses agreement between successive results to stabilize output:
https://github.com/ufal/whisper_streaming#background.

The Omarchy meeting recorder transcribes after stop. Its useful related idea is
preserving quiet padding around speech when removing long silences:
https://github.com/jankeesvw/omarchy-meeting-recorder/blob/main/src/transcribe.rs.
Operator's pause option does not remove silence or apply that project's filters.

Our implementation keeps Whisper large-v3 Turbo. It cuts at pauses that Silero
VAD finds, instead of repeated tiny chunks or agreement-based live captions.
This is a trade-off, not a claim of identical accuracy to a full recording. A
pause in the middle of a sentence can change punctuation or word choice.
Continuous speech may produce no useful pause and receive no speed benefit.

Pause detection used the microphone meter until 2026-10-01. Silero replaced it
after an evaluation on the maintainer's 200 most recent recordings: it cuts only in silence, finds
more usable pauses than the meter (the worker's PCM check rejected 57 of 94
meter hints), and damages text no more than the meter path did. Silero is used
for pause detection only. The energy gate still decides whether a recording or
a part has speech, and no audio is trimmed: the evaluation found no gain there.

## Implementation

- operator-native runs Silero VAD on the recording while it records, only with
  this setting on (`PauseRule.swift`, `PauseVAD.swift`). The model is FluidAudio's
  Core ML conversion `silero-vad-unified-256ms-v6.2.1` (1 MB, MIT), bundled as
  `Resources/silero-vad/` and loaded with `MLModel(contentsOf:)` on the CPU
  (no download, no Neural Engine compile, no contention with MLX) when the first
  such recording starts. It stays loaded; nothing runs between recordings.
- After the 16 kHz conversion, the 16-bit samples are collected into exact
  4096-sample chunks (256 ms). FluidAudio pads a shorter chunk by repeating its
  last sample, which flips decisions, so a partial chunk waits; the last one of
  a recording is never processed. Each chunk gets a running peak gain (the
  loudest sample so far to -6 dBFS, at most +30 dB): raw Silero misses quiet
  speech, and many recordings peak below -35 dBFS. One task calls FluidAudio's
  `VadManager` actor with the chunks in order.
- Each probability is a noisy-OR of eight Silero frames, so the thresholds are
  not upstream Silero's. After a chunk at or above 0.5 (speech), four chunks
  (1.024 s) from the first chunk below 0.35 report a pause, once per pause. The
  cut lies 350 ms before the end of the detecting chunk, inside the pause.
  `audioPause` carries `cutSample` and `endSeconds` (the detecting chunk's end);
  React forwards both in `preparePause`.
- The speech worker decodes `[offset, cutSample)` when at least four seconds of
  unprocessed audio precede `endSeconds`; there is no PCM silence check any more.
  No fixed maximum duration forces a split in speech.
- Every part passes the energy gate before decoding (`decode` in the worker);
  an empty result is not kept. At stop, operator-native lets Silero finish the
  queued chunks (300 ms limit) and adds `speechEnd`, where Silero last heard
  speech, to the `audio` event. When that lies at or before the last cut, the
  tail after it is the pause's silence and is not decoded: on the maintainer's recordings
  the energy gate passed one such tail (breaths, clicks) and Whisper invented a
  sentence. Speech only in the last, unprocessed partial chunk (under 256 ms)
  would be lost this way (Whisper's pause parts only: Cohere's live window skips
  a tail only when the energy in the last full and partial chunk agrees,
  `SentenceWindow.finish`). Without `speechEnd` (detection unavailable) the tail
  is decoded as before.
- Every recorded sample belongs to exactly one decode span or to a skipped
  silent tail; no boundary samples are dropped or duplicated. This is not
  overlapping speech decoding or word-level reconciliation.
- The recording is in memory: operator-native streams its 16-bit samples to the
  speech worker while recording (no file since 2026-10-01). A pause reads the
  session up to the native audio clock (`endSeconds`), waiting briefly for
  samples still in transit.
- There is at most one background request in flight. Missed hints do not queue
  up; later hints include unprocessed audio. A stop waits for any in-flight
  decode before the final tail. An empty background result is not committed.
- Cached words are private worker memory, keyed by request ID (the recording),
  model, language, dictionary and exact screen context. Changed prompts,
  unavailable snapshots and background failures fall back to full transcription.
  Context arriving after an early pause can therefore remove the speed benefit.
- Dictionary and language are captured at start. Existing temperature-zero and
  no-previous-text decoding safeguards remain. Cleanup runs once at completion.
- Cancellation clears the cache; stale request IDs cannot create history, paste,
  or affect a newer recording. Partial failures do not cancel the microphone.
- `operator.pauseTranscription` stores the setting. `/status` includes the setting,
  `pausePreparedSeconds` and `lastPauseTranscription` counts/timings, without text.

## Validation

`bun run test` includes the pause rule (`scripts/test-pause-rule.swift`: exact
chunks, running gain, thresholds, cut position), the bundled model through
`operator-native --pause-check` on synthetic speech (`scripts/test-pause-vad.py`:
cuts only inside pauses of at least 1.024 s, none at a 0.4 s hesitation, the
same cuts at -30 dB and with a noise floor), the worker's cut checks, sample
continuity and silent-tail skip, and configuration mismatch, failure,
cancellation, stale-event and completion-wait checks.
`python3 whisper/scripts/protocol_golden.py <clips>` streams a three-phrase
session to operator-stt, prepares at each pause and requires the Python worker's
recorded results (identical on 2026-10-01). `operator-native --pause-check <wav>...`
prints the cuts and per-chunk probabilities the live path would produce.

Integration replay on the maintainer's 200 recordings (2026-10-01, Mac mini M4): the
shipped path gave probabilities identical to the evaluation's on all 6,101
chunks. operator-stt then received each recording as a live session (frames up
to each hint, one request in flight). 44 cuts in 30 recordings (the evaluation:
47 in 31; the 3 missing cuts fall in a recording's last, partial chunk, which a
live recording never processes), 458 s of 1155 s prepared before stop in
recordings over 10 s (503 s with those 3 cuts). The final texts equal the
evaluation's Silero texts in all 30 recordings; 20 of 30 equal one full pass word
for word; WER against the large-v3 pseudo-reference 3.1% (full) → 3.4% (paused),
as in the evaluation. Seven silent tails were skipped, none with words in the
full pass. Without the skip, one tail decoded to an invented sentence (WER 5.3%).

End to end (2026-10-01, release build as Operator Dev on a Mac mini, `OPERATOR_TEST_AUDIO`
feeding three of these recordings in real time, Local API, paste skipped): the
cuts equal `--pause-check`'s, and preparation advanced while `/status` still
said recording. The file feeds silence after its end until the stop, like a
real pause, so a test recording can end with one more cut. On a 23 s recording
the final text equals operator-stt's result for the same cuts. The silent-tail
recording ended with the full pass's words and `silentTail: true`. On a 57 s recording the stop took 0.29–0.35 s with pauses
(everything prepared) and 3.0–3.1 s with detection disabled (a missing model:
no hints, the full recording transcribed as before).

Cost (Mac mini, M4): Silero takes 0.15 ms per chunk when chunks come back to back,
0.6 ms per second of audio. Live, one chunk every 256 ms, each call takes about
1 ms (an idle, clocked-down core): operator-native used 0.30 s more CPU over a
58.5 s recording than with detection disabled (3 runs each, model warm), about
5 ms per second of audio, 0.5% of one core. The model loads in about 5 ms (90 ms
on a cold first load). After a recording operator-native used no CPU in a 60 s idle
window, as without detection.

The former A/B benchmark
(`scripts/benchmark-pauses.py`) drove the Python worker and was removed with it;
the table below is its last result, with the meter detector. Synthetic speech
does not establish accuracy on natural quiet/noisy dictation.

## Measured on this Mac (2026-09-25, meter detector)

One warm A/B run per case, using the current MLX model. These are worker timings,
not microphone-to-paste latency or an accuracy benchmark.

| Case | Full pass after stop | Pause path after stop | Word comparison |
| --- | ---: | ---: | --- |
| en | 241.7 ms | 216.3 ms | Pause path retained an initial “the” missing in baseline. |
| continuous | 217.5 ms | 217.7 ms | Same words; no cached segment. |
| stop-in-pause | 239.0 ms | 0.5 ms | Pause path missed an initial “The” retained in baseline. |
| nl | 271.2 ms | 232.6 ms | Same words; both render “tien” as “10”. |
| public-jfk | 280.7 ms | 238.5 ms | Same words on the repeated public recording. |

The stop-in-pause case demonstrates both the largest speed benefit and an actual
accuracy regression. Keep this option opt-in. No broad accuracy claim follows
from these five samples. Background computation increases total inference work.

Installed signed-app verification (2026-09-25, meter detector): a no-paste microphone recording of synthetic
speech prepared 5.21 seconds while `/status` still said `recording`; stopping
reused one cached phrase and handled a 1.061625-second tail. The app returned
ready with Whisper loaded and microphone/keyboard permissions intact. The actual
Settings switch was visually inspected and toggled. No physical hotkey/paste
acceptance or broad natural-speech evaluation is claimed.
