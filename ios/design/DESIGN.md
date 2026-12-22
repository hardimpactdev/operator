# Operator keyboard: design

A live mockup of the Operator keyboard (`../Keyboard/`) at the iPhone 16 Pro Max's size (440 × 956
points), inside a Messages-like app. Only the keyboard is the design; the phone, the app and the
iOS strip below the keyboard (globe, Apple's dictation mic) stand in for iOS.

## Where it lives

- Live: `bun run dev` in this folder serves `http://127.0.0.1:5800/` (set `MOCKUP_HOST` to listen
  on another address; tools read `MOCKUP_URL`). Vite reloads on save.
- URL options: `v=1` (round 1), `mode=minimal`, `panel=emoji` (the emoji view), `panel=emoji-search` with `q=` (emoji search), `view=emoji` (the emoji key's candidate places), `emoji=row|mic|bottom|period|strip` (`row`, the front of a–s–d, is the default), `state=` first, ready, recording, writing, inserted, error; `view=all` (every
  state side by side); `theme=light`.
- Annotations (optional): an annotation tool on 127.0.0.1:4850 can be proxied by Vite at
  `/__orbit/annotator` (see `vite.config`).

## How we work on it

1. Open the mockup in a browser and annotate (dictation through Operator works there).
2. Change the code; check each change with `node tools/screenshot.mjs name=state=ready ...`
   (`--size 1400x1100` for `view=all`; output in `/tmp/keyboard-mockup`), dark and light.
3. Commit each accepted round. Build the approved design in SwiftUI, compare simulator
   screenshots with the mockup, then tune on the phone.

## Design so far

Round 2 (from a reference image; round 1 is tag `keyboard-mockup-v1` and
`?v=1`): a full keyboard after all, not voice-first.

- Soft dark keys (`#404044`, radius 7, 48 pt high, 6 pt apart both ways, a faint top edge and a shadow), number hints in the top right corner of the
  top row, a grey delete key like the others. Lowercase letters are lifted 3 pt so their ink is centred.
- A strip above the keys (44 pt, its words centred between the sheet's top edge and the first key row): three suggestions with thin dividers while typing (left the
  word as typed in quotes, middle the best guess in medium weight; tap replaces the word); the
  timer and Cancel while recording; Undo and Save as note for 6 s after a dictation. The mockup's
  suggestions use a small hand-written sample (`src/data/`: common Dutch and English words and a
  few next words), by order only. The real keyboard's dictionaries are generated locally
  (`../Keyboard/Dictionaries/NOTICE.md`).
- The sheet: translucent glass with rounded top corners (30 pt) and a light top edge, as on
  iOS 26; it overlaps the app by 28 pt.
- Bottom row on row 3's grid: 123 and return as wide as shift and delete, the dictation key and `.` as wide as a letter (the dictation key right of 123, under z; `.` right of space, under m), space takes the rest. Tap the dictation key to talk and
  again to stop (it turns Apple's recording red `#ff453a` with a stop icon while recording, without the server dot). A plain dot on its top right (centred where the numbers sit) is the Operator
  server: teal connected, red unreachable.
- Emoji: the emoji key sits at the front of the a–s–d row (that row then has
  ten keys on row 1's grid). The slot left of space is empty and space takes its width; a
  recording opens it for the mic and timer. `.` stays (double space still types ". ").
  Dictation starts by swiping down on return
  (about 24 pt, more down than sideways). The key shows five bars, with the server dot in
  its top right corner (teal when connected, red when unreachable). While recording, that key
  shows a stop icon. A tap still inserts a newline. Holding space still
  moves the cursor. While recording, the bottom row becomes the record bar and the suggestions
  stay. Cancel and the timer sit on the left. Cancel is wide enough that the gap to the timer
  matches the gap from the timer to the waveform. Pause and Submit sit on the right. Submit is the
  return key's size and place, so its icon does not move; the timer shifts right and the waveform
  stays centred. The bar uses the keys' 7 pt corners and the key row's height. Other places stay on the "Emoji key"
  tab (`emoji=`): `mic` (left of space, where the record key was), `bottom` (123, emoji, record, space, ., return), `period` (in place of `.`) and
  `strip` (left end of the suggestion bar). The key opens
  Operator's own emoji view in the key rows'
  place (a keyboard cannot open Apple's): sections that scroll sideways (Frequently Used first,
  then iOS's categories), four rows of emoji, a label per section, and a bar with ABC, the
  category icons (the one at the left edge is active) and delete. An emoji stays in the view after
  a tap and moves to the front of Frequently Used. Not yet: skin tones (hold).
- Emoji search (as Apple's): in the emoji view the strip is a search field
  ("Search emoji", centred where the words sit). Tapping it brings the letters back (a–s–d in
  their usual place) with a row of results (44 pt) above them; the keyboard grows
  50 pt while searching. A solid circle X at the
  right of the field dismisses the search and returns to the emoji grid. Bottom row: 123, Operator's
  record key, space and Done (Apple's blue `#0a84ff`, `#007aff` in light, with a white check;
  as wide as 123 and the record key together). Done returns to the normal keyboard, not the emoji grid;
  so does the emoji key at the front of a–s–d, which stays in place while searching.
  Results come from Unicode's CLDR names and keywords in Dutch and English (`emojibase-data`;
  the real keyboard can bundle the same files): every word must start a name or keyword; whole
  words first, then Frequently Used, then short names. Before typing, the row shows Frequently
  Used. Voice: Apple's dictation cannot fill a field the keyboard draws (its mic types into the
  app), so Operator's record key does it: the field shows "Listening…" while the key is the red stop,
  then the heard word is the query (the mockup fakes "feest" / "party"). No mic in the field.
- Space held is the iOS trackpad: the keys go blank and dragging moves the cursor. The keyboard
  uses Apple's hold time and acceleration at 1.5 times the finger's travel
  (`../AGENTS.md`, "Space bar trackpad"); the mockup keeps 8 pt per character, 22 pt per line. While recording, the Dictate bar shows the Mac overlay's waveform
  and space stays space
  across its full width inside 16 pt of padding (the Mac's bar size, gap and motion, 37 bars
  instead of 19: `src/wideBars.ts`; tap to stop); writing sweeps its dots; an error shows in the space bar.
- Font: SF (JetBrains Mono was tried and dropped). `SPACE` in caps, 13 pt medium, 0.36 em
  letter spacing. Glyph ink is centred in every key (`tools/ink.mjs`
  measures it; lowercase letters need a lift that depends on the font).
- Language follows you: the keyboard switches between your languages (mockup: Dutch, English)
  when the last five words are surely one language (three words that language knows and the
  other rarely uses, at most one for the other), after each dictation to the language the
  server reports, and at once when you choose a suggestion only one language knows. The space bar's label shows the language (`SPATIE` / `SPACE`, fading
  in on a switch); no language name is flashed. Suggestions and next
  words follow the language (`lang=en` starts in English). Real keyboard: Apple's
  NaturalLanguage for detection; the languages list lives in the Operator app.
- Handle and minimal mode: a handle (36 × 5 pt, 25%, 7 pt below the top) in a
  17 pt band; tapping it switches to minimal mode. The dictate bar is gone. Minimal mode is the
  full keyboard's bottom row: 123, emoji, space, period, and the five-bar enter key. A tap inserts
  a newline and a swipe down starts dictation; while recording, that row is the record bar.
  `mode=minimal` opens it. The band fills the strip iOS leaves above a keyboard after a globe
  switch (about 17 pt), as Dictus's bar does.
- Colors: teal `#5fd4bf` and orange `#ff8a3d` as accents (a little darker in light mode).

## iOS limits (what the design cannot do)

Nothing draws outside the keyboard area; the strip below it (globe, dictation mic) is iOS's;
password and phone fields always get Apple's keyboard; recording needs the app (the first
dictation opens Operator); the keyboard sees only the text around the cursor; about 60–70 MB of memory.

## Later: live text while recording

The strip could show the words heard so far while recording, instead of
staying empty. Parked: the server's `/v1/stream` returns text only after the stop, so it needs
partial results (re-transcribing the audio so far about once a second, as the Mac's live window
does), and fields without a strip (compact) would show nothing. The mockup had a version: one
line, centred while it fits, then the newest words at the right behind a fade on the left.

## Recording, offline and minimal mode (2026-10-04, built)

- Full keyboard while recording: the strip shows Cancel · ● timer · Pause (Resume and "Paused"
  while paused; "Writing…" with a teal dot while the text is made). The space bar is light with a
  dark waveform; the dictation key is the red stop key without the server dot.
- Minimal mode has no dictate bar and no letter rows. Its row is the full
  keyboard's bottom row, and recording replaces that row with the same record bar.
- Offline: the server dot is red and space stays space. A tap on the dictation key checks the
  server again; still unreachable, a pill "No connection to the Operator server" sits over the strip
  for 3 s (error haptic) and nothing records.
- The handle sits 17 pt below the sheet edge and content starts 17 pt below it (the words' letters, or minimal mode's bar); keys start 50.5 pt below the edge, as on the phone (`KeyboardMetrics`). `tools/_measure.mjs` prints these distances for the mockup.
