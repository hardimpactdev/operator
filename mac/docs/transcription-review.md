# Mac transcription review

Open a transcription’s trailing **Review** (pencil) button in Transcriptions or the menu-bar
feed to listen and review. Clicking the transcript text still copies it and briefly shows
**Copied**; the review button never copies. Review opens an app-owned window for that archive ID,
so closing the menu or changing pages does not close the review. Reopening the same ID focuses
its existing draft; another ID opens separately. Archive loading and missing records have explicit states.
**Browse archive** opens older records in pages. Search scans at most 500 records per page;
use **Older** to continue. **Newest** returns to the recent feed.

**Where it went wrong** offers Recognition (Cohere), Formatting (cleanup), Both, or Nothing wrong.
The review shows what Cohere heard and what cleanup delivered.
**Mark as wrong** opens the correction field for a section. Mark both sections to select
**Both**. Operator records each choice with a timestamp and uses the latest choice.

Each transcription row has a **⋯** menu: **Mark as correct** grades it right in one click
(the same as Nothing wrong), and **Review transcription…** opens the review. Graded rows show a
**Correct** or **Needs changes** tag, so ungraded rows stand out.

Recognition targets describe the desired speech result, including correct names, `100%` and
`3 TB`. Formatting targets describe the final wording and layout for the displayed input. The
input is the latest saved recognition correction, else the original assembled recognition. When
you save a recognition correction, an unsaved formatting review moves to it and keeps your typed
text. You can still pick either input by hand. Changing recognition later does not alter a saved
formatting label. The review warns when its input differs from the approved recognition.
**Save correction** records the editor text with a timestamp. Changing the formatting input
also marks the draft as unsaved, even when the target text stays the same. Reopening
a review restores the saved formatting input.

There is no separate audio approval. Listen if needed, then review Recognition and Formatting
independently. Opening, playing or typing never approves or saves. Reviewing never pastes,
reruns inference or trains a model. Unsaved editor drafts are not persisted when their window closes.

If you save the same recognition spelling correction in two different recordings, you
may see it under [Suggested spellings](dictionary-notes.md#suggested-spellings). Only new,
explicit edits count. Formatting changes and earlier review labels stay separate.
Operator waits for you to add the spelling before it changes your dictionary.

The final delivered text is immutable. Stage evidence shows each actual speech response and
cleanup call, with deterministic rules and validation listed separately. Live dictation may make
many overlapping speech calls, including boundary checks and discarded drafts; there is no
fictional whole-recording Cohere answer. The recognition editor starts from the assembled speech
text. Its source, immutable original, final delivered text, complete stored metadata and exact
raw responses are under **Originals and diagnostics**. Timestamped labels are under **Review history**.
Local Cohere chunk responses are retained before trim and joining. Remote recognition retains
the exact server response; its untrimmed decoder text is unavailable because the server trims it.
Actual cleanup input can differ from speech output because of Dictionary replacements or other
rules. Cleanup output can differ from delivered text because of validation, layout or unit symbols.

The archive retains relevant settings, Dictionary details, context, model identity, prompt tokens,
and local loaded revision when available. Remote model revisions and exact live audio offsets
are currently unavailable and labelled as such. Experimental edit-mode prompt tokens are not
captured. Older records keep their final text and existing diagnostics, with missing originals
and audio clearly labelled. Operator never re-transcribes old audio to invent evidence.

New full recordings are private 16 kHz mono PCM WAVs, about 115 MB per hour. Capture writes on a
separate queue before the helpers release their inference buffers. The files survive app restart
and speech-helper replay. A complete partial file can recover using the stopped recording's
sample count. A helper crash before every sample is written leaves incomplete audio, never a
false complete recording. Save errors appear in the app. **Retry** appears only for a missing or
incomplete recording. Play/pause and a seek slider are available for a retained recording;
playback errors are shown separately. Commands and short cancelled recordings are excluded.
Long cancelled dictations retain the existing history-only behavior, including their audio.
A pending record is saved when capture starts and updated at stop. After an app restart or
terminal helper failure, it remains reviewable with no final result, its actual stage evidence,
and the available, missing or incomplete recording. Empty results remain in the archive for review but do not enter the quick-copy feed.

Data lives under `~/Library/Application Support/com.nckrtl.operator/state/transcription-archive`.
The SQLite archive inserts one run or evidence entry at a time. It has no newest-100 deletion cap.
Directories use 0700 permissions; files use 0600. Run IDs map to app-owned hashed directories,
not arbitrary file paths. Deleting a record removes its audio, stages, corrections and fault marks; a small
identifier-only tombstone prevents late completion from restoring it. There is no automatic
expiry. Backups may keep deleted data according to the Mac's backup policy.

No review data, archived recording or correction label is uploaded. Existing optional server
inference and final-text/Dictionary sync follow their saved settings. See [Privacy](privacy.md).

## Timing

The primary review shows recording length, **Stop to result · worker**, and **Final worker
request**. Recording length is audio duration. The worker Stop interval measures from receipt
of the final request through queued work to its result; it excludes capture transfer and paste.
It is newly retained from the worker’s existing monotonic clock, and older records show **Not
recorded**. Final request time is the stored `seconds` interval, excluding the queue and earlier
live work. A missing new helper measurement is not replaced by the compatibility zero in history.

**Timing details** keeps `cleanup.seconds` (work across retained parts) distinct from
`cleanup.stopSeconds` (retained parts processed during the final request). Layout all-call work
and elapsed final layout handling also stay separate. These measurements can overlap and are
never summed into a synthetic total. Individual evidence entries show an invocation time only
when one was recorded; older/current calls without that measurement say **Not recorded**.
Unavailable values are not zero. Synthetic UI timing fixtures demonstrate labels and units,
not measured model performance.

## Validation

Validation commands and exact outcomes are recorded in the PR and its implementation report.
`TranscriptArchiveTests` checks migration, restart, pagination beyond 100, immutable originals,
independent correction history and approvals, deletion, permissions and missing/failed audio.
`DictationReviewTests` exercises the actual coordinator with helper fixtures, including speech
restart, concurrent caller sessions, retained cancellation, stage propagation and unit formatting.
`scripts/test-recording-archive.swift` exercises the production writer with exact synthetic PCM.
Worker text checks exercise the real post-processor with model fixtures. UI snapshots use isolated
storage and start no helpers. Fixtures do not prove physical microphone capture, playback sound,
real-model accuracy, keyboard gestures or paste into a receiving app.
