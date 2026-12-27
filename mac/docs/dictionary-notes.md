# Dictionary spellings and usage

Click a word in **Dictionary** to edit either optional field.

- **Commonly mistaken for** lists spellings the recognizer gets wrong.
  For Conn, enter `con, kahn`. Enter up to eight variants, each one to three words long.
- **When to use** gives the cleanup model context. For Conn, try
  `Our agent development environment. We merge changes in Conn.`
  Leave it empty if the name and sentence already give enough context.

The cleanup model can keep the original spelling, as in “the con artist.”

## Suggested spellings

Correct **Recognition** in Review and click **Save correction**. Two separate recordings
with the same correction to a dictionary word can produce a suggestion. The Dictionary
page shows the mishearing, intended spelling, recording count and apps before you decide.

- **Add spelling** adds a variant and keeps the existing word, usage note and apps.
- **Add phrase** adds a more specific phrase for the app where the correction recurred.
  For example, “V dev server” can suggest “Vite dev server” when Vite is in the dictionary.
  The single letter “V” does not become an alias.
- **Add word** adds a word the dictionary lacks: for the app where every correction was made, or for
  every app when they came from several. What was heard becomes a variant, unless only the case differed.
- **Dismiss** hides that suggestion for the same scope on this Mac.

The suggestion uses the latest saved recognition edit for each recording. Older reviews,
formatting edits, drafts, unchanged approvals and interrupted recordings do not count.
Deleting a recording or marking recognition correct withdraws its evidence. Accepted
spellings remain ordinary editable dictionary entries. No recording is changed.

Corrections made to pasted text in another app can count too, when **Learn from corrections** is on
(off by default). Operator looks at the field it pasted into for about 13 seconds and keeps only a
fix of one or two words. Switching to another field or app, even briefly, ends the check, and so
does undoing the paste. Terminals, password fields and apps that do not share their text are
skipped. A paste of a single word counts only with other words next to it. These corrections are
stored apart from reviews. Several corrections of one recording count once, and an explicit review
wins. Edits that only swap common words (“send” → “sent”), rewrites, and capitals at the start of a
sentence do not produce new words.

## Original prototype

The design and measurements below describe the Qwen prototype from 2026-11-03.
Branch dictionary-notes-variants, from 8aa8ff8. All builds and checks ran in the build VM.

## Design

- Storage: `DictionaryState.details`, lowercase word → `{note, soundsLike}`, saved as `details` in
  `state/dictionary.json`. Older builds keep it as an unknown key. A rename moves the details; a
  removed word drops them. Notes are cut to 120 characters, variants to 8 per word.
- Wire: `transcribe` and `preparePause` get an optional `dictionaryDetails`, keyed by the word as
  sent, only with post-processing on. Older workers ignore it; requests without it are unchanged.
- Worker (`Text/TermNotes.swift`): a variant matches whole words only (one to three), in any case,
  with a kept possessive. It becomes a Dictionary proposal (`Proposal.variant`), ranked ahead of
  sound-alike matches on the same span, and never `strong` (never replaced by default). Strong
  sound-alikes without a variant ("Milu" → Mealou) keep today's behavior.
- Prompt cost: only notes of options in play reach the prompt, at most two per sentence, in that
  sentence's part. The cached Reference line and its prefill are unchanged.

Decisions prompt (one system sentence and two examples with the made-up word Vale were added to the
fixed prefix; they cost only load-time prefill):

```text
Note: Conn means: our agent development environment, e.g. "Merge it in main for Conn."
Text: Could you merge it in the main branch for con?
1. "con": 0 con, 1 Conn
```

Sentence rewrite prompt (the system prompt is unchanged, so the line says how to use the note):

```text
Unsure: "con" (or "Conn")
Note: Conn means: our agent development environment, e.g. "Merge it in main for Conn." Write that term when the text fits this; keep the heard word only when it clearly means something else.
Text: could you make sure it gets merged in the main branch for con
```

Without the term fix setting, the rewrite still gets variant proposals, but no other sound-alikes.

### Variant check before the rewrite ("build it and I'll test it")

The rewrite alone could not use the note well (6/8 below). So in Sentence rewrite, a sentence with a
heard variant first goes through the decision step, for its variants only (the decisions prompt
above, with notes). Then:

- the term the decision chose is in the text the rewrite gets, with no Unsure hint for it;
- a variant the decision kept gets no hint either, and when the rewrite still writes the term there
  (the Reference line alone turned "the con artist" into Conn), `TermNotes.keep` puts the heard
  word back;
- without an answer, the variant stays an Unsure hint with its note, as before.

The cleaner keeps a second prefix cache with the decisions prompt (prefilled at load, beside the
layout prefix). On the Operator server the same check uses the server's decision call. Sentences
without a variant skip it.

Cost: one decision call per sentence that holds a variant, whatever the number of variants in it
or the size of the Dictionary. Variants take their term at `DecisionPrompt.variantThreshold`
(0.3; `OPERATOR_VARIANT_THRESHOLD` for measurements). 0.5 and 0.7 gave the same answers: Qwen is
sure either way.

## Real-Qwen results

`whisper/scripts/dictionary_notes_regression.py`: real worker dispatch and Qwen3.5 4B (4-bit), with
the speech output replaced by the transcript. Synthetic Dictionary: Conn (note, `con`, `kahn`),
Mealou, Qwen, Hauzer, with the term fix on. 7 runs per case and variant; every case gave the same
text on all 7 runs. Medians on the VM (Apple M4 Max, virtual), so not physical-Mac timings.

| Transcript | Decisions, without → with | Rewrite, without → with |
| --- | --- | --- |
| …merged in the main branch for con | con ✗ → **Conn** ✓ | Conn ✓ → Conn ✓ |
| pros and cons of this approach | ✓ → ✓ | ✓ → ✓ |
| the con artist took his money | ✓ → ✓ | Conn ✗ → Conn ✗ |
| open kahn and start a thread | kahn ✗ → **Conn** ✓ | Kahn ✗ → **Conn** ✓ |
| open the milu repo | Mealou ✓ → ✓ | Mealou ✓ → ✓ |
| push it to con and run the tests | con ✗ → **Conn** ✓ | Conn ✓ → Conn ✓ |
| honestly the whole thing was a con | ✓ → Conn ✗ | ✓ → ✓ |
| kahn called me yesterday about the invoice | ✓ → ✓ | ✓ → Conn ✗ |
| **Total** | **5/8 → 7/8** | **6/8 → 6/8** |

With the variant check before the rewrite (same cases, 7 runs each, all stable):

| Transcript | Rewrite, without → with |
| --- | --- |
| …merged in the main branch for con | Conn ✓ → Conn ✓ |
| pros and cons of this approach | ✓ → ✓ |
| the con artist took his money | Conn ✗ → **con** ✓ |
| open kahn and start a thread | Kahn ✗ → **Conn** ✓ |
| open the milu repo | Mealou ✓ → ✓ |
| push it to con and run the tests | Conn ✓ → Conn ✓ |
| honestly the whole thing was a con | ✓ → Conn ✗ |
| kahn called me yesterday about the invoice | ✓ → ✓ |
| **Total** | **6/8 → 7/8** |

Rewrite cost per sentence with a variant: about 50–75 ms more (medians 115–165 ms → 180–235 ms; one
case 212 → 339 ms while another VM job ran). Without a variant: unchanged.

Other rewrite wordings, measured on the first five cases: the bare note left "the con artist" as
Conn (4/5); "only when the text is about this" kept "open kahn and start a thread" (4/5).

Cost per sentence with a variant (median ms):

- Decisions: a sentence that had no proposal before now gets one Qwen call, about 65 ms. A
  sentence that already had a proposal pays about 6 ms more for the Note line (57 → 64).
- Rewrite: about 40–60 ms more (for example 120 → 160), from the Unsure and Note lines.
- Sentences without a variant: unchanged (no extra tokens).

## Checks

- `scripts/test-whisper.sh` checks (model-free plus Qwen tokenizer parity): 15,256/15,256 passed,
  including the new "dictionary notes and sounds-like variants" section.
- mac/app/Core: 591 tests passed (48 + 401 + 142 in three runs), including the two new
  Dictionary details tests.
- Real-Qwen regression above.
- Word popover snapshot, light and dark (`scripts/run-native.sh --snapshots`, filter 05d). The
  note field is one line: the offscreen snapshot does not size a wrapping field. The 05d capture
  writes its PNG, then the demo's isolation check reports a live window for this fixture.

## Left for later

- "honestly the whole thing was a con" still becomes Conn in both modes: Qwen is sure of it. A
  sounds-like word that is also a common word will sometimes be taken; the maintainer tests how often.
- Operator server (`server/engine`): Mac dictations on the server already carry the Note line,
  because the Mac builds the prompt tokens. The server's own iPhone cleanup prompt
  (`mobile_cleanup.py`) does not read notes yet.
- Dictionary sync and the web and iOS Dictionary editors do not carry notes or variants yet;
  syncing leaves the Mac's details untouched.
