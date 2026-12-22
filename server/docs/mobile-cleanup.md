# Mobile Dictionary and cleanup

Signed-in devices previously sent audio to Cohere but never called the Dictionary/Qwen cleanup path. The Mac has always owned its post-processing, even with remote inference. The OpenAI routes now clean signed-in device recordings using their authenticated account dictionary. API clients remain opt-in.

## Boundaries

- Global, active terms only; no account merging or app-specific guesses. Snapshot at recording start, refreshed on each request; at most 60 terms.
- English and Dutch, same system prompt/examples as the Mac, conservative sound-alike proposals and content guard. This is a bounded port, not full Mac feature parity: no mobile profanity/layout settings or full multiword matching.
- Existing serial GPU worker, exact-prefix cache and speculative decoding. No second model or result cache. Long sentences remain intact when the word/token budget is exceeded.
- Partials, final full text, tail and upload fallback all use cleanup. `cleanup=false` bypasses everything. Quoted/code-heavy input skips Qwen; unquoted unit quantities can still be formatted.
- Unit symbols run after Qwen. Simple English zero-to-ninety-nine quantities are supported. Larger numbers/decimals are not partially converted. `200,000` stays `200,000`; compact-number formatting is deferred.
- Rejected model content is logged without transcript text and returns the original sentence. A model execution error remains an explicit request failure.

## Paragraphs and lists (2026-10-26)

`mobile_layout.py` is the Mac's layout pass (`mac/whisper/.../Text/Layout.swift`) on the server: the
same prompt and examples (`cleanup_data/layout.json`, checked against the Swift source by
`test_mobile_layout.py`), the same guards (every reply must keep the words in order, with "and"/"or"
before a last item droppable; else the sentences stay as they are), the same frozen/open state,
through the cleanup's `rewrite` call on the serial worker, after `polish()`.

- Only on request: the stream's start message `layout: true` or the upload's `layout` form field,
  with the cleanup on. Operator's iPhone app sends it by the app the keyboard types into (Settings →
  Paragraphs and lists: Off, Chosen apps, Everywhere; Mail and WhatsApp by default) and for its own
  notes ("Notes in Operator", on by default). Other clients are unchanged.
- At the stop only: the whole text, and when phrases were streamed the tail with those phrases as
  read-only context. Partials stay plain sentences: the keyboard cannot change what it has typed, so
  the layout can only add breaks and list markers in the tail, or in the whole text when no phrase
  landed. The result and the upload JSON carry `"layout": true|false`.
- Three sentences per model call, a `Done` of the last 40 words, an open block that freezes over
  150 words; texts under 12 words get no call. One call is about 150 ms on an RTX PRO 4000 Blackwell.
- No new dependency and no new data beyond `cleanup_data/layout.json`; deploying is the usual
  image build (`docker compose -p operator-server ... build` then `up -d`).
- Upload recovery (`POST /v1/layout` `{"text", "context"?, "language"?}`, build 31): after a failed
  stream the app transcribes the whole recording again, keeps what the keyboard already typed, and
  sends only the rest with the typed text as `context`; the answer is that rest laid out. So a list
  item that was typed is never typed again.

## Note style (2026-10-26)

Notes dictated in Operator get a list for every enumeration of three or more items ("it's
fast, it's good, and it's very reliable"; "First… Second…"; "One is… also… ultimately…"), and a
paragraph break after a list and at a change of topic. Text typed into other apps keeps the Mac's
layout, which lists only announced lists. The request's `style` chooses: `note`
(`cleanup_data/layout_note.json`) or `message` (the default, `layout.json`, as on the Mac; build 33
and older clients and the Mac send none). The guards are the same: no word changes, a conjunction may
go only before a list's last item, inner punctuation stays. The note prompt is longer (about 1,360
tokens against 770), so its open block freezes at 90 words instead of 150 to stay in the cache.

`"layout"` in a result now says whether the layout changed the text; `"layoutRequested"` says
whether it ran. The log says "note layout changed the text" or "left the text as it was".

`layout_eval.json` holds 35 note dictations (English and Dutch: shopping and to-do lists, steps,
meeting notes, two-topic notes, and 14 that must stay without a list) with their expected layout;
`test_mobile_layout.py` checks them against the guard. `layout_eval.py` runs them through a server's
real Qwen over the worker protocol (an `operator` client token), so a prompt is measured before it is
deployed. On an RTX PRO 4000 Blackwell, 2026-10-26 (Qwen3.5-4B):

| Style | Exact layout | List items right | Plain kept | False lists | Median call | p95 call |
| --- | --- | --- | --- | --- | --- | --- |
| message (before) | 24/35 | 13/21 | 12/14 | 0/14 | 227 ms | 484 ms |
| note (after) | 32/35 | 19/21 | 14/14 | 0/14 | 345 ms | 548 ms |

The three misses with the note style: a list after an unrelated sentence stays in that sentence's
paragraph; "Action items are to finish…, record…, and write…" gets the intro "are:"; in the long
weekly note the second list's reply changed a word and was refused, so that part stayed as spoken.
