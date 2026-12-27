# Operator: guide for coding agents

Operator is a local macOS dictation app. This file records the current design and operating workflow so a new session can make changes without repeating earlier mistakes. Read it with `README.md`, then inspect the relevant source. Direct user requests take precedence over repository guidance. Update this file when you change the behavior it describes.

## Native Operator

Operator is the only Mac product: `com.nckrtl.operator`, with dictation and voice commands.
The separate Dev product, flags, icons and runner were retired on 2026-10-14. The retained
Tauri shell also builds only Operator. Its historical WebKit data is still an import source.

- `app/Core/Sources/OperatorCommands` owns routing, plans, verified execution, command history,
  saved commands, triggers, inventory and calibration. `App/OperatorServices.swift` connects its
  `VoiceCommands` router to the coordinator and passes every helper event to it.
- The dictation shortcut is always enabled; its default is double-tap right Option.
  Saved disabled or invalid shortcuts return to that default; valid custom shortcuts stay.
  Right Option + right Command records a command. Settings →
  Commands → Voice commands switches the chord and command sidebar pages on or off. A recording's
  mode remains fixed. The panel opens on the last recording mode and has both views while enabled.
- `App/Commands/` uses DesignKit for Commands (step timeline and lazy diagnostics), Saved commands
  (preview, run, save, edit, parameters and verification), Triggers (links, apps, rooms, inventory)
  and calibration. `App/Settings/CommandsGroup.swift` contains the switch.
- Every window and page header control uses DesignKit Liquid Glass.
  Use `KitToolbarGroup` with toolbar buttons, menus and pickers; `KitHeaderSearchField` includes
  its own group. This includes Set up actions and the Dictionary popover's editable word title.
  Form and footer controls keep their form styles.
- DesignKit switches copy native macOS behavior: an on switch
  uses the system accent (blue by default) while its window is key and native grey
  when inactive. Disabled switches keep the native disabled look. Use the native
  switch renderer with no custom color; never force green or draw a custom track.
- The recording overlay uses CoreGraphics' public maximum window level. It remains non-activating,
  never key or main, click-through, and joins all Spaces and other apps' full-screen Spaces.
  The history flyout keeps level 25. `scripts/test-overlay-spaces.sh` checks levels and focus in the VM.
- Operator is menu-bar-only (`LSUIElement`, no Dock icon or app menu bar), as Annotator is
 . On macOS 27.2 a Dock app's `MenuBarExtra` menus (the ⋯ options) do not
  open over another app's full-screen Space; an accessory app's do. Keep the plain
  `MenuBarExtra(.window)` flyout; do not add a custom panel or activation-policy switching.
- The menu-bar panel has a search button on the left, Transcriptions and Commands in
  `KitGlassSegmented` in the middle, and the 30-point options group on the right.
  The tabs are centered and all three controls are 30 points high. Search or ⌘F replaces
  the controls with a focused field and an X, with no inner divider. It filters the selected
  feed. Escape or X clears and closes search before Escape closes the panel. Both feeds show
  thin edge-to-edge dividers between items. Both feeds use 32-point leading and trailing
  icon columns, centered on the header’s search and options buttons (28 and 332 in a
  360-point panel). Review buttons and step chevrons share the trailing column. Flyout commands have no item
  options menu; the main Commands page keeps those actions. Command status/time
  and completed/total steps share one detail row at the same x = 52 text inset
  and detail font as transcriptions, with a small disclosure chevron on the right.
  Both feeds use DesignKit’s `KitScrollView`, with content starting below
  the full fixed header and scrolling behind `KitHeaderSurface`, as in Annotator's flyout.
  The header's frosted surface and 0.5-point bottom separator are always visible, including
  at rest (the maintainer's revised preference). There is no progressive blur
  or top fade; only DesignKit's subtle 28-point bottom fade. Native scroll-edge effects are hidden.
  The panel is 360 × 620 points by default, capped to the pointer screen's visible height minus
  24 points. The host has no outer vibrant material. In-feed menus use `.menuStyle(.button)`.
  Both feeds use flat, full-width rows in the flyout, with one rectangular hover surface
  across the whole item. No rounded inner card or hover container appears there.
  Flyout transcription previews show at most five lines, with an ellipsis; copying and
  searching use the full text. The flyout has no day headings or sticky date grouping.
  Row times show just the clock today, `12:49 - Yesterday` for yesterday, and
  `12:49 - 2026-04-03` for older entries. The clock follows the user's locale;
  dates use Gregorian `yyyy-MM-dd` in the local time zone. App/page details, time,
  language and delivery tags share one bottom row. App/page text truncates to make
  room for the timestamp and tags; its tooltip keeps the full source.
  All dividers use `kitSeparator` at 0.5 points.
  The main Transcriptions page keeps full text and its unpinned day headings.
  `OPERATOR_SNAPSHOT_FILTER=panel` limits captures to the panel; `OPERATOR_UI_PANEL_LAYOUT_SNAPSHOT=1`
  makes a separate CPU layout reference without the frosted header. Glass and header material still
  require a desktop capture because app-view snapshots omit those system layers.
  For light/dark checks, launch only Operator with `--env OPERATOR_UI_APPEARANCE=light|dark`.
  This process-only override writes no preferences. Never change the maintainer's system appearance.
- At rest, both flyout feeds start directly below the fixed header, with no extra list inset.
  Both row types keep 12-point top and bottom padding; the main pages keep their own top padding.
  Transcript text remains a copy button with “Copy transcription” help and a visible/accessibility
  “Copied” confirmation for 1.2 seconds after the latest click. Its sibling trailing Heroicons edit
  button opens that exact archive ID for review without copying. App-owned review windows survive
  menu dismissal and reuse the same ID’s unsaved draft. Recognition and Formatting approve
  independently; Save and approve saves text, Approve original unchanged preserves typed drafts.
  Playback/typing do not approve. Review timing scopes and diagnostics: `docs/transcription-review.md`.
- The panel keeps both lazy feeds mounted in DesignKit’s `KitTabPages`, with one glass segmented control
  above them. Each feed retains its scroll position; switching uses a short opacity transition
  (disabled for Reduce Motion). Transcript grouping, dates and tooltip rows are prepared on a
  worker when their inputs change. App icons are cached and rasterized off the main thread.
  Load the installed bundle's named icon resource before the IconServices fallback,
  and recheck resource hashes when the flyout opens so app updates replace stale icons.
  Annotator uses its supplied artwork (`AnnotatorAppIconArtwork`, assets in `app/Resources/Brand.xcassets`) in app-icon tiles,
  with a black mark on a white rounded square in both appearances,
  including its helper bundle IDs and name-only history records, rather than its older installed pencil icon. Never redraw its logo.
  `PanelTabSwitch` Points of Interest signposts mark selection changes for Instruments.
  Verify performance with the real history and desktop frame traces; AX request latency is
  not a frame-time measurement. Do not accept an unbuilt or unprofiled performance change.
- `state/commands.json` holds the three Tauri command keys as JSON strings. The one-time importer
  prefers Operator Dev's command keys and falls back to Operator's per key; it preserves existing native
  files. Stores parse the imported values and write atomically. Edited plans require verification.
- The online planner and App controls trial stay off. Calibration cannot bypass the quotation and
  narration guard. A frontmost recording-start app can be placed even outside the scanned folders.
- Demo and snapshot storage is isolated before SwiftUI starts: a temporary data/home folder,
  a disposable process bundle identity and a separate defaults suite. The shipping identity is unchanged.
  `bash scripts/test-demo-storage.sh` tests all three entry modes without launching UI.
  Snapshots render offscreen without helpers, event taps, API listeners or visible windows.
  `OPERATOR_UI_NATIVE_SNAPSHOT=1` with a snapshot instead opens one isolated fixture
  window and captures only that process through ScreenCaptureKit. It still starts no services
  or helpers. Use it to verify native glass and switch colors. After building, run
  `bash scripts/capture-glass-headers.sh <absolute-dir>` for both appearances of the header sweep.
  The Dictionary word popover fixture renders its actual content in a standalone host.
  Never run a live build beside another thread's desktop tests; schedule it with the maintainer first.
- Tests: `swift test --package-path app/Core`. All named `scripts/routine-*.test.ts` cases and the
  command scenarios from `warmup.test.tsx` have Swift counterparts. UI captures:
  `bash scripts/run-native.sh --snapshots <absolute-dir>` (light and dark, including commands,
  editors, calibration and the panel). Snapshots render only their own views offscreen, with no visible windows, activation, helpers,
  event tap or Local API listener. Demo and snapshot processes re-exec before AppKit initializes,
  using a fresh temporary home/data folder and a separate defaults suite; exit removes them.
  `scripts/test-demo-storage.sh` verifies data, control and preferences isolation without launching UI. System glass and desktop interaction need a
  separately scheduled live check; never run a live build beside another thread’s desktop tests.

## Quitting (2026-10-14)

Helpers live in `Contents/Helpers/OperatorNative.app` and `OperatorSTT.app`, with
`com.nckrtl.operator.native` / `.whisper` bundle IDs matching their existing signing IDs.
The speech executable and CFBundleName are `operator-stt`.
Its `.whisper` signing/bundle ID is retained for identity continuity; `whisper/` and the
`OperatorWhisper` Swift module remain internal names. Whisper model names are unchanged.
The native helper is an LSUIElement; the speech worker is LSBackgroundOnly. Launch their
executables directly with inherited responsibility, never through LaunchServices or a login
item. AppKit must not register a helper as `com.nckrtl.operator`. Native resources live in the
helper bundles; local symlinks preserve the existing readers beside each executable. Shared
speech metadata remains in the parent's Resources/speech. Sign helper bundles before the app.
The installer selects NSRunningApplication by the installed executable path and waits for its
PID; it must never quit by bundle ID or kill by process name.

Native Quit uses the application delegate for Apple Events, ⌘Q and the panel action.
It stops new input, lets the coordinator finish any preserved transcript, stops the Local API
without changing its saved switch, and stops both helpers concurrently off the main actor.
Each helper gets 150 ms for stdin EOF, 150 ms for SIGTERM, then SIGKILL with a 200 ms reap wait.
The supervisor rejects new requests and delayed restarts after shutdown starts. Audio relay
shutdown interrupts a full fd-3 pipe. Reaping never waits for stdout EOF from a descendant.
Helper stdin writes have a 200 ms deadline: a blocked pipe must not hold the main actor and
prevent AppKit from receiving Quit. A failed/partial write kills that helper and uses the
existing coordinator error/restart path.

Quit follows Cancel's existing recording rule: a dictation under 20 seconds or a voice command
is cancelled; a longer dictation, or one already transcribing, finishes into history without
paste or Return before quit. This can exceed two seconds when inference or model preparation
needs longer. Audio also streams to the private review archive; no transcript is intentionally discarded for a quit timer.

`python3 scripts/test-quit.py <Debug-Operator.app> --models <models-dir>` checks real helpers,
Apple Event quit with visible/hidden/panel windows, AppKit ⌘Q dispatch and the panel Quit action.
It uses isolated debug storage and internal hooks, not Accessibility or global keystrokes.
`--stall` reproduces a full helper input pipe; `--stop-helpers` checks forced shutdown of both
paused helpers. `--record-seconds .5 --audio <wav>` checks short recordings; use 21 to check
that a long recording reaches history. `--limit` defaults to two seconds. Evidence stays in
`build/quit-check` unless `--output` names another ignored build folder. Release ignores hooks.

## One Mac product

Operator's bundle ID is `com.nckrtl.operator`, executable `operator`, Developer ID team
`9SVJ4SYB9B` (ProductIdentity.swift holds the Keychain service, data folder and Local API names).
Double-tap right Option dictates; right Option + right Command records a voice command.
The Local API defaults to off at port 12321; the models stay loaded until Operator quits.
There are no product build switches. Helpers always include Operator's command actions.
The disabled app-control trial has no bundled `skills.json` registry.

Command data lives in `state/commands.json` under `operator.routines.v1`,
`operator.commandHistory.v1` and `operator.customTriggers.v1`.

## Native cleanup

Settings → Dictation cleanup starts with Enable cleanup. When enabled, it shows the Qwen3.5 4B
model picker, Sentence rewrite, Profanity filter, Abbreviate units, and paragraph/list options.
Off hides those options and disables all cleanup, including filler removal and unit abbreviations,
while retaining their saved values. The per-recording cleanupEnabled flag reaches live pauses
and whole-recording transcription, including fallback after a failed live window; commands retain
their existing behavior. Apple Foundation Models
was removed after the on-device trial. Existing `apple-foundation` selections migrate to Qwen;
`cleanupEnabled: false` stays Off. Language, Voice commands, Sentence rewrite, layout and
Dictionary preferences are preserved. The only retained Apple model label displays old history.
Qwen keeps its existing local/server routing, prompt caching, speculative decoding and 16 GB
local memory gate. Off unloads/cancels cleanup and omits preparation, Dictionary model decisions
and layout requests, including server cleanup. Filler removal and unit abbreviations are also disabled. `/status`
reports model `none`, state `off`. Missing `cleanupEnabled` is true. Controls are locked during
recording/transcription. Load identifiers reject stale events across Off/on and retries.

Failures/rejections retain conservative Dictionary fixes and carry bounded private diagnostics
through the helper result to the run's cleanup field in
`~/Library/Application Support/com.nckrtl.operator/state/runs.json` (0600, state folder 0700).
These include request, part, model, operation, category/reason, source, model input, attempted
response when available, kept result, retained Dictionary fixes and duration. A bounded journal
also retains failed live drafts replaced by later drafts. Limits: 16 failed parts plus 16 layout
failures, 4,096 characters per text field; truncation and omitted counts are explicit. These remain readable in legacy records. New native records also have complete stage evidence in the review archive; only the quick-copy view is capped at 100. The time tooltip points to that file and lists retained
fixes. Diagnostics are not sent in status, server transcript uploads, telemetry or helper/system logs.

`operator-headless` accepts `--cleanup-model none|qwen35-4b`, `--language en`,
`--no-voice-commands`, and `--dictionary-only`. It uses the packaged helpers, WAV input and real
coordinator, never pastes, and persists runs in scratch storage. Use
`OPERATOR_UI_CLEANUP_ENGINE=off` for the isolated Settings Off snapshot fixture.

Settings → General → Language offers Auto-detect (default) and English. `language` stores
`auto` or `en`; missing/invalid values read as `auto`. English travels with the recording to
start, live pauses, self passes and final requests. It bypasses local and server detection,
including Whisper's idle warm-up, and reports a `fixed` route with no detection attempts.
`/status` reports `language: en`, `languageDetector: none`. Whisper is needed when
Auto-detect OR Voice commands is on. English with Voice commands off downloads/loads only
Cohere; switching to that combination releases Whisper. Enabling either need loads Whisper
while retaining Cohere and cleanup. Voice commands stays on by default and keeps the encoder
available for acoustic matching/calibration; fixed English never invokes its detector, including
warm-up. The worker has no separate fingerprint model cache that can bypass this policy.
Calibration refuses when Voice commands is off. Language, cleanup and Voice commands controls
are locked during recording/transcription. `OPERATOR_UI_LANGUAGE=en` and
`OPERATOR_UI_VOICE_COMMANDS=off` select the smallest-footprint snapshot fixture.

## Settings

Settings → Dictation cleanup → Profanity filter is opt-in (`profanityFilter`, missing/invalid = false).
It requires Qwen and Sentence rewrite; the saved preference survives disabling either.
Known swear words/phrases are removed mechanically before the existing Qwen cleanup call.
A few phrase substitutions preserve grammar/meaning ("bullshit" → "nonsense", "fucked up" →
"messed up"). Qwen returns ordinary text and checks the remaining sentence, with small repairs
and no added politeness. There is no JSON edit protocol or special delivery/error workflow.
If Qwen fails or its edit is rejected, the already filtered text remains and ordinary bounded
cleanup diagnostics record the failure. Final filtering also covers an unavailable Qwen model.
Dictionary spellings already present cannot be reversed by this cleanup mode.

`Text/ProfanityFilter.swift` contains conservative lists for 26 languages, including every
Cohere language. Matching uses the detected/configured language, whole words/phrases (explicit
Japanese/Chinese terms also match compounds), and protects quoted literals, code, paths and
Dictionary names. Unlisted words and languages are left unchanged; lists are not exhaustive.
Do not import broad adult-content blacklists that delete ordinary anatomical words or criticism.
Changing the active mode reloads Qwen's cached prompt; stale load events are ignored. The same
prefix reaches the server without a protocol change. Commands/calibration are unaffected.
Unit formatting still runs afterward. `OPERATOR_PROFANITY_FILTER=1` enables the clean test CLI;
`OPERATOR_UI_PROFANITY_FILTER=on` selects the isolated Settings fixture.

Settings → Dictation cleanup → Abbreviate units is on by default. Enable cleanup gates it;
Sentence rewrite does not. `abbreviateUnits` persists as a Boolean (missing/invalid values use true).
The native coordinator captures it at recording start and formats live and final dictation
after model cleanup/validation. History, transcript uploads and paste share the final text;
model diagnostics keep their original evidence. Commands and calibration stay unchanged.
No new inference, model load, protocol field or cleanup-guard exception is involved.

`UnitSymbols` supports written numbers followed by English technical unit names: bytes and prefixed bits
(decimal prefixes through peta, binary through tebi), milliseconds/microseconds/nanoseconds,
millimeters/centimeters/meters/kilometers (also metre spellings), milligrams/grams/kilograms,
milliliters/liters (also litre spellings), watts/kilowatts/megawatts, volts/millivolts, and
hertz/kilohertz/megahertz/gigahertz. Symbols distinguish `MB`, `Mbit` and `MiB`; kilo uses `k`.
It preserves number spelling, sign, precision and scale; e.g. `3000 gigabytes` → `3000 GB`.
`percent` and `per cent` after a number become `%` without a space (`100%`).
**Number words** (2026-11-05 and 2026-11-08): before a supported unit or percent,
English number words become digits (`UnitSymbols.value`: zero through billions, "a hundred",
"and", hyphens, "point five"). The longest well-formed number that ends at the unit wins, so
"one of the three terabytes" → "one of the 3 TB". "3 TB" keeps its space (fine).
Standalone integer cardinals also become digits, including zero through nine, counting lists
and ordinary quantities: "one, two and three" → `1, 2 and 3`, "three apples" → `3 apples`,
"nineteen" → `19`, "seventy-four" / "seventy four" → `74`, "one hundred and five" → `105`.
Common pronoun and idiomatic uses of standalone "one" stay as words ("one of them", "no one",
"the one", "one by one", "one can try"). These are conservative context guards, not a grammar
model. Article-led standalone phrases ("a hundred times"), malformed runs and spoken decimals
stay as words. Unsupported unit names/rates stay spelled out ("three bits" → `3 bits`,
"three meters per second" → `3 meters per second`).

**Exact K quantities:** outside percentages and technical units, positive round integers divisible
by 1000 use K, without rounding: `200000` / `200,000` / "two hundred thousand" → `200K`.
`200001` and `200,001` keep their exact spelling; "two hundred thousand and one" → `200001`.
Explicit precision (`200000.00`), signs, leading zeroes and scientific notation stay unchanged.
Four-digit year-like values 1000–2999 stay exact; date/identifier labels, adjacent numeric fields,
paths, links, quotes, code and compound identifiers are excluded. Technical quantities keep their
scale (`200000 GB`, `3000 GB`, `200000%`). No M/B shorthand or locale parsing is added.
All outputs use the existing recording-start preference and cleanup gate. Regression and
idempotence checks, including live/final/history/upload/paste and untouched raw recognition/Qwen
evidence, are in `app/Core/Tests/OperatorCoreTests/Dictation/UnitSymbolsTests.swift`.
Bare bits (pieces/tools), common time idioms, compound units/rates, quotes, code spans and identifiers are
outside this pass. No general abbreviation, paraphrase or compression. Headless testing
can turn it off with `--no-unit-symbols`; isolated UI fixtures use
`OPERATOR_UI_ABBREVIATE_UNITS=off`.

**Spoken punctuation**: Settings → Dictation cleanup → Spoken punctuation, on by
default, next to the Profanity filter. `spokenPunctuation` persists as a Boolean (missing/invalid = true);
Enable cleanup gates it, like Abbreviate units, and it is frozen at recording start (`Job.spokenPunctuation`,
`review.spokenPunctuation`). It covers every spoken mark in `UnitSymbols`: "0 dot 5 dot 6" → `0.5.6`,
"feature slash login" → `feature/login`, and `marks`: "5 dash 6" → `5-6`, "base colon 5" → `base:5`,
"3 comma 5" → `3,5`, "foo backslash bar" → `foo\bar`, "my underscore var" → `my_var`. Marks join
only between two tokens and reuse the slash guards plus more prose words ("press the dash key",
"add a comma here", "now dash tomorrow", "hero colon and then", "Yes, dash it"). Off leaves the
words as spoken. Digit runs ("seven five three two" → `7532`) are not punctuation and follow
Abbreviate units. Headless: `--no-spoken-punctuation`; fixtures: `OPERATOR_UI_SPOKEN_PUNCTUATION=off`.
The iPhone's server copy (`format_units`) must match; `server/engine/parity/run.sh` checks it.

Operator has a short Settings page: General (Open at login, the recorded Dictation shortcut, Sounds, Microphone), Screen context, Operator server, Local API (switch and allowed websites), About and Commands. What used to be a choice is fixed, and stored values from older builds are ignored (`App.tsx` view state):

- **Speech:** Cohere Transcribe is the speech model, for dictation and voice commands. Whisper Turbo loads beside it for Auto-detect or enabled Voice commands; the language is detected by default (in doubt: the previous dictation's language, else English). The native Language row now offers Auto-detect or English; no speech model or detector picker. SpeechBrain and S1-mini were removed from the code; old transcripts keep their names.
- **Always on:** paste after dictation, pause (live) transcription, the Dictionary term fix when cleanup is enabled. Native cleanup can be Off or Qwen. Qwen3.5 4B (about 4 GB) runs only on Macs with 16 GB or more (`smallMemory` in `src/defaults.ts`; the `system_info` effect turns it off and unloads it on 8 GB, and setup says why).
- **Always off:** beam search and Whisper's alternatives (Whisper does not transcribe; the worker keeps both for scripts and golden checks), the online planner and the App controls trial (`onlinePlanner`/`controlTrial` constants, code kept). No Advanced group.
- **Memory:** Operator keeps its models loaded until the app quits. No idle unload or setting.
- **Local API:** no token row and no token commands. The token still exists in `control.json` for scripts (`test-api.py`).
- **Sound cues (2026-10-19):** the tones follow the keys. A press of the shortcut sends `warmOutput` from the keyboard thread, so operator-native plays looped silence for 2 s; a recording holds it until 1 s after its stop tone. Bluetooth output (AirPods) otherwise sleeps and took 300–700 ms to wake for each tone. A finishing gesture while recording sends `stopTone` from the keyboard thread (`FastStartGate.finishes`); the later `stop` then plays no second tone. helpers.log notes each stop tone's delay after the key.
- **Paste target (native, 2026-10-13):** `FrontmostPID` rejects nonpositive `NSWorkspace` process IDs and falls back to Accessibility’s focused-application PID. In the build VM, LaunchServices identified TextEdit but returned PID -1, so every paste was rejected before the AX field check. Recording, the paste focus guard and Return after paste use the same resolver; a missing PID or changed focus still prevents sending keys. Test-audio launches log right-Option transitions and recognized gestures in `helpers.log`, off the event-tap thread and without typed text.
- **Paste check** (`native/…/PasteCheck.swift`): before ⌘V operator-native asks Accessibility for the target app's focused element. `noValue` (nothing has keyboard focus) skips the paste: the text stays on the clipboard, "Not pasted". Electron and Chromium apps answer `noValue` after launch until a client asks for their accessibility tree (Conn (Dev), 2026-10-10: every dictation "Not pasted" after a restart): operator-native then sets `AXManualAccessibility` and asks again, and pastes when the app still cannot say; an app that refuses the attribute keeps the skip. Each skip and each paste that did not land goes to helpers.log (`paste <id> skipped: …`, `paste <id> did not land: …`). Otherwise it notes the element's text length (`AXNumberOfCharacters`) and selection (`AXSelectedTextRange`); only when neither answers does it copy the whole `AXValue` for its length (a last resort: on a long document or terminal that copy is slow), with a 0.1 s messaging timeout before ⌘V. After `pasteResult` it reads the same attributes every 25 ms for about 1 s and stops at the first change of either: changed means the paste landed and the clipboard is restored at once (the 1.2 s wait was too slow; the app has read the clipboard once its text changed); readable but unchanged means it did not land, so the transcript stays on the clipboard and operator-native emits `pasteFailed` (React marks the run "Not pasted" after `pasted`). Anything unreadable (many web views) is trusted as before, so it fails open. Not yet checked against real apps (the test Mac's agent shell had no Accessibility access): watch for false "Not pasted" tags in Electron apps and terminals. Pasting over a selection of the same length keeps the length but moves the caret to the end of the pasted text, so the selection change counts it as landed (2026-11-11). An app that leaves the pasted text selected at the same range, with the same length, still reads as not landed.

### Native remote transcription

Settings → Remote transcription defaults to this Mac. The saved server switch and account
survive upgrades. A missing provider means Self-hosted Operator server. Only a recording
authorized for that destination can use the Operator worker socket, including replay,
cleanup and layout. Switching revokes that authorization. Dictionary sync and history
uploads also require the current self-hosted selection.

OpenAI GPT Transcribe uses a separate login Keychain item. The Mac app opens one
fixed-origin Realtime socket per dictation. Only dictation PCM, enabled scoped spellings
and the English preference can go to OpenAI. The independent setup test sends only session
configuration. Never pass the key to helpers. The native relay keeps the original 16 kHz
recording for review and local Cohere fallback. The app selects the mode at the start of each recording
and converts audio to 24 kHz for OpenAI. Standard (default for OpenAI) uses
`gpt-transcribe` and commits distinct turns at Silero pauses and Stop. Live uses
`gpt-live-transcribe` and commits once at Stop. Stream text controls only the pill preview.
Standard shows completed phrases and Live shows provisional words. Both assemble the
final text before local cleanup and paste. The connection test uses the selected model. Run the
OpenAITranscriptionTests with fake sockets. Native Settings fixtures use
OPERATOR_UI_OPENAI=1, key or test. Live checks require a dedicated test key and synthetic speech.

### Self-hosted server settings

- One Address field holds the platform URL. Sign-in supplies the single dictation endpoint through
  the existing `/api/devices/token` response. Legacy `addresses` lists migrate to their first entry;
  the platform, account and Keychain token stay intact. Native connection code never tries a list.
- Test opens a centred DesignKit pop-up sheet with Address, Token, GPU and Dictation now rows.
  Done, Escape and dismissal cancel its independent connection, including a queued start.
- Only confirmed Sign out clears the account. Network errors and 401 responses keep credentials.
  A delayed sign-out response cannot delete a newer token; an old Keychain read cannot restore one.
- Dictionary sync runs at launch, after edits, on connection/reconnection and every ten minutes
  while connected. Failures retry after 2, 4, 8…300 seconds. Its caption shows the last sync or error.
  `scripts/test-server-account.sh` tests the actual app model with a fake clock and transport after
  the Core tests (`OPERATOR_NATIVE_SPM` selects their scratch path).
- `OPERATOR_UI_SERVER_TEST=running|passed|failed` and `OPERATOR_UI_DICTIONARY_SYNC=synced|error`
  are isolated snapshot fixtures; `OPERATOR_SNAPSHOT_FILTER=server` captures both themes.

## Return sends (2026-10-03)

Dictate into a chat and send it in one go. While a dictation records (arming or recording), `escape.rs` also registers Return (36) and keypad Enter (76) as Carbon hot keys (IDs 3 and 4; Escape is 1, the recorded combination 2), so the key never reaches the app early; the passive tap does not count them as "another key" (a held shortcut is not cancelled). The `submit` gesture finishes like a tap and marks the dictation; React sends `paste` with `submit: true`. operator-native presses Return only after the paste: when the paste check sees the field change, or 0.2 s after dispatch when the field cannot be read; never when the paste was skipped or did not land (the text stays on the clipboard), and only while the paste's app is still in front (`submitKey` → Rust `keyboard::return_key`, then `submitted`). Commands finished with Return are just finished. Graduated to Operator the same day; tested on a real Mac: works.

## Product decisions to preserve

- The name is **Operator**, everywhere (no older product name may remain).
  `ProductIdentity.swift` holds the bundle ID, Keychain service, data folder, Local API names and
  device salt. The bundle ID is generated into `app/project.yml`; scripts and the native helper
  read the same source. Operator is free (no payment or licensing in the app).
- Cohere Transcribe is the speech model, with Whisper large-v3 Turbo detecting the language (see Speech stack). Before that Whisper Turbo was Operator's only speech model (Parakeet was removed on 2026-09-30, including the native Core ML engine; the Qwen, Voxtral, Nemotron and Moonshine worker engines were removed the same day). The models prepare at launch in parallel with recording. **They stay loaded until Operator quits**, with or without the Operator server: there is no idle unload and no setting. The former 15-minute "Free memory when idle", its "Resting" / "Memory freed" status and `/status` `idleUnloaded` are removed, and so is the server's "Keep local models loaded" setting. Do not restore the model picker, comparison lab, import, or replay UI unless requested.
- The microphone runs only while recording. An always-on microphone with a rolling buffer (it would save the ~30 ms device start) was considered and declined on 2026-09-30: the mic indicator stays on, it costs power, and it keeps Bluetooth headsets in headset mode. It may fit a separate mode later; do not add it to dictation or command mode.
- Operator supports macOS 27 only (Tauri `minimumSystemVersion`, SwiftPM platform, app Info.plist). Do not add availability branches for older macOS.
- The speech worker is `operator-stt` (`whisper/`, Swift on MLX Swift; see Speech engine below). The maintainer chose it over the Python worker, which was removed on 2026-10-01 (the Speech engine setting went with it; a stored `operator.speechEngine` is ignored; do not bring Python back). Settings → Advanced → **Better word choice (beam search)** (`operator.beamSearch`, off by default) sends `beamSize: 5`.
- The speech engine stays MLX. WhisperKit on the Neural Engine was tried and dropped on 2026-09-30: every Mac must compile the model on first launch (one to two minutes on an M4) and again after each macOS update, and that cannot be shipped precompiled. Do not propose it again.
- Speed over perfect text: dictations are mostly short messages, not essays. The one correction layer is Dictionary decisions: the term fix and the shortlist propose Dictionary words for sound-alike spans, and Qwen3.5 4B decides from the sentence (see Speech stack). Beyond it: no sound-alike word lists, no runner-up rescoring with a language model, no automatic replacements other than "replaced by default" below, no larger speech model. Sound-alike errors were measured as rare; names belong in the Dictionary. Do not propose these again unless the maintainer asks. **Sentence rewrite (graduated 2026-10-09):** Settings → Sentence rewrite (on by default, `operator.rewrite`) makes Qwen rewrite each sentence with the guarded rewrite prompt (`CleanupPrompt.system`, broadened for words that do not fit the sentence, "the maine branch"; CleanupGuard still rejects rephrasing) instead of the Dictionary decisions. React sends `rewrite` with `loadCleanup`; `Cleaner.useRewrite` rebuilds the cleaner. With the Operator server on, the rewrite runs on its GPU (`rewrite` call, greedy) and falls back to this Mac like a decision. Measured on 25 synthetic sentences: decisions 12/25, rewrite 18/25 at about 130 ms (which also measured Claude Haiku 5.5 through Claude Code on the GPU server: 19/25 at about 650 ms). Operator uses this rewrite by default. **Layout pass:** Settings → Paragraphs and lists (shown with Sentence rewrite; `operator.layout`: `off`, `apps` (the default) or `everywhere`, the former switch's true/false read as everywhere/off; `operator.layoutApps`, default Mail and WhatsApp, chosen with the Dictionary's app picker `AppsChooser`; the maintainer: dictations to agents gain nothing from layout, mail and chat do. React sends `layout` with `preparePause` and `transcribe` when the setting covers the recording-start app, `wantsLayout`): with Sentence rewrite and the Operator server ready, a second prompt on the same Qwen (`Text/Layout.swift`, `Server/LayoutPass.swift`, the server's `rewrite` call) lays out the rewritten sentences in paragraphs and lists. After each live-window pass it gets the frozen text (Done, last 40 words), the open block (the current paragraph or list) and the newly finished sentences, and replies with the open block laid out; at the stop it lays out the rest once more. It may only break lines, mark items with "- ", add colons and drop "and"/"or" before a last item (`Layout.sameWords`, else the sentences are appended as they are); paragraphs before the open one freeze, and an open block over 150 words freezes too. On the Operator server when it is on; without it, or when a call fails, on this Mac's Qwen (`Cleaner.layout`, the layout prefix prefilled at load in rewrite mode; 164 ms per call on an M4 Max against about 150 ms on the GPU server, the same scores on the test set), and the stop keeps the layout done so far. Tags inside the rewrite reply were tried first and dropped: each prompt change moved other dictations.
- The app is minimal and monochrome, with the macOS system UI font, in light and dark mode. The main window (840×580, min 700×480) is a sidebar app: a native vibrant sidebar (`windowEffects: sidebar`, transparent window, content painted opaque) with a live status card (state with the waveform beside it, shortcut hint below, permission buttons, Cancel; while the model loads, a sweeping progress bar replaces the waveform and the hint shows the loading message), sections Transcriptions, Commands, Saved commands, Dictionary and Triggers (command sections only while commands are on, counts where useful), and Settings at the bottom (also ⌘,). Each section has a 52-point title bar with its own actions (search for transcriptions, Clear history for commands) and scrolls independently; a hairline appears under the title bar once content scrolls. Settings is one grouped page (General, Dictation cleanup, Screen context, Commands, Operator server, Local API, About); dependent options stay hidden while their switch is off. Blank results are not stored.
- First-run setup (`src/Onboarding.tsx`): a new install without transcripts opens on **Set up** (a sidebar item above Transcriptions) until it is finished or skipped (`operator.onboarded`). Rows: this Mac (Apple silicon via `system_info`; 8 GB gets a memory note; Rosetta is refused), Microphone and Keyboard (Allow plus Open Settings, `open_privacy_settings` with a fixed list of panes), the speech models (required: Cohere Transcribe + Whisper Turbo; sizes from the model list, the determinate download bar; an error shows the worker's plain message and Retry, which loads again), the cleanup model (Qwen3.5 4B with "downloads after the speech model", its own download bar, Ready, or the error with Retry, which sends `loadCleanup` again; on 8 GB Macs "Off on this Mac" and why), then one practice dictation in the chosen shortcut (done when a transcript arrives after setup started). Only the speech model counts for "Start using Operator". It never blocks dictation or the API. Errors shown to users name what to do, never developer commands.
- **Model order:** Whisper and Cohere download first: `load()` sends `loadCleanup` after `load`, and the worker runs them in order. Dictations before the cleanup model is ready are pasted without Dictionary decisions (`unavailable`). Former new-install defaults (`operator.pauseTranscription`, `operator.postProcessing`) are no longer read.
- Settings → **About** (`src/About.tsx`): product, version, commit and build date (`build_info`; `build.rs` sets `OPERATOR_COMMIT`/`OPERATOR_BUILD_DATE`), links to the repository (`open_about_link`, fixed URLs), **Privacy** (`docs/privacy.md`, bundled as text with `?raw` and rendered by a small Markdown subset: paragraphs, `- ` lists, `**bold**`; keep the file to that) and **Third-party notices**, `public/third-party-notices.txt`, generated by `python3 scripts/notices.py` from the curated models and data (Whisper, MLX, Silero VAD, FluidAudio, wordfreq CC BY-SA 4.0 with attribution, stopwords-iso, SpeakoFlow, Rectangle, the Qwen models), the Swift packages, `cargo metadata` and the frontend's npm dependencies. Regenerate it whenever a dependency changes; `bun run test` fails when it is stale. No project license is chosen yet: see `docs/license-decision.md`.
- The user-facing name is **commands** (formerly routines). Code, file names, events and storage keys still say routine (`operator.routines.v1`, `operator.commandHistory.v1`, `src/routines/`); keep them so saved data survives. Write “command” in all UI text and messages.
- **The dictation shortcut is recorded**, default double-tap **right Option**: Record shortcut, then press one modifier alone (any of the nine, sides told apart: double-tap or hold) or a key combination (⌃⌥⇧⌘ plus a key, or F1–F20 alone: press to start and again to finish, or hold to talk); Escape stops recording. Strings: `double:<mod>`, `hold:<mod>`, `press:<combo>`, `hold:<combo>` (combo `control+option+shift+command+key<code>`); The former fixed list's names still parse (`rightOption` = `double:rightOption`, `holdFn` = `hold:fn`). `record_shortcut` (Rust) makes the event tap capture the next keys instead of dictating and emits `shortcut-recorded` (`shortcut`, `error` or `cancelled`); React then sends `set_shortcut`, which refuses Shift alone with a letter, ⌘V (Operator pastes with it), keys every app uses (⌘A/Z/X/C/Q/W/Tab) and combinations macOS will not register; the reason shows under the row. Combinations are Carbon hot keys (`src-tauri/src/hotkey.rs`, ID 2; Escape is ID 1), so the keystroke never reaches the app; they emit `toggle` (press) or `holdStart`/`holdEnd` (hold). fn works only alone. Labels follow the US layout. Real key presses were not tested on the headless test Mac (no keyboard). Briefly press and release **right Option + right Command** together for a command (see Voice commands). Either a single tap of the shortcut key or the command chord finishes. **Escape cancels** recording without transcription or paste; a dictation that has recorded for 20 s or more (`KEEP_CANCELLED_SECONDS`) is transcribed into the history instead, never pasted (2026-10-04: Escape is Operator's in every app while it records, and one press threw away dictations of 5–10 minutes without a trace). Once a cancelled long dictation is transcribing, further UI or API Cancel actions leave it running until the history result arrives. Commands are always dropped. Start and stop have distinct short sound cues.
- Recording feedback is a small passive pill at the bottom center of the screen containing the pointer. It must not take focus. Show only voice bars, without labels, a timer, or a recording dot.
- Recording bars follow the microphone, vary independently, are taller in the center, and taper toward the edges. The user prefers lively movement at normal speaking volume. Do not restore an autonomous traveling wave during recording.
- During transcription, show stationary circular dots with a left-to-right brightness sweep. Only opacity animates. The minimum display time is **250 ms**, independent of transcription/paste latency.
- The Finder app icon uses a white rounded square with black voice bars. Its shared source is `../branding/operator.svg`; regenerate assets with `bash ../scripts/generate-branding.sh`. This is separate from the tray image.
- The menu-bar icon has a solid body and transparent waveform cutouts. It is a macOS template image, so the system adapts its color to the menu bar. A click opens a separate transcription panel just under the icon (360×520). It is not the main window and it is not an AppKit status menu. AppKit opens a status-item menu on every left click when one is attached, which hid the panel, so the tray has no menu. The panel window uses the native `popover` window effect with a 16-point radius (`windowEffects` in both configs); the page stays fully transparent (`:root` included), or square corners show. Its header is a Transcriptions/Commands segmented control plus a single ⋯ pull-down (Open Operator, Settings… ⌘,, Quit Operator ⌘Q), the standard menu-bar-extra pattern; no separate Open/Quit icons. Escape closes an open menu first, otherwise the panel. Escape, a click outside, or another click on the icon closes it.
- Transcript lists (main window and panel) are grouped under Today/Yesterday/weekday/date headers. Clicking a row copies it; the copy glyph morphs into a check and “Copy” becomes “Copied”. Each row shows context captured at recording start: the app icon and name, a browser page title, the detected language when not English, and “Not pasted” when the paste was skipped. The time's tooltip gives words, speech length and processing time. Runs store `appId`, `appName`, `place` and `delivery`; the worker returns the detected `language`. The main list is searchable (⌘F) and highlights matches. Command cards show the app they were given in.
- The Dictionary section is a token editor (comma, Return or paste adds; Backspace removes the last). Storage stays the newline-separated `operator.dictionary` string.
- Dictionary **Export** and **Import** (title bar, also with the switch off) move words between installations and accept older exports. Export writes `{format: "operator-dictionary", version: 1, app, exported, words: [{word, apps?: [{id, name}]}]}` (`dictionaryFile` in `src/dictionary.ts`) through Rust `export_dictionary` (`system.rs`, main window only) to `~/Downloads/<product> Dictionary.json` (` 2`, ` 3`… instead of overwriting) and reveals it in Finder; the first export may make macOS ask for Downloads access. Import is an `<input type=file>` (wry shows the native open panel) and `mergeDictionary`: missing words are appended with their apps, words with apps gain missing apps, nothing is removed, reordered or narrowed (a word for every app stays so), the 300-word limit holds, and the note says "Added 42 words, 3 already there." Other files get "This file is not an Operator dictionary."; a newer version asks to update Operator.
- Local API defaults to **off for new installations** . This user's installation has it **on**. Preserve their saved choice. Web pages get in per approved website (browser tools on `*.test` sites cannot read a token): an allowed list with wildcard patterns, and a prompt that holds the request while it asks (see HTTP API contract). Do not go back to `Access-Control-Allow-Origin: *`.
- Closing the main window hides it; Operator keeps running. Use the transcription panel’s **Open Operator** and **Quit Operator** buttons to reopen or quit.

## Source map

| File | Responsibility |
| --- | --- |
| `src/App.tsx` | React UI, settings, dictation state machine, worker events, API acknowledgements and completion waiters |
| `src/transcripts.ts` | Last 100 transcripts in `operator.runs`, shared with the menu-bar panel |
| `src/history/History.tsx`, `history.html` | Menu-bar transcription panel |
| `src/ui.css`, `src/ui.tsx` | Shared design tokens (light/dark) and UI primitives: Group, Row, Disclosure, Segmented, StatusIcon, Progress |
| `src/styles.css` | Main window layout; imports `ui.css`. The overlay has its own stylesheet |
| `src/models.ts` | The one model entry (`whisper-turbo`, speech slot); `modelSize` from the model list |
| `src/defaults.ts` | Operator's new-install defaults (pause transcription, post-processing by memory) |
| `whisper/Resources/models.json` | The pinned model list: every downloaded file's size, SHA-256 and cache blob name (see Model hosting) |
| `src/postProcessing.ts` | Settings → Post-processing choices, row text, `/status` summary |
| `../server/` (repo root), `src/server.ts`, `whisper/…/Server/` | Operator server (see "Operator server"): the Python GPU service and its Docker files; the Settings group's types and texts; the worker's client and the server-side decisions |
| `src/languages.ts` | Whisper's language list, the Settings choices and language names for transcript tags |
| `src-tauri/src/main.rs` | Worker processes, newline JSON bridge, Tauri commands, tray, window lifecycle, native paste dispatch |
| `src-tauri/src/login_item.rs` | Open at login via `SMAppService.mainApp` (main-window-only commands) |
| `src-tauri/src/history.rs` | Menu-bar panel: a non-activating `NSPanel` (`OperatorMenuPanel`, can become key, closes when it stops being key) that hosts the webview as the overlay does, so it opens over full-screen Spaces without switching Spaces; position and toggle |
| `src-tauri/src/keyboard.rs` | Main-process macOS event tap, right Option gestures, Escape, permissions, Cmd+V events |
| `src-tauri/src/control.rs` | Loopback HTTP server, control.json, admission (Host, token, origin), CORS, routes, request/reply channels |
| `src-tauri/src/origins.rs`, `prompt.rs` | Website approval: entry parsing and matching, the gate (holds requests while asking, session denials, activity); the CFUserNotification prompt |
| `src/ApiToken.tsx`, `src/ApiWebsites.tsx` | Settings → Local API: the token row; the ask switch, allowed list, Add field and recent websites |
| `src/routines/`, `src/App.tsx` | Voice commands: local grammar (`plan.ts`), saved commands, execution, history (see Voice commands) |
| `src-tauri/src/navigation.rs`, `displays.rs`, `voice_urls.rs`, `rooms.rs` | Command inventory: installed apps and aliases, app opening and icons, connected displays, spoken web address candidates, Rooms |
| `src-tauri/src/routine_planner.rs` | Optional online planner for compound commands (off by default) |
| `native/Sources/OperatorNative/main.swift` | Microphone recording, meter samples, pause hints, clipboard/paste safeguards, worker command handling |
| `native/Sources/OperatorNative/Microphone.swift` | CoreAudio input list/change events, input-only AUHAL capture from the chosen input into memory, and the `OPERATOR_TEST_AUDIO` test input |
| `native/Sources/OperatorNative/AudioStream.swift` | Recordings kept in memory per request ID and streamed to the speech worker (fd 3 frames) |
| `native/Sources/OperatorNative/PauseRule.swift`, `PauseVAD.swift`, `native/Models/silero-vad/` | Silero pause detection for pause transcription: chunking, gain and cut rule; the bundled Core ML model on FluidAudio |
| `native/Sources/OperatorNative/Feedback.swift` | Native sound cues and feedback-phase JSON events; no overlay UI |
| `native/Sources/OperatorNative/WindowPlacement.swift`, `AppLifecycle.swift`, `NavigationURL.swift`, `RecordingContext.swift` | Command actions: window placement, close/quit/kill, links and web addresses, recording-start context |
| `src/overlay/Overlay.tsx`, `src/overlay/overlay.css` | Independent React overlay, microphone waveform and processing dots; Vite HMR |
| `src-tauri/src/overlay.rs` | Passive Tauri window positioning/visibility, state snapshots, minimum processing display time |
| `whisper/` | `operator-stt`, the speech worker: `Worker.swift` the request loop, `Download.swift` the model download, `Model/` Whisper on MLX Swift, `LM/` the post-processing model (Qwen on MLX Swift), `Text/` the silence gate, prompt, cleanup and output filters (ported from the former Python worker) plus the post-processing prompt, guard, pipeline and Whisper's alternatives (`Text/Alternatives.swift`); `Resources/` the cleanup rules and vendored word lists |
| `src-tauri/tauri.conf.json` | Bundle resources, app identity, window size, CSP, disabled background throttling |
| `src-tauri/icons/tray.png` | Transparent-cutout menu-bar icon; separate from the app icon |
| `scripts/` | Setup, builds, stable signing/install, smoke and API checks; `publish-models.sh` and `model-manifest.py` (Model hosting) |

The Swift helper's older native engines (Cohere, Apple Speech) and its import command were removed on 2026-10-01 (with the Apple Speech usage strings and Rust's `import_audio`). FluidAudio stays for Silero VAD only; its library still carries the strings of its unused ASR code. Preserve existing model downloads and user recordings.

## Runtime and event flow

1. Rust launches two helpers as needed, in slots `native` (operator-native) and `speech` (`Contents/Resources/operator-stt`; dev: `src-tauri/binaries/operator-stt`, with `OPERATOR_SPEECH_RESOURCES` pointing at `whisper/Resources`). `restart` stops a slot without an `exited` event. Each uses newline-delimited JSON on stdin/stdout. Keep diagnostic text off protocol stdout: operator-stt moves fd 1 to stderr and keeps a duplicate for the protocol. Old transcripts may carry `runtime` (`python`/`swift`) from when there were two engines; it is kept but no longer shown.
2. React coordinates dictation. `ref.current` is authoritative inside long-lived listeners; use `patch()` to update both the ref and rendered state. Avoid stale React closures.
3. A shortcut or HTTP start enters arming immediately, then the native helper records 16 kHz mono 16-bit audio into memory and streams it to the speech worker while that prepares the model (see Recordings in memory). `modelLoading` tracks preparation separately from recording state; `stopAfterArm` handles stop requests while the microphone opens.
   Hotkey fast path (`src-tauri/src/activation.rs`): React publishes `set_activation` (whether it would accept a recording, plus the `record` settings). On a double tap or command chord the event tap sends `record` (`source: "hotkey"`, `gestureAt`) to the helper itself and puts the request ID on the gesture event; React's `start()` adopts that ID instead of sending `record`, or cancels it by ID. The helper shows arming for hotkey records, ignores `record` during a recording, and ignores a `cancel` whose `requestId` is not the current recording. HTTP and UI starts still send `record` from React. Native fast stop (2026-11-11, `GestureRouter`): under the same rule (a published activation snapshot that says the recording is `stoppable`: recording and not quitting), a finishing tap, hold release, toggle, command chord or Return (not for a caller session) writes `stop` to operator-native from the keyboard thread, after the stop tone's cue. The gesture still reaches the coordinator, which updates its state and does not send `stop` again (`stopSent`).
   Activation timing: the helper appends one JSON line per recording to `activation.log` in the app data folder (`~/Library/Application Support/com.nckrtl.operator/`), in ms from the key release (or from reading `record` without a gesture): `read`, `handled`, `prepared`, `opened` (named `fileOpened` before recordings left the disk), `started`, `cue` (overlay state sent), `recordingEvent`, `firstAudio` and `tone` (start tone playing), with `reused`, `device` and `source`. The line is written once the first audio and the tone have both arrived. On an M4 Max MacBook (built-in mic, 2026-09-30) audio arrived about 48 ms after the key release; starting the device took about 32 ms of that. Tones play on their own queue, because `play()` could block the helper for up to 35 ms while the output device woke. It is capped at 256 KB.
4. Native stop ends capture before playing the stop tone, switches feedback to transcribing, and emits `audio` with `samples` (the recording's length; the request ID names it). If the model is not ready, React holds `waitingAudio` in the transcribing state (API `queued: true`). The loaded event dispatches that audio once, preserving the pending request and paste choice; it must not replace an arming/recording/transcribing state with ready. Cancellation and failures clear waiting audio. React sends audio to Whisper with the saved language and dictionary.
5. Match inference results against `pending.requestId`. Cancellation clears pending work; late audio/results must not start another transcription or paste. The native `wantsRecording` guard also covers microphone permission/arming races.
6. For paste, Swift saves the clipboard, copies the transcript, checks that the recording-start app is still frontmost, and emits `pasteKey` with `requestId` at once. A fixed 120 ms wait before a second focus check was removed on 2026-09-30: it had no recorded reason, and other processes read the new clipboard immediately (tested on macOS 27). Rust sends Cmd+V from the trusted main app, acknowledges dispatch to Swift with `pasteResult`, and emits `pasted` or an error with the same ID. React resolves completion waiters only for the matching paste.

Paste safeguards:

- The target PID is captured when recording begins. Operator does not redirect results into another app if focus changes, or paste into itself.
- Skipped or failed paste leaves the transcript on the clipboard for manual paste. Clipboard restoration happens as soon as the paste check sees the focused text change; when the text cannot be read, it is best-effort 1.2 seconds after successful dispatch acknowledgement. Either way only if nothing else changed the clipboard. A paste within that time inherits the saved original (so back-to-back pastes restore the user's clipboard, not the first transcript), and a failed copy writes the saved clipboard back. `PasteClipboard.swift` owns this request-ID-matched restoration. Saving the clipboard before ⌘V waits at most 100 ms (2026-11-11): another thread reads it, text types first, and the paste goes ahead when time runs out. Ordinary contents read in a few ms and come back whole; data an app makes only when read (Office, Figma, large images, Universal Clipboard) once stalled the paste for up to seconds. Then only what was read in time comes back, or, when nothing was, the transcript stays (helpers.log: `clipboard save ran out of 100 ms …`). `scripts/measure-paste-clipboard.swift` times it.
- `pasted` means the native shortcut was dispatched. It cannot prove a target input accepted the text. Keep this distinction in API documentation and user reports.
- Hotkey and normal API recordings follow the paste preference. `/dictate-stop` explicitly requests paste.
- T3's integrated browser previously failed to paste while ordinary browsers worked; the user also could not type manually into that T3 input. Treat that as an unresolved receiving-input/focus issue, not proof that Operator needs another paste mechanism.

## Overlay tuning

Edit **`src/voiceMotion.ts`** for waveform motion, and **`src/overlay/Overlay.tsx`** and **`src/overlay/overlay.css`** for the pill's visuals. They are a separate Vite entry (`overlay.html`), so refreshing this UI does not remount the main dictation coordinator.

- Use `bun run app:dev` for live desktop HMR. For independent layout preview, run `bun run dev` and open `http://127.0.0.1:1420/overlay.html`. Browser-only controls select recording/transcribing/hidden and simulated microphone level; they never record audio.
- The transparent Tauri window is 148 × 68 points, including 12 points of padding around the 124 × 44 pill. It has 19 bars, 2.5 points wide, with 2.5-point gaps.
- Swift emits feedback phases, and microphone power every 20 ms while recording (its meter timer runs only then). Rust caches these and broadcasts `overlay-state`; it does not forward levels on the `worker` channel. The overlay subscribes before fetching `overlay_snapshot`, using revisions to avoid stale state after HMR. The status card's `VoiceBars` subscribes to the same event while recording and writes levels into a ref, so levels never re-render `App`.
- The waveform algorithm lives in `src/voiceMotion.ts` and is shared by the overlay (scale 1) and the main window's status card (`src/VoiceBars.tsx`, scale 0.72, 1.5-point bars) so both move identically; tune it there, not in either view. At rest the card shows a still silhouette with the same gains and taper and runs no animation loop.
- iPhone's `ios/Shared/VoiceMotion.swift` is the motion reference. Mac's pure `VoiceMotion` engine must match it: sample and hold broadband loudness for 40 ms, then apply the same history, `delays`, `gains`, and per-bar attack/release. Both terms in each bar's target use the held sample; letting 20 ms meter updates bypass it makes the Mac jittery. `profile` tapers the edges; never draw frequency bins directly across the row. The energy curve is `min(27, pow(max(0, level - 0.008), 0.55) * 140)`.
- `bash scripts/test-voice-parity.sh` (also in `bun run test`) compiles the production iPhone engine and compares every bar's height and opacity against Mac for speech, silence, band-only keyboard input, phase changes, 60/120 Hz and dropped frames. Change the reference intentionally, then update the Mac port; never tune the ports separately.
- Vite ignores Rust/Swift build output so native compilation does not trigger a stray frontend reload.
- Animation uses requestAnimationFrame. It stops in the hidden phase and on effect cleanup, and pauses while the page is hidden (`document.hidden`). Bars are laid out at full height (29.5 points times the view's scale) and shrunk with `transform: scaleY(var(--s))`; the stylesheets divide the vertical corner radius by `--s` so the ends stay round. No layout runs per frame, and unchanged bars get no style writes. No autonomous recording wave. During processing all dots remain 2.5 points; only opacity sweeps from 0.20 to 0.92 over 1.1 seconds.
- `src-tauri/src/overlay.rs` keeps processing visible for at least 250 ms without delaying paste. A generation counter prevents old dismissal timers hiding a new recording. Cancellation/errors hide immediately.
- Rust hosts the overlay's existing webview in a transparent, borderless, non-activating `NSPanel`, with click-through enabled. Keep the original Tauri window hidden for webview/event ownership; do not reclass it or change the app's activation policy. A normal `NSWindow` does not join other apps' full-screen Spaces. Use `orderFrontRegardless`, a status-bar window level, and `canJoinAllSpaces`, `stationary`, `ignoresCycle`, `fullScreenAuxiliary`, and `canJoinAllApplications`. Position uses AppKit `NSEvent.mouseLocation` and `NSScreen.visibleFrame` directly, 24 points above the cursor monitor's work-area bottom. Do not feed Tauri `cursor_position()` physical pixels to `monitor_from_point()` on macOS: Tao compares that point against unscaled CGDisplayBounds, which can miss Retina displays and leave the overlay at its default position.
- `gui-run bash scripts/test-overlay-spaces.sh` briefly opens a disposable full-screen app and checks WindowServer visibility in normal and full-screen Spaces, focus retention, and the transition back. It reads the production collection behavior and restores the previous foreground app.
- `macOSPrivateApi` / the matching Tauri feature enable transparent webviews on macOS; this can affect future Mac App Store distribution. The current local signed build supports it.
- Swift still owns recording, sound cues and clipboard preparation. It no longer creates an NSPanel. Changing sounds/audio still requires Swift compilation; changing overlay CSS/animation does not.

## HTTP API contract

Settings → Local API contains an **Allowed websites** disclosure, collapsed by default.
Expand it to view, add or remove allowed entries. The Add website editor is first, above the
existing entries. The allowlist policy and storage are unchanged.
Recent websites stays visible separately. `OPERATOR_UI_EXPAND=websites` opens the isolated UI fixture.


Bind only `127.0.0.1`, on port `12321` (`control::PORT`) unless Settings → Local API → **Port** chose another (a fixed address tools can rely on; 1024–65535, saved as `port` in `control.json`, absent for the default). `set_control_port` binds the new port first (a port in use changes nothing and says so), then moves the running listener; the Host check follows the chosen port; `control_status` reports `url`, `port` and `defaultPort`; `scripts/test-api.py` reads the port from `control.json`. A custom `operator://` URL was considered and declined (2026-10-03): it cannot POST or answer, cannot tell which website opened it, and would take focus from the page. The Settings toggle creates/closes the listener. `control.json` in Tauri's app config directory (`~/Library/Application Support/com.nckrtl.operator/control.json`) holds `enabled`, `token`, `allowedOrigins` (canonical entries) and `askOrigins`; `control::persist` rewrites it whole, atomically, mode 0600, one writer at a time. Files from older builds lack fields and get defaults (no token: a new one; no list: empty; asking on).

Admission (`control::admit`, after the Host check, before routing):

- **No `Origin` header** (scripts, curl, Shortcuts): the install's token, `Authorization: Bearer <token>` or `X-Operator-Token: <token>`, compared in constant time; otherwise `401`. The token (32 random bytes, hex) is created on first launch, also for installs from before it. Settings does not display the token. `scripts/test-api.py` reads it from `control.json`.
- **A valid token** admits a request whatever its origin (activity outcome `token`).
- **`Origin` header, no token** (web pages; preflights never carry the token): `origins::Gate::admit`. Allowed when an entry matches. Entries (`origins::Entry`): exact origins (`http://myapp.test:8000`; no port means the scheme's default), hosts (`myapp.test[:port]`, http and https, any port unless given) and leading-wildcard patterns (`*.test`, `https://*.abc.test:8443`; any depth below, never the suffix itself; scheme and port optional). Refused: `*`, `null`, paths, non-http(s) schemes, non-leading wildcards and IP wildcards. A wildcard may sit on any domain ending, `*.corp` and `*.com` included (entries are added by hand, so the user decides; do not restore a suffix filter). The suffix lists only decide which "Allow all of <site>" the prompt offers. Origins that are `null` or not http(s) are refused without a prompt (`origin_not_allowed`), as are unknown routes and wrong methods from unlisted websites, and preflights asking for other methods or headers.
- **Unknown origin, asking on** (`askOrigins`, the default; Settings switch "Ask when a website wants access"): the request (a preflight too) waits up to 60 s while the website prompt asks (`WebsitePrompt`, `app/App/Panels/WebsitePromptPanel.swift`): Operator's app icon, the host, "wants to <action>" (from route and method), the full origin in a quiet line, then **Deny** (`.kitSecondary`) and **Always allow** (`.kitPrimary`, adds the exact origin) side by side, and a quiet **Allow all of <site>** link under them when `origins::site` finds a domain above the public suffix (`foo.abc.test` → adds `abc.test` and `*.abc.test`; never a TLD-wide pattern, which only Settings can add; none for `localhost` or IPs). The × at the top right, Escape (only after a click gave the panel focus), the timeout and turning the API off all answer "no answer". One prompt at a time (`Gate.open`): requests from its origin join it, other unknown origins get `403` at once. Deny remembers the origin and its site until Operator quits. No answer: `approval_timed_out`. Asking off: unknown origins get `403` at once.
- **The prompt window (the old CFUserNotification alert was "super ugly"):** a DesignKit approval pop-up after Vault's request panels (`kitPopupSurface()`, `KitPopupCloseButton`, 360 wide, `KitTheme.neutral`), in a titled, non-activating `NSPanel` at `FloatingPanel.level` with `FloatingPanel.collectionBehavior`, so it shows above other apps' windows and full-screen Spaces without activating Operator (an NSAlert or ordinary window needs Operator active, which macOS may refuse while the browser is frontmost, and would leave the full-screen Space). It opens where Vault's panels open (centred, a third of the free height above it) on the screen under the pointer, fades in over 100 ms and closes at once. It never becomes key on its own and has no default or cancel shortcut, so Return, Space or Escape typed in the browser cannot answer it; a click makes it key (still without activating Operator), and the first click acts. Clicks on its answers count only 600 ms after it appears, so a click meant for the page cannot land on a button that appeared under the pointer. The request waits on a main-actor callback; the main thread never blocks. The icon is the bundle's `icon.icns` clipped to the system icon shape (`NSWorkspace.icon(forFile:)` returns the bare white square in dark mode). Snapshots: `OPERATOR_UI_WEBSITE_PROMPT=default|long|local` (`run-native.sh --snapshots`, `15b-website-prompt-*`). Checked live in the build VM on 2026-11-11 in light and dark: over another app's window and a full-screen Space, the other app stays frontmost and keeps its keyboard, Return/Space/Escape typed there do not answer, each answer, the ×, Escape after a click, the timeout and turning the API off.
- **Test hook (debug builds and `--features test-hooks` only; shipped builds ignore it):** `OPERATOR_TEST_PROMPT=allow|site|deny` answers prompts after 0.5 s without showing the prompt (end-to-end tests with `open --env`; a local process that can set it can also edit `control.json`).
- Refusals are `403` JSON `{"error", "origin", "message"}` (`origin_not_allowed`, `origin_denied`, `approval_timed_out`) and name the origin in `Access-Control-Allow-Origin` (not for `null`), so a page can read them; a refused preflight stays a network error to the page.
- Activity: per origin (at most 30, in memory) the last outcome (allowed, token, waiting, denied, blocked), count, time and action; Settings polls `control_origins` every 2 s. Settings commands: `add_control_origin` (returns the canonical entry or the validation message), `remove_control_origin`, `set_control_ask`.

| Request | Behavior |
| --- | --- |
| `GET /status` | Current state/model, live microphone/keyboard readiness; no transcript |
| `POST /dictate` | Toggle recording; normally returns `202` after UI acknowledgement |
| `POST /dictate/start` | Start; repeated start while active returns `200` unchanged |
| `POST /dictate/stop` | Stop asynchronously; respects the recording's paste preference |
| `POST /dictate-stop` | Stop or join active transcription, force paste, wait for transcription plus native paste dispatch |
| `POST /dictate/start`, `/dictate/stop`, `/dictate/cancel` with `{"session": id}` | Caller session: never pastes; the stop waits and answers `{status, session, text}`. See README "Caller sessions" and `DictationCoordinator+Sessions.swift` |
| `POST /dictate/wait` with `{"session": id}` | Answers as the session's stop does, without stopping it, so the caller learns that the shortcut or its next start ended the session (2026-10-28: Conn's annotation box kept "recording" after the shortcut stopped it) |
| `POST /dictate/cancel` | Cancel the active recording, never paste (Escape's path, so a long dictation still goes to the history); `202`, or `200` unchanged when nothing runs. `/status` has `cancelledAt` (ms since 1970, or null) for the last cancellation. Annotator uses both (2026-10-12: it called the route before Operator had it and showed "404 Unknown route") |

`/dictate-stop` is **not just an alias** for `/dictate/stop`:

- `200`: `status: complete`, `transcribed: true`, `pasted: true`, after the matching paste event.
- `409`: no active dictation, cancellation, or skipped paste (for example changed focus).
- `422`: no speech detected.
- `500`: worker or paste failure.
- `504`: completion timeout (frontend 119 seconds; server 120 seconds). A timeout does not guarantee that the underlying operation was cancelled.

Normal commands have a 3-second UI acknowledgement deadline. Completion requests run concurrently so `/status` and other requests remain responsive; the server caps concurrent handlers at 32. Keep inference out of the HTTP handler. React's `completionWaiters` and `pastePending` implement the completion side of the protocol.

CORS: admitted requests from a website name its origin in `Access-Control-Allow-Origin` (never `*`) with GET/POST/OPTIONS, the Content-Type, Authorization and X-Operator-Token headers, and `Access-Control-Allow-Private-Network: true`; every response carries `Vary: Origin, ...`. No cookies/credentials. Host must be localhost or 127.0.0.1 with the product's port. Bodies are empty or strict JSON with optional boolean `paste`, bounded to 1024 bytes; streaming bodies are rejected. Browser local-network permission/CSP can still block a request. Use `credentials: "omit"`.

Keep `backgroundThrottling: "disabled"` for the main window: request acknowledgement passes through its webview even while the window is hidden. The overlay keeps it too. The menu-bar panel also keeps it: it runs no timers or animation while hidden, so suspending it would save nothing, and a suspended panel showing fresh transcripts on open was not verified. The server blocks on `recv()`; turning the API off unblocks it. tiny_http ends its accept loop on its first accept error, so `control.rs` binds the address again by itself (every 200 ms until it works or the API is off). Model preparation happens at launch to reduce first-recording delay. Do not confuse fast HTTP acknowledgement with recording readiness or transcription completion.

## Storage and dictionary

- App data: `~/Library/Application Support/com.nckrtl.operator/`.
- Weights: `models/`. New native Mac dictations retain audio in `state/transcription-archive` (2026-11-04); `recordings/` holds only older builds' WAVs and imported copies, which native startup removes after seven days (the folder too, once empty). Remove that purge after 2026-10-08, when the last pre-2026-10-01 WAVs are gone. Imports are read from their own path.
- Model cache: `models/huggingface/hub/models--mlx-community--whisper-large-v3-turbo-asr-fp16` (Hugging Face layout; operator-stt downloads it on first load). `~/Library/Application Support/Operator/runtime` is the former Python runtime (1.3 GB); Operator no longer uses it.
- Legacy webview localStorage retains the `operator.*` schema. Fixed speech defaults ignore old model,
  detector and term-fix choices. `operator.runs` holds the last 100 transcripts and cleanup evidence.
  Native Operator imports these into its state files once. Keep legacy keys and data readable.
- Dictionary words live in `operator.dictionary` (comma/newline separated, deduplicated, 80 characters per word, at most 300 stored). `operator.dictionaryApps` tags words with app bundle IDs (`{names, words: {lowercase word: [appId]}}`); an untagged word is used in all apps. Older builds ignore the tags and treat every word as global. Logic is in `src/dictionary.ts` (tests: `scripts/dictionary.test.ts`). A recording starts with the global words; the `recording` event's `navigationContext.appId` then selects that app's words first, then the global words, up to the 300 stored (with Cohere they only feed the term fix and Qwen's sound-alike shortlist; Whisper's prompt still takes only what fits its 223-token budget, and the worker's Whisper word list keeps its 50 cap). Words of other apps never reach a recording, so sound-alike words scoped to different apps never compete. The editor shows each word with up to three app icons (rounded squares; the third becomes "+N" beyond three apps); no icons means every app. Clicking a word opens a popover to rename it (the name at the top is a field; saved on Enter, blur or close; it keeps its place and apps; a name another word has is refused, `renameTerm`), add or remove apps, make it global, or delete it. A filter shows all words, every-app words, or one app's words with counts; words added under an app filter get that app. Removing the last app from a word in the popover makes it global; removing it from an app filter with Backspace deletes it. Browsers are one app each (no per-site words). Whisper receives the words folded into its initial prompt, respecting the 223-token budget and whole terms. These are hints, not forced replacements or numerical weights. Keep user terms and preferences intact.

## Shipping

Build and test the Apple apps in a dedicated macOS build VM, not on the Mac you use day to day.
Never reset the VM or take snapshots for this workflow. Your everyday Mac only receives a tested,
signed app through `scripts/install.sh`.

From the repository root in the VM:

```sh
git pull --rebase
git -C ../design-kit pull --ff-only    # first time: clone DesignKit next to this checkout (see "DesignKit")
OPERATOR_BUILD_VM=$(scutil --get LocalHostName) bash mac/scripts/vm-build.sh
                                       # tests, both helpers, Release app, keychain unlock, signing and bundle check
```

Set `OPERATOR_SIGNING_IDENTITY` to your Developer ID Application identity (see `scripts/signing.sh`).
The VM's Developer ID key can live in a separate keychain such as
`~/Library/Keychains/signing.keychain-db` whose key partition list allows codesign and that has no
lock timeout. `vm-build.sh` unlocks it when a local password file exists, both before the build and
immediately before signing. If unlock fails, it locks and unlocks again to clear stale
keychain-service state. It passes the explicit keychain to `codesign` through
`OPERATOR_SIGNING_KEYCHAIN`. For manual signing:

```sh
keychain="$HOME/Library/Keychains/signing.keychain-db"
security unlock-keychain "$keychain"
export OPERATOR_SIGNING_KEYCHAIN="$keychain"
bash mac/scripts/test-native.sh
bash mac/scripts/build-native-app.sh
(cd mac && bash scripts/sign-app.sh --hardened --entitlements app/Resources/Operator.entitlements build/native/Operator.app)
bash mac/scripts/check-native-bundle.sh mac/build/native/Operator.app
```

Never print or commit a keychain password. Do not change signing identities between builds:
macOS ties Operator's permissions to the identity.

Full Xcode 27 and XcodeGen are required. Install missing XcodeGen, Bun or Rust with Homebrew;
do not reinstall tools that already work. Under Xcode 27.3 the pinned MLX Swift 0.32.2 needs the 27.2 SDK:
run `scripts/build-whisper.sh` with `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX27.2.sdk`.
The Xcode app build uses the 27.3 SDK. `cohere-kernels.metallib` and `gemma-kernels.metallib` need
Xcode's Metal Toolchain component: install it with `xcodebuild -downloadComponent MetalToolchain`.
`scripts/generate-native-project.sh` links the existing DesignKit checkout into this worktree
(`OPERATOR_DESIGNKIT_PATH`, else the sibling checkout `../design-kit`). The native app is `app/` (SwiftUI
and AppKit), with logic in `app/Core/`; the Tauri implementation remains for reference.
The native build does not need Bun or Rust. There is one native Operator product.

Test the signed app at `~/Applications/Operator.app` in the VM's desktop session. Preserve the old
VM app as a backup, quit it while idle, and copy the signed build with `ditto`. Grant Operator
Accessibility, Input Monitoring and Microphone in System Settings. Launch through LaunchServices,
not the executable, so macOS attributes permissions to Operator. To use a known spoken WAV:

```sh
open -n ~/Applications/Operator.app --env OPERATOR_TEST_AUDIO=/absolute/path/to/speech.wav
```

`HelperConfiguration` passes `OPERATOR_TEST_AUDIO` to the native helper, which streams the file
in real time instead of opening a microphone. It does not fake inference or paste. Wait for the
models, focus TextEdit, double-tap right Option, let the WAV finish, and tap right Option once.
Confirm the text actually appears. Check Escape cancellation, the recording pill, the menu-bar
panel and `bash scripts/test-status-contract.sh 12321` (enable Local API in Settings first).
Capture and inspect screenshots. Check `codesign --verify --deep --strict` again after model
loading. Quit the test launch and reopen without `OPERATOR_TEST_AUDIO` when finished.
An API-only recording or a UI demo does not prove the real shortcut or paste.

`bash scripts/vm-build.sh` runs the tests, builds both helpers and the Release app, signs and
checks `build/vm/Operator.app`, and packages `Operator-<commit>.zip` in the VM's shared folder
(`OPERATOR_VM_SHARE`). It refuses dirty checkouts (including DesignKit);
`OPERATOR_ALLOW_DIRTY=1` permits an explicitly marked test build. Do the desktop checks on the
exact packaged build before installing it on your everyday Mac. No automatic installation or VM
reset occurs.

On the Mac that should receive the build, from the repository root:

```sh
OPERATOR_INSTALL_HOST=$(scutil --get LocalHostName) bash mac/scripts/install.sh /absolute/path/to/Operator-<commit>.zip
# Or omit the path to use the newest zip in OPERATOR_VM_SHARE.
```

The installer never builds. It verifies the bundle and Developer ID signature, and requires the
same designated requirement as the installed app. It refuses an active dictation, quits Operator,
backs up the old app under `~/Backups/operator/`, verifies a staged copy, installs at
`~/Applications/Operator.app`, launches it and reports model readiness and missing permissions.
It runs only on the Mac named by `OPERATOR_INSTALL_HOST`. `--force` only permits quitting when the Local API is unreachable;
it never bypasses a busy status or signature checks. `--restore <backup.zip>` accepts an older
bundle layout but retains signature and designated-requirement checks. No host install is part
of a VM test.

## Legacy Tauri build and validation

Work from the Mac app's folder (`mac/`; the repository root holds the monorepo, see ../AGENTS.md). Check repository state before assuming Git is initialized. Do not edit generated `dist/`, `native/.build/`, `src-tauri/target/`, or installed bundle contents as the source of truth.

Every build below produces Operator. `bun run app:dev` starts native Operator; `bun run dev` previews the retained Tauri frontend in a browser.

```sh
bun run setup       # Initial setup only: installs dependencies, builds the helpers
bun run build       # TypeScript + Vite production build
bun run native:build # Swift release helper and resources, then operator-stt + mlx.metallib (scripts/build-whisper.sh)
bun run test        # Rust, speech worker golden checks, coordinator/routine and Swift checks
bun run app:dev     # Native Debug build and launch; app is an alias
bun run app:build   # scripts/build-app.sh: native + frontend + Rust + release .app
bun run app:install # Host-only installer for the VM-built native app; never builds
bash scripts/sign-app.sh [--hardened] <app> [identity]  # Inside-out signing; vm-build.sh uses it
bash scripts/release.sh [--identity <Developer ID>] [--profile operator-notary] [--skip-build]  # Operator for distribution
```

`scripts/release.sh` builds Operator, checks its contents, signs it inside out with the Developer ID and the hardened runtime (entitlement: audio input only; WebKit, MLX with its prebuilt metallib and Core ML need nothing more), notarizes and staples the app, packages a DMG (with an Applications link) that it signs, notarizes and staples too, and checks both with `spctl` and a quarantined copy of each (plus `syspolicy_check distribution`). Output and notary logs: `release/<version>-<commit>/` (gitignored). First run on 2026-10-01: both submissions Accepted with no issues, all Gatekeeper checks passed, DMG 85 MB. Native installs use the same Developer ID and the Shipping workflow above.

### Prefer fast development iteration

- `bun run app:dev` uses `scripts/run-native.sh`; pass a page for a storage-isolated demo.
- `bun run dev` is the retained Tauri browser preview with hot reload. It does not validate
  microphone, global shortcuts, inference or Tauri commands.
- Use `scripts/build-native.sh` and `scripts/build-whisper.sh` after helper changes.
- Native build and test outputs default to the ignored `build/` folder. Do not build in `/tmp`.
- Live builds share Operator's identity and data. Stop the installed app while idle before a
  live check; demo and snapshot modes are isolated. Install only when the maintainer asks.

For a user-facing app change, a successful build is not delivery. Install and launch the actual updated app when appropriate, then verify its live behavior. `app:install` does **not** safely stop an active dictation for you:

1. Check `GET /status` if the API is enabled. If disabled, inspect the app. Wait for active recording/transcription to finish; the user often dictates while agents work.
2. Quit the app normally, then install. Close-window only hides the app. Avoid leaving a debug/build copy running with the same bundle ID.
3. Reopen **`~/Applications/Operator.app`**, not the raw build bundle. Check loaded model, API setting, microphone and keyboard permissions. Use the tray to show a hidden window.
4. For UI work, inspect the installed main window and validate native feedback in the real recording workflow. The overlay is a separate Tauri window titled `Operator recording indicator`; inspect it as well as the main window. State what was actually verified; do not claim to have seen/heard feedback from successful playback logs alone.

If using computer-use tools, app inspection can relaunch a quit app. Do not query its UI between quitting and replacing the bundle. Follow the active session's tool rules for UI interactions.

### Signing and macOS permissions: important

Repeated ad-hoc installs previously broke keyboard permissions even while System Settings showed Operator enabled. TCC had stored a requirement tied to an old code hash.

- Permission tests launch through `scripts/OperatorLauncher.swift` (NSWorkspace/LaunchServices),
  selected by `scripts/run-native.sh --launcher`. Direct execution can inherit the host's TCC identity.
- Installed bundle ID: `com.nckrtl.operator`; helper ID: `com.nckrtl.operator.native`.
  Historical app identities remain excluded as paste destinations.
- Sign with one identity everywhere: **Developer ID Application identity**, set once through `OPERATOR_SIGNING_IDENTITY` in `scripts/signing.sh` (it replaced the per-machine `LOCAL_SIGNING_IDENTITY` and "the maintainer Local Code Signing", which made builds differ by Mac and reset permissions). macOS keeps permissions for the bundle ID signed by a Developer ID of that team, so builds from any Mac and a renewed certificate keep them; any other identity resets them. Each build Mac imports the certificate with its private key (a .p12 from Keychain Access); `require_signing_identity` stops a build without it, and `sign-app.sh` refuses another identity. Release builds (`release.sh`) use the same identity. `scripts/sign-app.sh` signs inside out: `operator-native` (identifier `com.nckrtl.operator.native`, audio-input entitlement), `operator-stt` (`com.nckrtl.operator.whisper`), then the app; `mlx.metallib`, the `.mlmodelc` and other resources are data sealed by the app. `--hardened` adds the hardened runtime and a timestamp, the notarization path. Its trust is limited to code signing, not TLS.
- Do not replace this identity, change the bundle ID, or install an ad-hoc-signed release casually. `build-native.sh` ad-hoc-signs an intermediate helper; that is not the final application installation workflow.
- Verify final signing with `codesign --verify --deep --strict ~/Applications/Operator.app`. Inspect its requirement with `codesign -dr - ~/Applications/Operator.app`. See `docs/signing-proof.txt` for the earlier continuity check.
- The Rust event tap can listen with Accessibility or Input Monitoring access; paste requires Accessibility. It retries after permission changes: without permission it checks every 2 seconds; a healthy tap rechecks every 30 seconds, and `keyboard::status()` (window focus, `GET /status`) wakes it at once when permission is gone. Do not return to a 1-second poll. Keycodes: right Option 61, left Option 58, right Command 54, fn 63, Escape 53. React publishes the shortcut with `set_shortcut`; `keyboard::Gesture` tells keys apart by their device-dependent flag bits (generic masks only when no side bit is set) and counts any other modifier as "not standalone". Standalone taps must be under 500 ms, with double taps under 350 ms apart. A hold starts after `HOLD_DELAY` (300 ms) of a standalone press (a timer thread checks the press generation), emits `holdStart` (the fast path records like a double tap), `holdEnd` on release and `holdCancel` when another key or modifier arrives; a shorter press is a `single` tap. Chords must not trigger recording; the chord's keys never count as taps of the other chord key. Physical fn/Globe delivery to the passive tap was not tested on hardware (the headless test Mac has no keyboard attached). The tap observes without consuming events.
- During arming/recording and command-mode transcription, planning, and execution, `src-tauri/src/escape.rs` registers plain Escape with Carbon on the main thread. The system shortcut reserves the key for cancellation; ending capture unregisters it only when no command work remains. The passive event tap only emits Escape when the shortcut is not registered; the local webview remains a fallback. React guards duplicate cancellation and late results. `/status` exposes `keyboard.escapeShortcut.registered` and `.error`. Secure Input can block passive key events; shortcut registration alone is not proof of physical delivery under Secure Input. Verify real Escape in the focused app. Do not disable OS protections, reset permissions, or quit the user's host app as a workaround.
- Run the final signing check after launch and model loading, not only right after installation, to catch resource changes at runtime.
- Do not reset TCC as a routine update step. If access actually fails, check the installed path, signing requirement, `/status`, and TCC logs first. Old-entry removal/re-add or an app-scoped TCC reset is a recovery action, not a prerequisite for every build. macOS approvals must be completed by the user where required.

### Tests and evidence

Choose checks appropriate to the change; a documentation-only edit needs no app rebuild.

- `bash scripts/check-product.sh <app>` checks the retained Tauri Operator identity, speech and command paths. Native bundles use `check-native-bundle.sh`.
- End to end without a microphone or touching an installed app's data: `open -n <app> --env HOME=<scratch> --env CFFIXED_USER_HOME=<scratch> --env OPERATOR_TEST_AUDIO=<wav>` with `<scratch>/Library/Application Support/<bundle id>/models` linked to the real models (a `control.json` with `{"enabled":true}` turns the API on and gets a token at launch). Transcripts land in the scratch WebKit storage. Checked this way on 2026-10-01 (notarized Operator and Operator Dev side by side): token 401/200, `test-api.py --record`, killing each helper idle and mid-recording, the crash-loop give-up, and the idle unload/reload that has since been removed.
- UI screenshots without a GUI session: serve the real UI with mocked Tauri modules through Vite and capture it with headless Chrome (`--headless=new --virtual-time-budget=1500 --screenshot`); a headless agent shell has no Screen Recording permission for `screencapture`.
- Model downloads and publishing: `whisper/scripts/download_check.py` and `scripts/test-publish-models.py` (both in `bun run test`; see Model hosting). End to end with a stand-in bucket: build with `MODEL_BASE_URL=http://127.0.0.1:<port>`, serve `models/<repo>/<revision>/<file>` from a local Hugging Face cache, and launch with a scratch `HOME` without linked models.
- `python3 scripts/test-api.py`: read-only/rejection/CORS checks against the running app; origin checks that never open the prompt (token + origin, `null`, unknown routes, bad preflights). `--allowed <origin>`/`--refused <origin>` check listed and refused websites, `--home <scratch>` reads a scratch install's `control.json`. It does not initiate recording by default.
- Website approval end to end: launch with `--env OPERATOR_TEST_PROMPT=allow` (or `site`, `deny`) and curl with `-H 'Origin: http://tool.test'`; the request waits about 0.5 s, then gets its answer, and `control.json` shows the new entry.
- `python3 scripts/test-api.py --record`: microphone/inference integration test, saves a test transcript, uses no-paste recording. Run only when idle and when a test recording is appropriate.
- `python3 scripts/smoke.py --dictionary Americans country`: operator-stt on a public sample; may download weights.
- Do not send stop/toggle requests merely to measure latency while the user may be recording. Even an apparently harmless stop test can end their session if they started between checks.
- For completion-route changes, verify success and failure semantics, request-ID matching, no premature `200`, and responsiveness of `/status` while waiting. A skipped paste must not be reported as success.
- For cancellation changes, check arming and late-result races as well as ordinary recording. Never let cancelled audio restart work or paste.
- Report source/build/install/runtime verification separately. Preserve user data and working permissions. Keep final reports brief and concrete.

### Design system

`src/ui.css` holds shared tokens (colors, radii, shadows, light/dark) and primitives; `src/ui.tsx` provides `Group`, `Row`, `Disclosure`, `Segmented` and `StatusIcon`. The main window (`styles.css`) and menu-bar panel (`history/history.css`) import it. Follow macOS grouped-settings structure: a section title, an inset rounded group, rows with text on the left and the control (switch, pop-up, button) on the right, hairline separators, and an optional group footer. Disclosures use the drawn chevron, never native markers or unicode arrows; statuses use `StatusIcon`, never ✓/×/■ characters. Selects are styled pop-up buttons with a drawn chevron so WebKit and Chromium previews match. Keep controls as direct children of `Row` so the coordinator tests can find them by `aria-label`. Full-width rows (transcript entries, sidebar items, card, step, diagnostic and disclosure summaries) use an inset focus ring; other controls keep the 3 px outer ring, and every container leaves at least that much room. This was verified by measuring every focusable element against its clipping ancestors in all sections, at 840×580 and at the 700×480 minimum.

### Main-window layout

The main window keeps native decorations and traffic lights (`decorations: true`, `titleBarStyle: "Overlay"`, `hiddenTitle: true`) with `trafficLightPosition` `{x: 20, y: 28}` so the buttons center on the 52-point title bar (Tauri places their top at y − 10, measured through Accessibility) and is transparent only so the sidebar can show the native material; `html.tauri` marks the runtime and the browser preview paints a solid sidebar instead. The sidebar's top 42 points and each content title bar are Tauri drag regions (the 14-point sidebar gap puts the status card's top at 56 points, level with the first content element; card text and sidebar icons share a 20-point left edge) (every title element carries `data-tauri-drag-region`). Section switches are instant by design. Each section renders inside an error boundary (`SectionBoundary`), so a render error shows a notice and never unmounts `App`. Window permissions are per window (`src-tauri/capabilities/`): main gets events, dragging and double-click zoom; the menu-bar panel events and `hide`; the overlay events only; the CSP has no `asset:`. Keep the dictation coordinator mounted: sections are view state inside `App`, never separate windows or routes. Keep controls such as “Cancel”, the “Settings” nav item and settings switches rendered directly in `App` so the coordinator tests can find them by `aria-label`.

The history panel alone is borderless, with the native popover material and a transparent page. Both transcript lists hide their scrollbars while retaining vertical scrolling. Scroll areas keep inner padding so hover fills, focus rings and card shadows are never clipped; horizontal overflow stays hidden and long words wrap.

### Motion

Motion follows the animations.dev guidance: ease-out (`--ease-out`, ease-out-quint) for anything entering or responding to input, durations `--fast` 120 ms / `--base` 180 ms / `--slow` 240 ms, only transform, opacity and filter animate, nothing scales from zero, pop-ups grow from their trigger (`transform-origin`), and frequent actions stay instant. Current uses: buttons press to 0.97; switches ease their knob; the copy glyph morphs into a check with a 2 px blur bridge; the segmented indicator slides; menus grow in and fade out faster; disclosure content settles in from 4 px above; newly arrived transcripts slide in once; dictionary tokens pop in; Sync spins while working. `prefers-reduced-motion` reduces all of it to near-instant. Do not add decorative motion to section switches, hovers or list scrolling.

### Whisper decoding safeguards

Whisper uses temperature zero without random fallback and does not condition later windows on previous decoded text. In detect mode `Model/Transcriber.swift` encodes the first window, detects the language from those features and reuses them to decode, so every 30-second window is encoded once; the decode also reuses detection's cross-attention keys and values (2026-11-11, bit-identical, `whisper/scripts/model_exactness_check.py`). MLX's fused attention kernel for the encoder was tried on 2026-09-30 (about 60 ms faster per window) and rejected: it changed the text of a 38-second clip. This avoids reproduced invented tails on recordings just over 30 seconds. A window whose last timestamp is 0 moves on by its full length, so a window cannot be decoded forever. Each request still uses only its own audio and dictionary hints. `Text/WhisperOutput.swift` rejects segments starting beyond the audio duration, plus low-confidence segments (average log probability below -1) ending more than 0.5 seconds beyond it. Uncertain speech within the recording is retained. This may omit a low-confidence final phrase with badly estimated timestamps; it is not a general guarantee against hallucinations.

Noise-only audio is never sent to any speech model. `Text/SpeechActivity.swift` counts 20 ms frames more than 3× above the clip's own noise floor (10th-percentile frame level, minimum -60 dBFS) and needs at least 0.15 seconds of them. With dictionary or screen-context hints, Whisper decoding room noise alone looped on hint words or invented phrases such as "and the other side of the screen"; this reached history when pause transcription decoded the silent tail after a pause. The gate also covers near-silent accidental recordings. Speech at or below the noise level may be dropped. As a backstop, `collapse_loops` keeps one copy of a phrase repeated four or more times in a row (at least eight words in total), including a final partial copy. Short emphasis such as "no no no no" is unchanged.

## Speech engine

The delivery-bundle check runs the packaged worker through the native supervisor with isolated
storage, checks its real process name and no-model JSON replies, then shuts it down. It starts
no UI or microphone and downloads no weights:

```sh
OPERATOR_TEST_STT_APP=/absolute/Operator.app swift test --package-path app/Core \
  --scratch-path build/stt-check --jobs 4 --filter packagedSpeechWorker
```

`operator-stt` (`whisper/`, SwiftPM, mlx-swift 0.32.2) is the speech worker. Actions: `ping`, `load`, `unload`, `transcribe`, `preparePause`, `prepareSpeech`, `discardPauses`, `loadCleanup`, `unloadCleanup`, `prepareCleanup`, `prepareTail`; events `online`, `progress`, `loaded`, `unloaded`, `result`, `pauseReady`, `error`, `log`, `cleanupProgress`, `cleanupLoaded`, `cleanupUnloaded`, `cleanupError`, `cleanupPrepared`. A reader thread hands each request line to one serial queue (all MLX work runs there, in order; it drains autoreleased objects per request), so a post-processing model download on its own thread never blocks dictation. It frees the MLX cache after every request (cache limit 1 GB). Its Whisper follows mlx-audio's op order and decoding exactly. Its text code ports the former Python worker's `vocabulary.py`, `cleanup.py` + `cleanup_upstream.py`, `speech_activity.py` (numpy's pairwise sum and percentile), `whisper_output.py` and `pause_transcription.py` (its RMS pause check was replaced by Silero in operator-native on 2026-10-01). Python's `re` and `str` semantics differ from ICU's (`\w` includes "²" but not combining marks; `casefold`; `$` before a final newline), so every regex is an explicit scan over Python's Unicode predicates in `Text/Py.swift`; never swap in NSRegularExpression. It reads 16 kHz 16-bit WAV only. Resources (`whisper/Resources`: `cleanup_rules.json`, vendored stop words, common words and the SpeakoFlow license) ship as `Contents/Resources/speech/`; dev reads them from the checkout via `OPERATOR_SPEECH_RESOURCES`.

Model: `whisper/Resources/models.json` pins `mlx-community/whisper-large-v3-turbo-asr-fp16` at revision `624c19c9af5603fa73b83bce14d4aeea96156d18` (Hub main on 2026-10-01; 12 files, 1.62 GB). `Download.swift` uses the Hugging Face cache layout under `<data>/models/huggingface/hub` (the pinned snapshot, else `refs/main`'s, else the newest complete one), so installs from the Python era download nothing. When no complete snapshot exists, `load` downloads the missing files as described under Model hosting. `progress` events carry `bytes`, `totalBytes` and `percent` with the message "Downloading the speech model. This happens once."; the first one (0 bytes) comes before any request, so the size shows at once; the status card's bar fills with them. `operator-stt download <data> [<model key>] [--manifest <file>]` runs the downloader alone (tests and scripts; it logs which server sent each file on stderr). Measured on a Mac mini (M4) (2026-10-01): 1.6 GB in about 45 s; an interrupted download resumed and verified.

Build: `scripts/build-whisper.sh` (part of `native:build`). Without Xcode there is no Metal compiler, so it clones mlx-swift 0.32.2 into `whisper/.deps/` (gitignored), applies `whisper/patches/mlx-swift-0.32.2-nojit.patch` (all kernels from the metallib: no kernel compile on the first launch after an install) and `mlx-swift-0.32.2-row-exact.patch` (a switch, `mlx_operator_set_row_exact`, for speculative decoding; see Post-processing), builds with `swift build -c release --build-system native` (the default build system tries to compile `.metal` files), downloads the pinned `mlx_metal-0.32.2-py3-none-macosx_26_0_arm64.whl` from PyPI (URL and SHA-256 in the script, cached in `whisper/.deps/mlx-metal`), extracts `mlx.metallib`, and copies `operator-stt` (ad-hoc signed `com.nckrtl.operator.whisper`) and the metallib into `src-tauri/binaries`. **Version lock:** it fails unless mlx-swift's MLX core (`mlx/version.h`) equals the wheel's version and the metallib matches the wheel's RECORD hash. Upgrade `MLX_SWIFT_VERSION`/`COMMIT` and `MLX_METAL_WHEEL`/`URL`/`SHA256` together. A fresh clone builds without any Python runtime (tested 2026-10-01 with a scratch `HOME`, about 5 minutes). The bundle carries both as resources; the final `codesign --force --deep` seals them. With Xcode's Metal Toolchain component the script also builds `cohere-kernels.metallib` and `gemma-kernels.metallib` for the opt-in Metal engines; without it both run on MLX. Under Xcode 27.3, set `SDKROOT` to the Command Line Tools' `MacOSX27.2.sdk` for this script (see Shipping).

Beam search: requests may carry `beamSize` (absent or 1 = greedy). `Text/BeamSearch.swift` ports OpenAI Whisper's `BeamSearchDecoder` at temperature 0 (patience 1.0, finished-sequence handling, `finalize`, `MaximumLikelihoodRanker` without length penalty) over the same logit filters and timestamp rules; beams share the encoder output and reorder their self-attention caches every step, and the chosen sequence's log-probabilities feed the no-speech and output filters as before. Measured on a Mac mini (M4, 2026-10-01, TTS clips, `whisper/scripts/beam_compare.py`): +70–190 ms on 1–10 s clips, +0.75–1.0 s on 31–52 s clips, detect and fixed alike. Texts differed only in punctuation and capitalization (better: "Undo.", "Opslaan.", Dutch "Daarna"; worse: the second 30 s window of both long English clips lost its sentence punctuation and "Nick"'s capital). On 12 of the maintainer's real dictations (M4 Max MacBook, 2026-10-01) beam search cost about 50% more time than greedy (9.0 s vs 6.1 s in total). It changed 2 texts: better commas once, and a worse word once ("in StataMik updates" became "instead of make updates"). It did not fix the "said"/"set" confusion that motivated it ("I've said it to English" in both modes): the model hears "said", so decoding cannot fix it. Keep it off by default; don't propose it again for sound-alike words.

Checks: `scripts/test-whisper.sh` (in `bun run test`) compiles `whisper/Tests/Checks.swift` with the `Text/` sources (no MLX, no model) and runs the former Python worker's unit tests (ported) plus golden comparisons with that worker's outputs, frozen before its removal in `whisper/Tests/Fixtures/python-golden.json.gz`: ~4,700 cleanup inputs, 500 prompt-building inputs (characters and Whisper's tokenizer), loops, output filtering, the speech gate, the tokenizer, every Unicode code point, and beam search against a numpy transcription of OpenAI's decoder. Audio inputs are rebuilt from a portable generator (splitmix64) and checked against the fixture's checksums. The tokenizer sections need the cached model (`OPERATOR_DATA`). Post-processing sections: the guard (the maintainer's wanted and unwanted cases and more), the prompt, the pipeline with a fake model (timeout, pause parts), Whisper's alternatives (spot choice, word spans and rejoining, filters, the Unsure line, free guard edits), and Qwen tokenizer parity with Hugging Face's on `Tests/Fixtures/qwen-tokenizer.json` (regenerate with `whisper/scripts/qwen_tokenizer_fixture.py`) when a Qwen model is cached in `OPERATOR_DATA`, and the Gemma tokenizer (`Text/GemmaTokenizer.swift`, read with `Text/ExactJSON.swift`): pieces that differ only by canonical equivalence (`;` and U+037E) or a leading U+FEFF keep their own ids, on a synthetic vocabulary and, when cached, on all 262,144 pieces of Gemma 4 E4B and E2B in six launches. It then checks the built binary's protocol without a model (`protocol_smoke.py`, including a cleanup model download that fails slowly while the worker keeps answering). With the model: `python3 whisper/scripts/protocol_golden.py <clips>` (16 kHz WAVs made with macOS `say`) must match the Python worker's results in `Fixtures/python-protocol.json` on all 32 cases (detect/fixed on 15 clips, dictionary, screen context, a pause session, sent with the cuts the former silence check chose, an unknown language). The fixture's `pause_boundary` cases belong to that removed check and are not run. Any change to `Text/` or `Model/` that changes output must be deliberate: say so and re-record nothing silently.

## Dictation cleanup

`Text/Cleanup.swift` runs before the worker emits a result, so history/copy/paste agree. It ports the pinned MIT SpeakoFlow `_remove_filler_words` component (vendored under `whisper/Resources/vendor/dictation_cleanup`). Keep vendored files unmodified and preserve LICENSE/UPSTREAM.md. Only filler removal is enabled: do not port the full upstream pipeline or silently enable repetition/vocabulary/emoji rewriting. Rules live in `whisper/Resources/cleanup_rules.json`; see README for language defaults and switches. Keep technical tokens, quoted filler words, meaningful phrases, and paragraph breaks. Auto mode uses Whisper's detected language; unsupported languages do not remove fillers. Test upstream conformance separately from Operator-specific formatting. Changes require a worker restart and a signed release install for delivery.

## Post-processing (model cleanup)

No setting since 2026-10-03: **Qwen3.5 4B** on Macs with 16 GB or more, none below (see Settings). Its job is Dictionary decisions (see Speech stack); the rewrite prompt below is the former Operator cleanup, kept for measurements (`OPERATOR_QWEN_EDITS=off`). Model: **Qwen3.5 4B** (`qwen35-4b`; `mlx-community/Qwen3.5-4B-MLX-4bit` at `32f3e8ecf65426fc3306969496342d504bfa13f3`, 3.1 GB). The maintainer asked for it and chose one select over a switch plus a model choice; the same day Qwen3.5 4B became the only model (Qwen3.5 2B `qwen-2b` and Qwen3 4B Instruct `qwen-4b` were removed; `postProcessingSetting` reads a stored one as `qwen35-4b`, and old transcripts keep those models' names). It cleans dictation only (never commands, also not a command that falls back to dictation), English and Dutch only (Whisper's detected language; others are skipped).

- **Where it runs:** inside operator-stt (`LM/`), not a separate process. Pause parts exist only inside the worker (`PauseCache`), it already owns MLX, the metallib, memory clearing, the downloader and the protocol, and the GPU would serialize two processes anyway. Cost: a cleanup model crash takes Whisper down; React's one-restart recovery then applies.
- **Model code:** vendored, no new packages. `LM/Qwen.swift` ports mlx-lm 0.32.0's `qwen3_5.py` text model, Qwen3.5 only (Gated DeltaNet layers, gated full attention every fourth layer, partial RoPE; the vision tower and MTP head are not loaded; multimodal RoPE reduces to plain RoPE on text, as in mlx-lm). `LM/GatedDelta.swift` is mlx-lm's Gated DeltaNet Metal kernel, compiled by Metal from source at load (no Xcode needed). `Text/QwenTokenizer.swift` (NFC, the tokenizer.json split pattern, the shared `Text/BPE.swift`). Markup (`<|im_start|>`, `<think>`) is added by id, so dictated text never becomes special tokens. mlx-swift-lm was not used: it needs mlx-swift 0.32.3, adds seven packages and a SwiftPM identity conflict. Parity: on 186 dictations the Swift replies equal mlx-lm's in 185 (Qwen3.5 2B).
- **Download:** `loadCleanup` downloads the three files the cleaner reads (`config.json`, `model.safetensors`, `tokenizer.json`; pinned with sizes and hashes in `whisper/Resources/models.json`, which also lists the choices: `Cleaner.choices()` reads its `cleanup` entries) with `Download.swift` (same Hugging Face cache under `models/huggingface/hub`, download server first, resume, hashes, disk check, lock; see Model hosting) on its own thread, with `cleanupProgress` events; then it loads on the work queue (`cleanupProgress` "Loading…", `cleanupLoaded`). A newer `loadCleanup`/`unloadCleanup` cancels a running download (the partial file stays for a resume). React sends `loadCleanup` after every `load` (launch, worker restart) and on a setting change; None sends `unloadCleanup`. Measured on a Mac mini (M4): 1.7 GB (Qwen3.5 2B) in about 30 s.
- **Prompt** (`Text/CleanupPrompt.swift`, the former rewrite prompt; Qwen now only decides Dictionary proposals, see Dictionary decisions under Speech stack): a system prompt that limits the job (punctuation, capitalization, fillers, clearly misheard words spelled like the reference list; keep every other word, person and language; never answer) plus five example turns (a term fix, "APR" → "a PR", a stutter, an instruction left unanswered, Dutch). Thinking off (Qwen3.5's template closes an empty think block). The user turn is `Reference: <dictionary words, then screen-context terms, at most 60>`, `Before: <cleaned earlier parts, last 60 words>` for pause parts, and `Text: <transcript after the filler rules>`. Against the benchmark prompt (system prompt only) the examples cut guard rejections from 30 to 11 of 186 dictations (Qwen3.5 2B).
- **Cache:** the fixed prefix (system + examples, about 330 tokens) is prefilled at load and warmed with two calls; a dictation's reference line once per dictation, shared by its parts. Greedy decoding, at most 2× the input tokens + 32.
- **Prefill during the recording:** React sends `prepareCleanup` (requestId, postProcessing, language, dictionary, context) when a dictation starts recording, and again when operator-native reports the screen context (`screenContextReady`, emitted once OCR text is ready while that recording runs). The worker builds the reference line exactly as the stop would (dictionary words, then the screen terms Whisper's prompt will use) and prefills it with the same call, so the stop and the pause parts reuse it with identical numbers; a different line at the stop is prefilled as before. Ignored without a matching loaded model, for commands, for None and for a finished request; a failure is logged on stderr, never sent as an `error` (it would cancel the recording); `discardPauses` (sent on cancel when pause transcription or post-processing is on) drops it. Event: `cleanupPrepared {requestId, terms, prefilled, seconds}`. Saves the reference prefill at the stop: about 170 ms with 15 dictionary words on a Mac mini (M4) (Qwen3.5 4B). The active app and window title are **not** in the reference: measured on the 186 dictations (Qwen3.5 4B), "T3 Code (Alpha)" in the reference made the model insert it into 56 replies and the guard kept 63 instead of 11 (with a window title as well: 44 kept). Do not add them without a new prompt design and measurement.
- **Speculative decoding** (`Text/Speculation.swift`, `LM/Speculative.swift`), lossless: the reply is mostly a copy of the transcript, so `PromptLookup` drafts the next tokens where the reply's last 1–3 tokens occur in the transcript (followed by `<|im_end|>`), then in the reference line, the earlier parts and the transcript with Whisper's alternatives in place; with no match it continues where the last match ended. For matches of zero through three tokens, the draft lengths are `[1, 11, 7, 15]` for Gemma 4 E2B, `[1, 7, 7, 11]` for E4B and `[1, 3, 4, 8]` for Qwen. One forward pass (`CleanupLM.verify`) runs the last chosen token plus the draft and returns the logits of every position; drafted tokens are kept while they equal the greedy choice, and the pass adds the model's own next token. Stop tokens, the token limit and the guard are unchanged. Rollback: attention caches drop the rejected positions (`KVCache.drop`); Gated DeltaNet's recurrent state cannot be cut, so the verify pass keeps its inputs (the state before the window, the convolution rows, q, k, v, g, beta) and `LinearCache.keep` replays only the kept steps of the recurrence with the same kernel (one small kernel per layer, no projections; the convolution state is a slice of the kept rows). Exactness: MLX picks other kernels for several rows than for one (`qmv_wide` and split-K for quantized matrix products, a full-attention kernel above 8 queries), which sum in another order; the last bits then differ and a near tie can flip a token. The row-exact patch runs MLX's one-vector kernel for each row. Gemma sliding attention uses at most eight queries per group and keeps queries × GQA factor at or below 32. That gives four queries for E2B and eight for E4B. Global attention with 512-wide heads steps one query at a time. Verification falls back to one token at the two-pass attention threshold (1024 keys on Pro/Ultra GPUs, 4096 on all). For constrained Dictionary decisions, Gemma gathers the allowed digit rows, scales and biases from the affine quantized embedding before projection. Padding preserves kernel alignment. The same softcap gives the exact allowed logits. Unsupported embeddings use the full projection. At load the cleaner checks bit-identical logits between steps and windows (including a rollback and a window over 8); if they differ, speculation turns itself off (stderr; `cleanupLoaded.speculative`). Without the switch the check fails, and forced speculation changed 4 of 186 Qwen3.5 4B replies; with it, passes are about 10% slower than with MLX's multi-row kernels (the price of identical output). A multi-row kernel copying MLX's one-row arithmetic was tried: bit-identical, but slower than MLX's per-row kernel on a Mac mini (M4). `OPERATOR_CLEANUP_BASELINE=1` restores the former behavior (one-token steps, no prefill during the recording) for measurements.
- **Whisper's alternatives** (Settings → Dictation → **Use Whisper's alternatives**, `operator.whisperAlternatives`, off by default (the maintainer tries it; measured gain is small), shown while post-processing is on). React sends `alternatives: true` with `transcribe` and `preparePause`; the worker collects them only when that request's cleanup model is loaded and decoding is greedy. `Model/Transcriber.swift` reads the top 4 tokens of every greedy step in the same evaluation (Whisper's text is unchanged: 250 of 250 test recordings identical). `Text/Alternatives.swift` picks spots: a runner-up text token within **1.5 nats** of the chosen one with probability **> 0.1**, spelling letters or digits, different letters from the chosen token; where the chosen token is punctuation, the runner-up must continue the word ("4-9" or "429"); the 4 closest calls per 30 s window, 2 runner-ups each. All runner-ups are fed at their positions in **one batched decoder call** over the window's cache (`TextDecoder.branch`: per-row positions and masks) and continued greedily to the end of the word (at most 3 more batched calls). An alternative counts only where its branch rejoins Whisper's sequence after the heard word, or one or two words later (a merge: "sim linked" or "symlinked"); a branch that rejoins at the chosen token inserted a word ("Could" or "And could") and is dropped, as are pure deletions ("then can" or "can"), same-letter options, phrases over 3 words, heard words that spell a dictionary or screen term ("Laya" is never second-guessed as "Laia"), and words the filler rules removed. At most 4 per cleanup call (the closest calls). The part's prompt gets one line before `Text:`, `Unsure: "cute" (or "queue"), "Nyx" (or "Nick's")`; without alternatives the prompt is exactly as before, so those dictations get the same replies. The line is short on purpose: each prompt token costs about 2 ms of prefill (Qwen3.5 4B, M4); a 30-token explanation picked no better at twice the cost, an explanation in the system prompt changed 18 of 165 dictations without alternatives. The guard treats replacing the heard words by an offered option as free (like a reference term; a change of person is still rejected; nothing else loosens). Speculative decoding also drafts from the transcript with the options in place; replies stay identical to one-token steps (233 of 233 with alternatives). `OPERATOR_ALTERNATIVES_EVAL=<gap>,<prob>,<perWindow>,<perCall>` loosens the limits for measurements.
- **Guard** (`Text/CleanupGuard.swift`): word alignment of transcript and reply. Free: punctuation, case, spacing; fillers (the cleanup rules' lists plus er, ah, hmm, "you know", "I mean"; Dutch also "weet je"), stutters and repeated phrases; joins and splits with the same letters ("APR" → "a PR", "T three" → "T3", "four" → "4"); a reference term replacing a word that looks like it; one of Whisper's offered alternatives replacing its heard words. Counted, at most 20% of the spoken words (at least one): a similar word (letter similarity ≥ 0.7, length ±2), a swap between function words (a/an, is/are), one inserted function word, deleting up to two words in one place. Rejected: any change of grammatical person (my → your, can you → let's), a dissimilar word (Got it → Understood, break → breakfast), inserted content words (answers), longer deletions. All or nothing: a rejected reply keeps the whole transcript (or the whole pause part). Results report only reason categories, never text.
- **Timing:** no time limit: the model gets all the time it needs, during the recording and after the stop; only the output-token cap (`Cleaner`: 2 × the input's tokens + 32) stops a runaway reply. The result's `cleanup.stopStatus` is the outcome after the stop; the tooltip line "Last part not cleaned (… took too long after the stop)" remains for older runs. Pause transcription cleans each part during the recording; with Cohere, committed sentences are decided instead (see Live transcription under Optional pause transcription).
- **Result:** `cleanup: {model, status, parts: {status: count}, reasons, seconds, stopSeconds, original?, alternatives?: {offered: [{heard, options, gap}], applied: [{heard, chosen}]}}`. `status` is cleaned, unchanged, kept (guard), timeout, skipped or unavailable (model not loaded yet); an MLX error in the cleanup model gives skipped with reason `error` and keeps the transcript. Only when cleaned does the text change; `original` is the transcript before the model. The run stores `cleanup: {model, status, seconds, stopSeconds, original?}` for cleaned, unchanged, kept and timeout (older runs: model and original), and the time tooltip in both transcript lists shows the outcome and the model's time, e.g. "Cleaned up (Qwen3.5 4B) · 0.32 s, 0.05 s after stop" with the original below, "Checked by Qwen3.5 4B, no changes · 0.20 s after stop", "Original kept (… changed too much)" or "(… took too long)" (`cleanupLines` in `src/postProcessing.ts`). The run also keeps the alternatives a cleaned text uses (`alternatives: [{heard, chosen}]`); the tooltip shows them as "Whisper's alternative: queue (Whisper: cute)". `/status` → `postProcessing: {model, state (off/loading/downloading/ready/error), cleaned, keptOriginal, timedOut, unchanged, alternativesOffered, alternativesApplied}` (the last two count dictations), counts since launch, never text.
- **Measured on a Mac mini (M4, 2026-10-01), 186 real dictations (`operator-stt clean`; Qwen 2B and 4B are the models offered before Qwen3.5 4B, kept as history):** Qwen 2B: 60 cleaned, 115 unchanged, 11 kept by the guard, 0 timeouts; 191 ms median, 581 ms p90, 1.1 s max. Of the 60, 45 changed only punctuation or case. Qwen 4B: 63 cleaned, 98 unchanged, 15 kept, 10 timeouts; 401 ms median, 1.24 s p90 (the maintainer's M4 Max is about twice as fast). End to end (Operator Dev with `OPERATOR_TEST_AUDIO`, pause transcription on): a 57 s dictation finished 0.21 s after the stop (all parts prepared and cleaned); a 4 s dictation without pauses took 1.3 s from stop to ready. Memory (phys_footprint): Whisper alone 1.65–1.8 GB; with Qwen 2B 2.8–3.2 GB; with Qwen 4B 4.2 GB. After None, Metal returns the model's memory within about 15 s. Load (cached): 1.2–1.8 s (2B), 1.8–2.9 s (4B), including warm-up.
- **Speed work measured on a Mac mini (M4, 2026-10-01), the same 186 dictations, no timeout (`operator-stt clean`):** replies byte-identical with and without speculation for all three models offered then (and identical to the build before this work for Qwen3.5 4B). Per call, one-token steps → speculative: Qwen3.5 2B 187 → 116 ms median, 572 → 324 ms p90, 1.12 → 0.69 s max (4.1 tokens per pass); Qwen3.5 4B 444 → 262 ms median, 1.33 → 0.79 s p90, 14 → 1 calls over 1.5 s (3.7 tokens per pass); Qwen3 4B 395 → 251 ms median, 1.23 → 0.73 s p90, 12 → 0 over 1.5 s (3.8). A verify pass costs about one step for two tokens, then about a third of a step per extra token on a Mac mini (M4) (Qwen3.5 4B: 30 ms for 2, 42 ms for 4, 87 ms for 8), so long drafts only pay after long matches. The prompt prefill (85–160 ms for Qwen3.5 4B) is now about 30% of a call. End to end (test Operator build, `OPERATOR_TEST_AUDIO`, pause transcription, 15 dictionary words, Qwen3.5 4B, stop 0.3 s after the audio; baseline = `OPERATOR_CLEANUP_BASELINE=1`): stop to ready 13 s clip 2.44–2.57 → 1.64–1.67 s (model 1.32–1.47 → 0.54–0.57 s); 10 s clip 1.96–1.98 → 1.61–1.63 s; 25 s clip with one pause part 2.72 s with a timeout → 2.46 s finished. Whisper's own decoding is most of the rest on a Mac mini (M4).
- **Limits:** the guard keeps some wanted fixes (grammar such as "running" → "run", sound-alikes such as "said" → "set" are too dissimilar unless Whisper offered them as alternatives) and lets a few unwanted similar-word edits through (one accepted "words" → "word"); a model that answers in a few similar-looking words could pass. `operator-stt clean <data> qwen35-4b` runs the pipeline on text (JSON lines) for evaluation.

## Model hosting (download server)

Models are not bundled (the DMG stays about 85 MB). Operator downloads them from Operator's own download server, a Cloudflare R2 bucket with free egress, and falls back to Hugging Face. Both serve the same pinned bytes; the app trusts only the hashes it ships.

- **Model list:** `whisper/Resources/models.json` (bundled as `Contents/Resources/speech/models.json`, sealed by the app's signature): per model `key`, `name`, `role` (`speech`/`cleanup`), `repo`, `revision`, and per file `path`, `size`, `sha256` and `blob` (the Hugging Face cache blob name: the LFS SHA-256 for weights, the git blob SHA-1 for small files). It holds Cohere Transcribe, Whisper Turbo and Qwen3.5 4B. `python3 scripts/model-manifest.py` fills sizes and hashes from the Hub (small files are downloaded and hashed); `--check` compares with the Hub, `--cache <hub dir>` also hashes a local cache (on 2026-10-01 a local Turbo cache matched all 12 files). To pin a new model or revision, edit key/name/role/repo/revision/paths, run the script, and publish. The UI reads sizes from the same file (`modelSize`).
- **Where:** an R2 bucket (WEUR), public through the custom domain `cdn.nckrtl.com`; Operator's files live under the prefix `operator/`, so the base URL is `https://cdn.nckrtl.com/operator`. Address of a file: `<base URL>/models/<repo>/<revision>/<path>`, e.g. `https://cdn.nckrtl.com/operator/models/mlx-community/whisper-large-v3-turbo-asr-fp16/624c19c9…/model.safetensors` (Hugging Face's names, so revisions sit side by side).
- **Base URL, a build-time setting:** `src-tauri/build.rs` takes `MODEL_BASE_URL` from the environment, else the first non-comment line of `src-tauri/model-base-url.txt` (committed; https only, `http://127.0.0.1`/`localhost` for tests; none means Hugging Face only). The app passes it to operator-stt as `OPERATOR_MODEL_BASE_URL`; an inherited value never replaces it. It holds `https://cdn.nckrtl.com/operator`; every file in `models.json` is there with the right size and hash (checked 2026-10-03, Cohere included). `scripts/release.sh` stops when the built app was made with another base URL. `MODEL_BASE_URL=` (empty) builds a Hugging Face-only app. `scripts/release.sh` prints the value it builds with. `HF_ENDPOINT` still overrides Hugging Face's address.
- **Downloader** (`Download.swift`): per file, the download server first, then Hugging Face. Each file goes to `blobs/<blob>.incomplete`, resumes with a Range request (also across servers), is hashed with SHA-256 against the model list, renamed into `blobs/` and linked into `snapshots/<revision>/` by an atomic symlink swap. A wrong file from either server is rejected (a different announced length before the transfer, otherwise by hash) and the next server tried; a mismatch after a resume starts over once on the same server. Server errors (5xx, 429) and dropped connections retry three times with a resume; a server that cannot be reached (refused, unknown host, TLS failure, no answer) is skipped at once, and for the rest of that download, unless it is the last one left. A free-disk check (download + 256 MB) fails early; a lock file serializes concurrent downloads. Plain messages: offline ("this Mac is offline … continues where it stopped"), disk full, a damaged file ("damaged on every download server"), and every server failing ("from any download server (Operator's download server: error 503; Hugging Face: …)"). Order in the app: Whisper first, then the cleanup model (see New-install defaults).
- **Publishing:** `scripts/publish-models.sh [--dry-run] [--model <key>]… [--source <hub cache>]… [--verify-all] [--keep] [--prefix <p>]` uploads every file of the model list to `operator/models/<repo>/<revision>/<path>` in the bucket (`--prefix`, default `operator`). It takes files from Operator's cache on this Mac, else downloads them from Hugging Face into `~/.cache/operator-publish` (deleted after the upload unless `--keep`), always checks size and SHA-256 first, and uploads with one S3 PUT signed by `curl --aws-sigv4 "aws:amz:auto:s3"` with `x-amz-content-sha256` (R2 rejects a body that does not match), `x-amz-meta-sha256` and `Cache-Control: public, max-age=31536000, immutable`. R2 takes up to 5 GiB per PUT; the largest file is 3.03 GB (Qwen3.5 4B), so there is no multipart code (the script stops on a larger file). A file already in the bucket with the right size and stored hash is skipped without a local copy. After an upload it reads the object back: HEAD, a 1 KB range request (must answer 206) and the whole file hashed, through the public address the app uses (`MODEL_BASE_URL`, else `<R2_PUBLIC_BASE>/<prefix>`), else through the S3 API; `--verify-all` does the same for files that were already there. Total: 8.7 GB.
- **Credentials:** `~/.config/r2/credentials` (or `R2_CREDENTIALS`), mode 600, never in git, shell syntax: `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET=<bucket>`, `R2_ENDPOINT=https://<account>.r2.cloudflarestorage.com` (optional, that is the default), `R2_PUBLIC_BASE=https://cdn.nckrtl.com` (optional). The script reads them line by line (never sources the file), never prints them, and gives the key to curl through a pipe (`-K <(…)`), so it is not on any command line. An `R2_ENDPOINT` in the environment wins (tests).
- **Cloudflare state (2026-10-03):** bucket, custom domain and upload token are set up; all models in `models.json` are published and verified. No CORS needed: only the native app downloads. Cloudflare answers Python's default user agent with 403; the app (`operator-stt`) and the scripts send their own.
- **Tests:** `whisper/scripts/download_check.py <operator-stt>` (in `bun run test` via `test-whisper.sh`): a local server plays the bucket and Hugging Face with a fake three-file model; it checks mirror-first order, a file missing on the mirror, a damaged file on the mirror, a wrong length, damaged on both (nothing kept), an unreachable mirror (skipped once, no retries), both servers failing, resume from a partial file, a damaged partial file, a connection cut mid-file, a server without Range support, disk full, a damaged model list and the bundled list's shape. `scripts/test-publish-models.py` (in `bun run test`) runs the publish script against a local fake R2 that checks the SigV4 header and the body hash: dry runs, first upload, a second run that uploads nothing, repair of a wrong object, `--verify-all`, damaged local and Hub copies, and that the secret never reaches the output.

## Optional screen context

Settings has a disabled-by-default Screen context switch. When enabled, context is captured from whichever app is focused at recording start, excluding Operator and retired app identities. The previous app allowlist is no longer used. `ScreenContext.swift` reads a bounded Accessibility tree in the background, prioritizing the focused element. It skips identified secure fields and fails closed when the focused element cannot be identified. AX text may include off-screen text exposed by the app. If insufficient text is exposed, the optional ScreenCaptureKit/Vision fallback captures the matching foreground window, with existing Screen Recording permission only. The explicit permission button requests that permission; capture never prompts during recording. Window matching is by process and title; unavailable or ambiguous app support may yield no context. Screenshots are never saved. Do not claim this detects all sensitive text: users should disable screen context when working with sensitive content.

Stop takes only context already ready; cancellation and newer recordings invalidate old callbacks. When OCR text is ready during a recording, operator-native also emits `screenContextReady` (requestId, context, contextSource) so post-processing can prefill its reference line; the context Whisper gets is still the one taken at the stop. No OCR wait is added to transcription. Context is not stored in localStorage or transcript history. `operator.screenContext` stores the preference; legacy `operator.contextApps` is ignored. Whisper receives a combined initial prompt with dictionary priority and at most 96 screen-context tokens within the existing total 223-token limit. Previous-text conditioning stays off, so context primarily guides the first decoding window. It is a bias, not an instruction or accuracy guarantee. Prompt-budget checks (whisper-checks) and coordinator tests cover warmup, non-persistence and subsequent recordings; real AX/OCR accuracy requires a supported app and macOS permissions. Use `scripts/smoke.py --context "example topic"` for inference checks.

Settings displays last-completed-transcription screen-context evidence returned by the matching Whisper worker result. Counts describe the bounded context actually placed in the initial prompt, not merely captured text. `GET /status` exposes the same metadata as `lastScreenContext` (tokens, promptTokens, reason). The HTTP status endpoint exposes counts only, never captured text. This confirms prompt inclusion, not that it changed a word choice. Evidence resets on app restart; cancellation or stale results must not replace it.


Screen-context selection: OCR lines are ordered by distance from the dictation spot (horizontal distance weighs 3×). The spot is the focused field when it covers less than half the window; otherwise the text caret, then the pointer if it is inside the window, then the window. The source status names the anchor used (`Screenshot OCR, nearest to caret`). `Text/Vocabulary.swift` keeps that nearest-first order and drops, for English, Dutch and the configured language: stop words (pinned stopwords-iso), the 20,000 most common words (vendored wordfreq list in `whisper/Resources/vendor/common_words/`, with a simple plural/-ing/-ed stem check), and plain words under 4 letters. Technical forms (camelCase, digits, `_ - + .`) skip the common-word filter. Dictionary hints are never filtered and always come first; screen terms get at most 96 tokens of what is left of the 223-token prompt. A full 50-term dictionary leaves about 50 tokens (~11 terms). This is a heuristic, not semantic relevance.

Settings has an expandable preview of the exact screen context and full initial prompt returned by the matching inference result. This last prompt remains in React memory until the next result or restart, and is not persisted to history/localStorage or exposed by HTTP status. Screenshots are still never saved. Use this preview to check term inclusion before judging recognition accuracy.

Stop-word data and its license/revision are under `whisper/Resources/vendor/stopwords_iso/`. This filtering affects temporary context only, never the spoken transcription or saved dictionary. The preview shows the exact resulting terms; a filtered-only result is reported separately from missing context.


Screen-context trial now uses screenshot-only extraction, not Accessibility text. Accessibility is used to identify the focused field/window and skip identified secure fields; ScreenCaptureKit captures that window and Apple Vision runs accurate OCR with language correction disabled. Existing Screen Recording permission is required. Capture failures and missing permission appear as a source status rather than silently using AX text. The in-memory preview includes raw OCR text (bounded to 8,000 characters), selected terms, and the full prompt; HTTP status exposes the source label and counts only. No screenshot is saved. `scripts/test-screen-ocr.swift` exercises the same Vision function with a generated text image; this does not replace a live permission/window-capture check.

OCR is prepared on a synthetic image when screen context is enabled (including startup), without capturing the screen. Vision initialization was measured at ~29 seconds cold vs ~67 ms on the second test call. Recognition is serialized on a utility queue; obsolete recordings are checked before queued OCR starts. Vision failures retry on CPU. Capture and recognition failures include the error domain/code/message in the source status. Recording/transcription never waits for OCR.

After a live `TextRecognition.CRImageReaderError 1`, screenshot capture explicitly requests BGRA pixels and OCR materializes each image into owned 8-bit sRGB RGBA bytes, composited on white and bounded to 3,000 pixels on its longest edge. Both default and CPU recognition use this normalized image. This targets image-format/surface-read failures; do not describe the original error as proven sleep or idle eviction. The OCR test checks format conversion, sizing and technical-word recognition.

Screen capture matches the focused AX window against same-process, layer-zero ScreenCaptureKit windows by bounds (4-point tolerance), because browser AX titles can differ from capture titles. An exact title breaks a geometry tie; without bounds, only a unique nonempty exact title is accepted. Ambiguous or unmatched windows are skipped. Focus-change and window-match failures have separate Capture diagnostics. Validate selection with `swiftc native/Sources/OperatorNative/ScreenWindowMatch.swift scripts/test-screen-window-match.swift -o /tmp/operator-screen-window-match && /tmp/operator-screen-window-match`.

Screen capture permission uses a labeled settings switch reflecting macOS permission. Enabling requests access; disabling opens macOS Screen Recording settings because Operator cannot revoke its own permission. Permission state refreshes when Operator regains focus. The separate Screen context switch controls whether Operator uses that access.

## Voice commands

In native Operator (formerly Operator Dev only). Briefly press and release **right Option + right Command** together to record a command; a single right-Option tap or the chord finishes. The mode is fixed at recording start: finishing ordinary dictation with the chord never makes it a command. Ordinary dictation, API recordings and `/dictate-stop` never reach command routing. `Settings.voiceCommands` turns the shortcut on (default on). The legacy `operator.voiceCommands` value is imported.

Commands run on this Mac without a model. After Whisper, `src/App.tsx` loads the inventory (`routine_inventory`: installed apps with aliases, connected displays, Rooms' rooms; custom triggers are added in TypeScript) and this request's web address candidates (`url_candidates`). `prepareRoutine` (`src/routines/prepare.ts`) then tries, in order: the narration/quotation guard, a saved command, the local grammar (`parseLocal` in `src/routines/plan.ts`) and the optional online planner. A complete plan runs; anything else is pasted (or only copied) as dictation, per the recording's paste preference. The Laya (local classifier) and Jev (TypeSafe cloud) routers were removed on 2026-09-30; git tag `laya-jev-last` marks the last commit with them. Old command history that names them still renders.

Local grammar. Every form chains with "and"/"then"; "it" means the previous step's app; unmatched or ambiguous wording takes no plan.
- **Apps**: an installed app's name, a unique whole-word part of it ("T3" for "T3 Code (Alpha)", "Chrome"; "Conn" for Conn.app, the user's fork of T3 Code), a built-in alias (`src-tauri/src/app_aliases.json`, by bundle ID, for `com.t3tools.t3code` and `com.nckrtl.conn`: T3, D3, T3 Code, D3 Code; with both installed those four words fit two apps and take no plan) or a custom app trigger, alone or after open/launch/activate/focus. Names and aliases compare letters and digits only, and spoken number words count as digits, so "T three.", "D three code" and "t3-code" work. Exact names win; a phrase that fits two apps takes no plan. Aliases are routing hints, never transcript replacements.
- **Placement**: "<app> <direction>" ("T3 left", "Chrome top right", "T three on the right half"), "open/move <app> <direction>", or a bare direction for the recording-start app (accepted even when it is outside the scanned app folders, such as Conn (Dev) in its repository; other targets must be installed). Left/right are half width and full height; top/bottom full width and half height; plus the four corners and full screen/fullscreen/maximize (the usable display area, not a macOS full-screen Space). The window goes to the pointer display captured at recording start. Extra prose or negation does not match.
- **Displays**: "<app> to/on the <display>", "<app> <direction> on the <display>", "move <app> to the <display>". No display names are built in. The words must be whole words of a connected display's name (NSScreen names from `displays.rs`: "Studio", "XDR", "Dell", "LG"), or laptop/built-in/MacBook (the `CGDisplayIsBuiltin` display), main/primary, external (when there is one), "the other screen" (exactly two displays; the native helper picks the one the window is not on), or left/right/upper/lower screen (a display wholly on that side of every other one). Without a layout the window keeps its size and relative position.
- **Close, quit, kill**: "close <app>", "close window", "quit <app>", "force quit <app>", "kill <app>"; the bare verbs act on the recording-start app.
- **Web addresses**: "open/go to/visit <address>" with spoken "dot" ("open github dot com"), optionally "in <installed browser>". `voice_urls.rs` lists candidates from the transcript and never invents or corrects a URL. The rule applies only when there is exactly one candidate and the whole address was said. `NavigationURL.swift` revalidates http(s) without credentials and opens it with NSWorkspace; success means the browser is frontmost, not that the page loaded.
- **Rooms, custom links, T3 controls, registered controls**: below.

The online planner (`src-tauri/src/routine_planner.rs`; its setting was removed on 2026-10-03 and it is off, see Settings) sends the request, app names/IDs/aliases and the recording app ID to the configured CLI Proxy endpoint (`gpt-5.6-luna`, 15 s deadline). Voice commands ask it only for compound or control requests and saved-command names that the grammar cannot plan; Saved → Try a command asks it for anything unplanned. It may return only open, place, T3-control and registered-control steps, validated like any other plan.

Execution (`src/routines/executor.ts`, `native.ts`) resolves the whole plan against the inventory and recording context first, then runs the steps in order with request-scoped IDs, a 12-second deadline and native verification (`navigation-result`). The first failure stops the command. Once any step may have reached macOS, the transcript is never pasted, even after a timeout. Command feedback stays in the transcribing phase until the end. Escape invalidates pending work, stops later steps and hides the feedback; late replies cannot act or paste; Whisper stays loaded. An action already sent to macOS may still finish. Fallback paste stays cancellable until native dispatch acknowledgement (`cancelPaste`). The completion API rejects command-mode recordings instead of turning them into dictation.

### Native actions

- `navigation.rs` scans `/Applications`, `~/Applications` and `/System/Applications` (depth 3), excludes Operator and background-only apps, caches the list for five minutes (Sync now rescans), opens apps by path with `/usr/bin/open` and draws 32-point icons. Several apps can share one bundle ID (TinyWeb site wrappers such as X.app and Orbit.app): opening skips the path when such an instance is already frontmost, and placement targets the frontmost process with that ID.
- `WindowPlacement.swift` places only a frontmost app's focused window through Accessibility, in the destination's usable area (without menu bar and Dock), converting AppKit to AX coordinates. It moves to the destination before resizing and reapplies the origin, which avoids clamping on cross-display moves. It retries briefly while an app opens and verifies app focus, display and bounds within six points; a mismatch is partial, never success. `EmbeddedWindowMover.swift` adapts Rectangle's MIT setFrame and temporary Enhanced UI handling (pinned revision 12a9bc79f99abeb86297da3d7436b4489f920fa2; license in ThirdPartyNotices; no toggling while VoiceOver or Switch Control runs). Geometry test: `swiftc native/Sources/OperatorNative/WindowPlacement.swift native/Sources/OperatorNative/EmbeddedWindowMover.swift native/Sources/OperatorNative/ActionContext.swift scripts/test-window-placement.swift -o /tmp/operator-window-layout-test && /tmp/operator-window-layout-test`.
- `AppLifecycle.swift` acts only on a running app and never launches one. Close presses the focused (or main) window's AXCloseButton and verifies that window left AXWindows; quit calls `terminate` once and kill `forceTerminate` once, never escalating. It refuses Operator itself and several matching processes, and leaves save dialogs to the user.
- `RecordingContext.swift` captures the recording-start app, its window title (shown as the browser page), a browser flag and the pointer display. The controls trial checks that this window is still focused.
- `ActionContext.swift` reports same, changed or unavailable per dimension (application, window, content). Incomplete observations never prove a change.

### T3 controls and the registered-controls trial

The T3 adapter in `AppBrowserTrial.swift` shows T3's integrated browser or terminal through named controls, with fresh application, window and content checks (a missing content snapshot is retried twice without acting). It presses a control at most once. (Its Settings → Advanced test UI was removed on 2026-10-03.) Never drive it from predicted control IDs.

`src/routines/skills.json` lists the only controls of the App controls trial (off since 2026-10-03; its setting `operator.controlTrial` is ignored): tabs in Clock, Dictionary and Activity Monitor, and Calculator's sidebar. `RegisteredControls.swift` does bounded fresh AX scans, one guarded dispatch and an independent check; current-window steps must match the recording-start window. The registry ships beside operator-native as skills.json in release and dev bundles. Trial plans are never promoted.

### Rooms, links, history and saved commands

`switch_room` steps carry only the spoken room words and run `~/.local/bin/rooms switch <words> --json` from `src-tauri/src/rooms.rs`, never a shell. With the word "room", any name passes through ("room dlf", "switch to room dlf", "open the dlf room"). Without it, the words must name a known room from `rooms list --json`, alone or after a switching verb ("orbit", "switch orbit", "go to the orbit", "back to orbit"). Rooms are checked before apps, so a room name wins ("open Orbit" still opens the app). Rooms owns the lookup and verifies the switch (completed is success; partial and failed stop the command). Words that only a room trigger links to a room (below) send the room's name instead, since Rooms does not know them. A room step clears "it". Room steps are never promoted, and the online planner does not plan them.

Custom triggers (Settings → Triggers, `src/routines/triggers.ts`) are a spoken name plus extra phrases that open a link the user entered, name an app or name a room (by slug: the phrases join that room's `learned` names; a room Rooms no longer lists matches nothing); links win over rooms and apps, and number words count as digits there too. **Calibration** (2026-10-11; `src/routines/calibration.ts`, `Calibrate.tsx`; main window only, from Triggers → Calibrate a command and from a command in the history → Calibrate): the user says a room or app name ten times after a beep (`takes`), with prompted variation; each take records with the command path's speech settings (`recordCalibration` in App.tsx: no pause transcription, cleanup or term fix; stops after `CALIBRATION_SECONDS`, 3 s; never routed, pasted or kept in history) and the worker stores it as a print (below). Another round adds ten more takes. On the maintainer's recordings 10 takes per target found 23 of 30 commands, 20 takes 77 of 80, none wrong either way. There is no word review and no manual word mapping: Fix match (heard words linked to a target as trigger phrases, `learnPhrase`) and the review of heard variants were removed, because those phrases misfired ("Gone" switched to Conn whatever it sounded like) and speech wrote "Conn" in endless ways. Earlier tries, not built: phonetic keys; Qwen3.5 4B as a fallback matcher on 34 phrases (fixed spelled-like names, none of the Conn cases); the Dictionary as Whisper's prompt (38 → 53 of 78 TTS commands, still not "Conn"); scoring the known commands against the audio with Whisper (right when it picked, but matched plain words). **Command prints** (2026-10-11; `whisper/Sources/OperatorWhisper/Model/CommandPrints.swift`, `printPlan` in `src/routines/calibration.ts`): Cohere wrote the maintainer's "Conn" correctly in 0 of 40 calibration takes ("Korn", "Come", "Khan", "Kong"…), so commands are also matched by sound. Every calibration take for a target sends `keepPrint` (its folder, `room-<slug>` or `app-<bundle id>`); the worker stores the Whisper encoder's unit-length frames over the speech (energy span, two frames of margin) as `<data>/command-prints/v2/<folder>/<id>.print` (Float16; the encoder runs on a 5 s window, `windowSeconds`, instead of Whisper's 30 s: 33 ms instead of 200 ms per print at the same accuracy; v1 prints of the 30 s window are not read; prints are never made from audio files, so a new window needs a new calibration). Command recordings send `matchPrints`; with prints stored, the result carries `prints: {target, distance, runnerUp, seconds}`: per target the mean of its 3 closest prints, each distance the lower of whole-against-whole DTW and the shorter print inside the longer one ("Conn" inside "Switch to Conn"), path cost over length, 1 − cosine per frame. React uses it only when no rule matched the words, below `printLimit` (0.28), and records an `audio_fingerprint` decision. Whisper comes from the loaded transcriber, else the worker loads it once for prints (`printModel`, kept: about 1.6 GB while the server frees the local models). Measured on the maintainer's 80 takes (kept as audio for the measurement only, 2026-10-11; the option was removed the same day as a debug feature) (Conn 40, Claude 20, Orbit 20) and 20 plain words, leave one out: with the 30 s window, limit 0.24 gave 77/80 right, 0 wrong, 3 missed, 6/20 plain words accepted (all near sound-alikes: "Cloud", "Orbiting", "Gone", "Done", "Korn", "Come on") at about 0.2 s per print and 23 ms per match; the 5 s window at 0.28 gives 77/80, 0 wrong, 5/20 (10 s: the same at 0.28 for 57 ms; 3 s: one wrong). Matching uses Accelerate, one print per core: 1 ms per command. Prints have no delete yet: remove a folder in command-prints/v2 to forget a target. It learns how the speech model writes the user's pronunciation, so it needs no model training; a new speech model may need a new calibration. Tests on TTS clips the same day: the Dictionary as Whisper's prompt took commands from 38 to 53 of 78 but still missed "Conn"; scoring the known commands against the audio with Whisper picked the right one when it picked any, but also matched plain words ("Okay" → "Right"); neither is built. A test of Qwen3.5 4B as a fallback matcher on 34 phrases (2026-10-10) fixed spelled-like names ("Figmo", "ghost tea") but none of the Conn cases, and the name-only prompt invented targets for plain sentences; not built. Only user-entered links may run; keep file/javascript/data/about/blob/vbscript blocked in TypeScript and Swift (`openCustomLink`).

Command history (`operator.commandHistory.v1`, 100 runs / 2 MB) shows each command's steps (`StepTimeline` from the plan plus recorded attempts; `stepView.ts` owns the status mapping; never infer success from a planned step) and diagnostics that render only when opened. Saved commands (`operator.routines.v1`) come from verified runs and match by exact name, earlier request or full step comparison. The menu-bar panel shares both and opens on the last recording mode (`operator.lastActivity`). Details: `docs/routines.md`. Never bypass macOS consent or a locked desktop for live checks.

## Speech stack

Operator uses this stack: Cohere Transcribe writes, Whisper Turbo detects the language, the term fix and the shortlist propose Dictionary words, and Qwen3.5 4B decides them. operator-stt has no product switch.

- **Only the fixed models run**: no fallback to another model, no second opinion. Every result names the model and detector that decided (`route`).
- **Speech model:** **Cohere Transcribe 2** (`cohere-transcribe`, `mlx-community/cohere-transcribe-2.0-8bit` at `062c60e1…`, 2.6 GB, Apache 2.0) for dictation and commands. It knows 14 languages (`SpeechRouting.cohereLanguages`) and supports built-in auto-language detection (`<|unklang|>`). It takes no prompt, so Dictionary and screen words do not reach it (its prompt's decoder-context slot was tried with the Dictionary and changed nothing); they reach the cleanup model's reference list and the term fix. The speech gate, pause transcription, request IDs and cancel work as with Whisper. The worker still accepts `whisper-turbo` as a speech model (scripts and tests use it); the UI never sends it.
- **Language detection:** Whisper Turbo's own detection, always (`detector: "whisper"` with every `load`; the worker ignores other values). Whisper Turbo stays loaded beside Cohere (4.0 GB resident on a Mac mini (M4)). SpeechBrain (Core ML on the Neural Engine) and AmberNet were removed;, and old transcripts still name them (`detectorName`).
- **Language:** always Detect; stored `operator.language`, `operator.speechModel` and `operator.languageDetector` values are ignored.
- **Metal engine (opt-in, 2026-12-15):** Settings → General → Metal engine (`Settings.cohereMetal`, default off) sends `load` with `cohereBackend: "metal"`; `OPERATOR_COHERE_BACKEND=metal|mlx` in the worker's environment overrides it. The worker then runs Cohere Transcribe 2 Full on `whisper/Sources/CohereMetal` (its README has the design and measurements) instead of MLX: one engine's weights at a time. It falls back to MLX for Nano, without `cohere-kernels.metallib` beside `operator-stt` (`build-whisper.sh` builds it only with Xcode's Metal compiler), and for other weights; `loaded` reports `cohereBackend` and `cohereFallback`. Checks with the model: `operator-stt cohere-check` and `whisper/scripts/cohere_metal_check.py`.
- **Metal engine for cleanup (opt-in, 2026-12-15):** the same Settings switch sends `loadCleanup` with `cleanupBackend: "metal"`; `OPERATOR_CLEANUP_BACKEND=metal|mlx` overrides it, independently of `OPERATOR_COHERE_BACKEND`. The worker then runs Gemma 4 E4B on `whisper/Sources/Gemma4Metal` (`LM/MetalCleaner.swift`; the README has the design and measurements) instead of MLX: one engine's weights at a time, about half the time and 1.6 GB less memory. `cleanupLoaded` reports `cleanupBackend` and `cleanupFallback`. E2B, Qwen, a build without `gemma-kernels.metallib` or a failed load run MLX. Checks: `Tests/Gemma4MetalChecks.swift` (in `scripts/test-whisper.sh`) and `whisper/scripts/gemma4_metal_check.py`.
- **Loading** (`Worker.load`): loads Cohere Transcribe and Whisper Turbo and keeps both. `loaded` reports `model`, `detector` ("whisper"), `resident` and `activeMemory`. React reloads when `loaded` names another detector.
- **Routing** (`Text/SpeechRoute.swift`, `Worker.swift`): React sends `prepareSpeech` (`requestId`, `language`) at every `recording` event. A set language: the speech model transcribes in it (a language it lacks is an error). Detect: the worker checks the streamed session every 0.25 s on its own queue and runs the selected detector on the work queue from 1 s of speech and every 0.5 s more (`SpeechActivity`'s measure; `SpeechRouting.due`), and also every 0.5 s of recording after the last try while the audio since that try has at least 0.1 s of speech against the whole recording's noise floor (`SpeechActivity.speechSeconds(_:after:)`; the measure undercounts some real voices: the maintainer's 3.7 s Dutch dictation got one live try and counted 0.54 s of speech at the stop), one at a time, up to 30 s; Whisper's detection is padded to a 10 s window (0.22–0.25 s on a Mac mini (M4), about 0.075 s on the M4 Max), SpeechBrain takes 2–10 ms. Each try's probabilities are restricted to the speech model's languages and renormalized; the first try with p ≥ 0.9 and `mass` ≥ 0.3 decides (`minimumMass`: on the maintainer's real SpeechBrain dictations every right language had a mass of 0.4 or more, every wrong one 0.02 or less; wrong ones were short clips where the detector picked a catch-all language such as Breton or Hawaiian). A pause part detects again with 1 s more speech; pause parts never decode before the language is decided. Not sure by the stop: the stop detects once more on the whole recording (first 30 s); there a lower bar decides (`stopProbability`: top language p ≥ 0.6 with mass ≥ 0.3, after short German and Dutch switches ended at 0.65 and 0.83 with Whisper right and the previous language wrong). Below that the dictation is **in doubt** and gets the previous dictation's language (`previousLanguage`, sent by React from the newest non-command transcript, used only when the speech model knows it; `source: "previous"`, tooltip "previous dictation's language (Whisper Turbo unsure: …)"), else English (`source: "default"`, tooltip "English (no earlier dictation; …)"). The unsure detector's guess never decides; the route keeps it in `detected`. With Whisper as speech model and detector the stop pads to 30 s and Whisper's transcription reuses that encoder pass. The speech model then transcribes every part in that language; nothing else transcribes, and Detect with detection Off is an error ("Language detection is off: choose a language in Settings."). Results and `/status lastRoute` carry `route`: `model`, `language`, `source` (fixed/live/pause/stop/previous), `detector`, `detected`, `probability` (renormalized), `raw` and `rawProbability` (the detector's top language over all it knows), `mass` (the raw probability of the speech model's languages together: low means the pick is shaky), `audioSeconds`, `speechSeconds`, `detectSeconds` and `attempts` (each try with the same fields plus `second`). `/status` also has `languageDetector` and `language`. The history tooltip says e.g. "Cohere Transcribe · Dutch · detected by SpeechBrain (96% of Cohere Transcribe's languages, live; raw: Breton 60%, in-list 30%)" or "… · set in Settings"; runs from the former Automatic model show "Automatic (old): …". The worker logs each try and route on stderr (`operator-stt: route …`). Verified 2026-10-02 on a Mac mini (M4) through the protocol (a `/tmp`-only runner): a Dutch and an English TTS clip with Cohere and each detector, with Whisper and each detector, and with detection Off; all right language and text, live decisions from 1.1–1.9 s of speech. `operator-stt detect <Whisper dir> <speech seconds,…> <wav>…` measures Whisper's detection.
- **Engine** (`Model/Cohere.swift`): the 48-layer FastConformer encoder and 8-layer decoder on MLX Swift in the same worker, 8-bit weights, features and prompt as Hugging Face transformers' `cohere_asr_v2` (pre-emphasis, symmetric 400-sample Hann in a 512-point STFT, Slaney mel, unbiased per-feature normalization, the prompt with "▁" first; no dither), greedy, at most 12 tokens per second of audio + 24; recordings over 30 s split at their quietest 0.1 s before each 35 s boundary (transformers' rule). The encoder sees only the recording's length. Its relative positions are slices of one table built for a 35 s chunk (`CoherePositionTable`, bit-identical to the per-length table, `whisper/Tests/CoherePositionTests.swift`). Each decoded token's cross-attention computes only its query, from the query rows of `qkv_proj` split at load; the encoder-side keys and values keep the full projection (splitting them changed the last bits on short clips and saved at most 2 ms; 2026-11-11). `whisper/scripts/model_exactness_check.py <data>/models` checks with the cached models that every step's logits match the full projection. Text gets Whisper's loop backstop and the filler rules. `operator-stt cohere <model dir> <lang> <wav>…` transcribes files (measurements). Its output equals transcribe.cpp's on the benchmark clips. Chosen over FluidAudio's Core ML pipeline (2–2.5 min of encoder preparation on every launch on a Mac mini (M4), 12 GB peak RSS) and transcribe.cpp (16 s Metal shader compile on first launch, slower per clip, no chunking).
- **Dictionary term fix** (always on since 2026-10-03; request field `termFix`, dictation only, never commands):
- **Dictionary decisions** (Qwen post-processing; "so it is not context aware"; `Text/TermDecision.swift`): the deterministic matchers only propose; Qwen decides every replacement from the sentence. **Proposals** per sentence: the shortlist's sound-alike spans with every candidate term (`TermShortlist.spans(relaxed: true)`: "Quen" may be Qwen or Gwen; a word with a term's letters in another case may also be another term that sounds alike ("gwen": Gwen or Qwen); a capitalized word outside the 5,000 most common counts as a name at a sentence start too; "orbit's" may be "Orbit's"), the term fix's matches when it is on (merged by span and ranked like the shortlist's, so "D3 code" ≈ T3 Code wins over "D3" ≈ T3), and repeated words ("the the"); at most 5 spans and 3 terms per span, every occurrence asked. **Only Dictionary terms**: options are the request's Dictionary words, spelled as there; screen-context words never are (they reach only the rewrite prompt's reference line), and a span written exactly as a Dictionary term (same case) is never asked, so "Gwen" is no longer asked about when Qwen is also in the Dictionary. The cause: with screen context on, two OCR words were offered and taken ("Operator" → "Droinat", "snappier" → "snappy", both global). `EditMapping.record` also refuses any choice that is not a Dictionary term (it keeps the heard words). No proposals: no Qwen call (`editSkips`). Otherwise **one call per sentence**: `DecisionPrompt` (its own system prompt and 16 example turns, prefilled at load) gives the app being dictated into and lists the spans, `App: T3 Code (Alpha)` / `Text: …` / `1. "Gwen": 0 Gwen, 1 Qwen`; the answer is one digit per span by **constrained decoding** (`Cleaner.decide`: the prompt plus a forced `1: ` is one prefill; each further span is one pass over the chosen digit and the forced `\n2: `; only the digits 0…n are compared), so it is never malformed and costs about one prefill. A term is chosen when its probability among the span's options is at least **0.3** (`TermDecision.choose`; `OPERATOR_DECISION_THRESHOLD`): plain argmax kept too many real terms. **The app**: React sends `app: {name, id, category, title}` from the recording's context (operator-native adds the app's `LSApplicationCategoryType` as `appCategory`; `title` is the window title) and `appTerms` (the Dictionary words scoped to that app) with `transcribe` and `preparePause` (`DecisionApp`). The prompt uses the name only: it turned "Here in D3 code" in T3 Code into T3 Code. `OPERATOR_DECISION_PROMPT=<parts>` (measurements; default `app,nonword`) also offers `hints` (the matchers' evidence per option: "sounds alike", "same word, Dictionary spelling", "with digit", "strong suggestion" for a non-word with one candidate, "a word for <app>" from `appTerms`; notes "not a word", "also in the Dictionary"), `lite`, `desc` (bundle ID, category, window title), `usual`, `termfirst`: measured, none helped (hints added wrong replacements). Only chosen options change the text. A chosen term is a global edit for the dictation (`EditMap.scope`: global only when the new text is a Dictionary term in its exact spelling; names and other words stay local; `EditMapping` as before: text Qwen has seen is never sent again, a global edit found later reaches earlier sentences), except in text where Qwen decided that span itself (a kept "Quen" stays kept) and words written exactly as a Dictionary term (a global "gwen" → Qwen leaves "Gwen"). Results add `cleanup.decisions: [{heard, options, chosen?}]` (no `chosen`: kept), stored with the run; the history tooltip says "Qwen: kept Gwen, D3 code → T3 Code", also when nothing changed. `OPERATOR_DECISIONS=off` restores the former edit lists (Qwen answered `old => new` lines for the shortlist's `Terms:` line, narrowed by `EditMap.narrow` to shortlisted spans and repeats, also with `OPERATOR_SHORTLIST=off`, and checked by CleanupGuard; measurements only); `OPERATOR_QWEN_EDITS=off` the rewrite prompt.
- **Replaced by default** ("replace by default and let Qwen verify"; `TermDecision.replaceStrong`): a proposal whose heard words are not a word (outside the 5,000 most common) and have exactly one Dictionary term (`Proposal.strong`, the former "strong suggestion": "Milu" → Mealou, "Hauser" → Hauzer) goes into the text before Qwen runs, and Qwen is asked the other way round. Sentence rewrite gets the text with the term and an "Unsure:" alternative back to the heard words (`"Mealou" (or "Milu")`); a reply without it, a timeout or a guard refusal keeps the term. Decisions ask `"Mealou": 0 Mealou, 1 Milu` and go back only at 0.8 or more (`DecisionPrompt.backThreshold`, also applied to the server's probabilities in `ServerCleaner`). Results and the history still read heard → term ("Milu" → "Mealou"); going back leaves no edit and no global edit. Why: asked as before, Qwen kept such names (Mealou at about 0.1 in "the Milu project"; the server took it in 2 of 4 of the maintainer's dictations). Measured on the maintainer's sentences (Qwen3.5 4B, 4-bit, 2026-10-20): rewrite 6/6 Milu → Mealou and Hauser → Hauzer, and it went back for "Kaspar Hauser was a German youth…"; it still writes "my friend Mealou" for a friend called Milu. Decisions went back at 0.44–0.97 whatever the sentence, hence the 0.8 bar; they keep the term in all of these. A common word ("milo", "orbit") is asked as before.
- **Dictionary shortlist** (edits mode; `Text/TermShortlist.swift`): per sentence a deterministic sound match picks candidate terms with the span they may replace; they are Dictionary decisions' proposals (above), so only they reach Qwen. Spans of 1–3 words; TermFix's consonant skeleton must start alike and differ by at most one sound (none for keys under three sounds or several words; joined words need six letters); spelling similarity ≥ 0.55 (terms with digits need only the same sounds: "D3" ≈ "T3"), length 2/3–3/2, digits equal; a term's plural is the term; spans of common words only are skipped, except a capitalized word inside a sentence outside the 5,000 most common ("Quinn"); Dictionary decisions and the rewrite's hints also take that word lowercase or at a sentence start ("milo" ≈ Mealou, 2026-10-19); the same letters in another case or spacing ("orbit", "wire guard") are candidates. Doubled-letter differences use the sound-alike path and its common-word filter; "an"/Ann, "man"/Mann, "web"/Webb, "car"/Carr and "con"/Conn do not bypass it. React sends only the words for every app and the app's own, so sound-alikes of other apps never compete, and Operator sends all stored words (300); `OPERATOR_SHORTLIST=off` puts every term in the line (measurements). Cost: 1.4–2.5 ms per sentence with 3,000 terms on a Mac mini (M4) (`whisper-checks` prints it). Remaining limits: 300 stored words (the editor), 5 spans per sentence, Whisper's prompt (50 words, 223 tokens), and the rewrite path's 60-term reference line. With Sentence rewrite the same proposals reach Qwen as "Unsure:" hints (`PostProcessor.termProposals`), so the term fix also works there.
- **Measured (Mac mini M4, 2026-10-02, Qwen3.5 4B):** 30 context pairs (the same heard word meant as a term or not; Dictionary words plus Gwen, GitHub, Tauri, Laravel; no app) and real sentences (not kept; 44 decisions labeled by reading, all dictated into T3 Code). Default (`app,nonword`, τ 0.3): pairs 23 right, 1 wrong replacement ("going around in orbit with this problem"), 5 missed ("Gwen runs the cleanup", "Quinn is our cleanup model", "D3 code" without an app); the maintainer's 38 right, 2 wrong (grammatical repeats "that that", "dash dash"), 4 missed ("I mean D3 code" ×2, "my project orbit", "why does Gwen need"); without the app and threshold 33 / 2 / 9. 0.16 s per call (edit lists: 0.25 s median), 2.45 GB active. Live clips (16, the maintainer's settings, app T3 Code): stop → text 0.30 / 0.69 s (main 0.28 / 0.70 s), Qwen after the stop 0 s median, 0.17 s p90, Dictionary terms 54/56, 0 wrong (main 53/56), 20 Qwen calls for 120 sentences (main 3). **Qwen3.5 2B is not offered:** its probability for a term is 0.4–0.85 whatever the sentence, so it takes nearly every proposal (first iteration: pairs 18 right, 11 wrong), the context-free behavior decisions remove.
- **Downloads:** `whisper/Resources/models.json` pins Cohere Transcribe with the other models; it is on the download server like them (published 2026-10-03).
- **Measured on a Mac mini (M4, 2026-10-01, TTS set):** In short: Cohere transcribes a dictation in 0.16 s median after the stop against Whisper's 0.90 s (Whisper always decodes a 30 s window); Cohere + Qwen3.5 4B 0.49 s against Whisper + Qwen3.5 4B 1.22 s. Cohere alone gets far more Dictionary terms wrong (30% against Whisper's 7%: it writes "Quinn", "Tory", "Larival"); the term fix brings that to about 12%, Qwen3.5 4B's reference list to about 9%.

## Operator server

Run the models on a GPU machine on the network and fall back to the local models when it cannot be reached, as Diction does for its iPhone app. Design, protocol and setup: `server/README.md`.

- **Split:** the server runs only the model calls: Cohere `transcribe`, Whisper's language `detect`, Qwen's `decide` and (Sentence rewrite, 2026-10-08) Qwen's `rewrite` (bf16/fp16 PyTorch on CUDA; pinned revisions in `server/engine/operator_server/models.py`). Every rule stays in operator-stt; Qwen's decision prompt goes as token ids (`LM/PromptTokens.swift`, the same tokenizer ids; the server checks the special ids). So prompt and routing changes never need a server change, and the local and remote paths share all logic.
- **Audio:** `Server/ServerClient.swift` streams authorized sessions while they grow (the fd 3 frame format over the WebSocket) and replays only those sessions after a reconnect. A call names its samples (`SessionAudio.locate` finds the slice in a session; anything else goes as a session of its own).
- **Fallback:** not connected → the call runs locally at once; a call without an answer in time (transcribe 1.2 s + 3% of the audio, detect 1 s, decide 1 s + 0.2 s per item, rewrite 1 s + 0.03 s per token of its limit; the GPU answers in 0.02–0.3 s) → that call locally; the connection stays while the heartbeat answers and the server drops the late call (`cancel`, 2026-11-11), but a second late call in a row drops the connection. A broken connection → locally, and the client reconnects (0.5 s, then backoff to 30 s; a recording start retries at once). The worker keeps every recording, so nothing is lost. **Heartbeat**: while a dictation runs (audio grew in the last 1.5 s, or calls wait), the client pings every second; no answer within 0.5 s drops the connection, so a server that vanished without closing it (power, network) falls back at once. A connection lost during a dictation is not retried until that dictation ends; then it connects again (and a recording start retries as before). Pings never wait for the GPU.
- **Local models stay loaded** (idle memory costs no battery, only compute does; since 2026-10-20 with no setting): the local models stay loaded while the server works, for an instant fallback. The server keeps its own models on the GPU. Settings no longer has "Keep local models loaded"; a stored `keepLocal` is ignored and dropped.
- **Settings → Operator server** ( `operator.server` in localStorage: `enabled`, `addresses` "host:port, …" tried in order, `token`). React sends it with every `load` (so a worker restart has it) and as `server` when it changes; the worker answers `serverStatus` (`state` off/connecting/ready/unavailable, `name`, `address`, `latency`, `error`), shown in the row and in `/status` `server`.
- **Test connection** (Settings → Operator server): React sends `serverTest`; the worker (`Server/ServerTest.swift`, off the work queue) opens a connection of its own to each saved address, so the dictation's connection stays as it is: whether it answers, accepts the token and speaks the protocol, and a ping's round trip; then one GPU call on the first that works (Whisper's `detect` on a second of silence, 3 s timeout; it waits while another dictation of this user holds the turn). It answers `serverTest` (`addresses`, `gpu`); `serverTestRows` (`src/server.ts`) shows a row per address, GPU, and "Dictation now" (the live connection and where the last dictation's models ran). A changed address or token drops the result; no answer in 20 s says the worker did not answer.
- **Results** carry `server: {name, calls, localCalls, fallback?}`; the history tooltip says "Models on gpuhost", "Models on gpuhost, 1 of 4 calls on this Mac (…)" or "Models on this Mac: gpuhost unavailable (…)" (with a server named gpuhost). Local warm-up passes are skipped while the server is ready.
- **macOS:** connecting to a LAN address asks for Local Network access once (`NSLocalNetworkUsageDescription` in `src-tauri/Info.plist`).
- **Deployment:** the server runs as the Docker container `operator-server` (a copy of `server/` plus a `compose.override.yml` that publishes port 12330 on the addresses your Macs use; prefer an encrypted network such as WireGuard, since the protocol has no TLS of its own), with volumes for models and data; it needs about 17.6 GB of GPU memory with the CUDA graphs (`server/README.md`). Signing in: Settings → Operator server → Platform (for example `http://192.0.2.7:12332`) → Sign in opens the platform's `/device` page with a code; once approved the device token (`drd_…`) goes to the login Keychain (service `com.nckrtl.operator.server`, `src-tauri/src/server_account.rs`), never to localStorage; the device key is a salted SHA-256 of the hardware UUID. Older hand-made client tokens (server/README.md "Clients") still work until the Mac signs in. Deploy and restart as `../server/README.md` "Docker deployment" says (`docker compose -p operator-server`).
- **Web UI:** in the same container (`server/Dockerfile`, FrankenPHP), on port 12332 (put a TLS proxy in front of it for a public host name). Create or reset an admin user with `docker exec operator-server artisan app:user <email>`.
- **Diction:** port 12331 serves the OpenAI transcription API (`server/engine/operator_server/openai_api.py`, server/README.md "Other dictation apps"): Cohere with Whisper detecting the language, no Dictionary decisions, a client token as API key. Diction's gateway image can run in front of it for streaming; in Diction's Self-Hosted tab enter that gateway's address, or `http://<server>:12331` with a client token as API Key.
- **Checks:** `server/engine/test_protocol.py` (stub models) and the Swift `Operator server client` section run in `scripts/test-whisper.sh`; `warmup.test.tsx` covers the settings flow.
- **Decision models on the server:** several Qwen models can be loaded (`OPERATOR_SERVER_DECISION_MODELS`; requests name one, `ServerClient.Config.decisionModel`); the reference server loads only 4B. Qwen3.5 9B was not better and does not fit next to the speech models in bf16.
- **Before line:** React sends `decisionContext: true` with `loadCleanup`; the worker (`DecisionPrompt.useContext`) adds the `before` part (the dictation's last 60 words before the sentence, `OPERATOR_DECISION_BEFORE_WORDS`; two example turns where the earlier sentence decides) and raises the decision threshold to 0.5, locally and on the server. Both products use this context. Test sets (41 decisions, right/wrong/missed): on device 27/2/12 → 34/2/5, server 27/3/11 → 36/2/3; the maintainer's last 100 dictations: the same 6 decisions. Cost on device: +0.08–0.15 s on a Mac mini (M4) when Qwen still decides after the stop; none measurable on the server.
- **Open:** on 8 GB Macs Qwen could run on the server (the `system_info` effect still turns post-processing off there).

## Speech model for commands

Commands use the same resident models as dictation: Cohere Transcribe with Whisper detecting the language, without Dictionary or screen hints or term fix. A Parakeet TDT v3 option (and a Cyrillic-output Whisper fallback) existed from 2026-09-24 to 2026-09-30. It was ~250 ms faster, but real use showed Russian-script output on short commands and no dictionary hints, so it was removed.

## Recordings in memory

Native Mac dictations now stream a private full WAV to the review archive (see below). The following in-memory transport still serves inference. operator-native keeps each recording's 16 kHz mono 16-bit samples in memory under its request ID (`AudioSessions` in `AudioStream.swift`) and streams them while recording to operator-stt, which keeps its own copy (`SessionAudio.swift`). Transport: Rust gives each helper one end of its own pipe as fd 3 (`pass_fd` in `main.rs`) and a relay thread copies whole frames from operator-native's pipe to the current speech worker's. Frames: u8 kind (1 samples, 2 drop), u8 id length, id, u32 offset, u32 count, count × i16, little-endian. `offset` makes delivery idempotent: the receiver skips samples it has and ignores a frame after a gap. The writer sends from each session's buffer with a cursor, so a slow reader never grows a queue; stdout stays protocol-only.

- `audio` carries `samples` (no path); `transcribe` sends `samples` (the count) and the request ID names the session; operator-stt waits up to 10 s for the last samples (`The recording did not reach the speech engine.` otherwise; 0 samples is `The recording is empty.`). `preparePause` reads `[offset, cutSample)` of the live session (waits up to 2 s). Imports still send `path`.
- Lifetime: React sends operator-native `releaseAudio` after the matching result or error and on cancellation after recording (a cancelled recording is freed by operator-native's own `cancel`). operator-native then frees its copy and sends a drop frame; operator-stt frees its copy after each transcription anyway. Both keep at most 4 sessions (oldest released first).
- Restart: when Rust starts a new speech worker it asks operator-native to `replayAudio` (every kept session again from offset 0). React treats a speech worker `exited` during arming/recording/transcribing as recoverable up to three times per recording (`MAX_SPEECH_RESTARTS`): it reloads at once (without changing the state) and, if the transcription was already sent, sends it again after `loaded` through `waitingAudio`. The fourth exit fails the recording. A speech worker `error` that names no recording (a failed `load`) does not end a recording either: it shows the error, recording goes on, and the stop loads the model again (`run`). Native errors (no microphone) still end it.
- **helpers.log** (app data folder, 2026-10-04): Rust appends every helper stderr line (server connects, losses and fallbacks, errors, operator-native's `recording <id> started/stopped/cancelled (<reason>) after <s> s, <samples> samples`) and every unexpected helper exit, with the UTC time; never transcripts. At 1 MB it moves to `helpers.log.1` (`src-tauri/src/helper_log.rs`). Read it first when a dictation went missing.
- Supervision (`src-tauri/src/supervisor.rs`): when a helper stops on its own, Rust emits `exited` (`restarting`) and starts it again after 0.5, 2 and 5 s; a fourth stop within 60 s gives up and emits `workerFailed` (the notice shows Retry, which calls `retry_worker`). After each restart Rust emits `restarted`; React reloads the model for the speech worker. A command sent during the backoff starts the helper at once; after giving up, `send` fails until Retry. A new operator-native gets a new audio pipe and relay thread. If operator-native stops before it handed over a recording (arming, recording, or stopping), that recording is lost and fails cleanly (completion waiters get 500); a transcription already in the speech worker finishes, and a paste the old helper was preparing ends as "Not pasted". A hung (not exited) helper is not detected. Both helpers write with `write(contentsOf:)` under `try?` (never `FileHandle.write(_:)`, which raises an Objective-C exception and aborts on a closed pipe) and ignore SIGPIPE; each exits at once when Operator's process ends (a `DispatchSource` process-exit watch on its parent), so no orphan stays behind. The installer opens the app once with `open -g` (LaunchServices never starts a second copy of a running bundle) and only waits after that.
- Test input: `OPERATOR_TEST_AUDIO=<audio file>` (env, read only when set) makes operator-native feed that file in real time, then silence, instead of the microphone, through the same meter, pause detection and sessions; it skips the microphone permission check. Start the app with `open -n <app> --env OPERATOR_TEST_AUDIO=...`. the headless test Mac has no microphone; this is how the path was tested end to end (2026-10-01, release build as Operator Dev with a fresh data folder: pause transcription, a worker killed mid-recording and mid-transcription, a stop before the model loaded, a stop during arming; paste skipped because Operator itself was frontmost). The Local API cannot switch pause transcription on; the Silero end-to-end run (2026-10-01) used a local test build with its default on.
- Checks: `scripts/test-audio-stream.swift` (frames, replay, release, limit, AVAudioFile-identical samples), `Checks.swift` (session store, frame reader, pause cache on memory), coordinator tests in `warmup.test.tsx`, and `protocol_golden.py` (streamed pause session identical to the Python worker's file-based results; memory = file; replay; late samples; drop).

## Optional pause transcription

Settings has **Transcribe during pauses**, persisted as `operator.pauseTranscription`:
on for new Operator installs (stored once, `src/defaults.ts`), off when unset (older
installs); always on (no setting since 2026-10-03). It applies only to ordinary dictation, never voice
commands. operator-native finds pauses with Silero VAD while recording
(`PauseVAD.swift` on FluidAudio, `PauseRule.swift`; the maintainer approved it for pause detection only). The model, FluidAudio's Core ML
`silero-vad-unified-256ms-v6.2.1` (MIT, `native/Models/silero-vad/`, shipped as
`Resources/silero-vad/`), loads on the CPU at the first such recording and stays
loaded (`.cpuOnly` on purpose: with the Neural Engine allowed, Core ML still places all
its operations (fp32, LSTM) on the CPU, at the same 1.4 ms and CPU time per chunk);
nothing runs between recordings or with the setting off. Exact
4096-sample chunks (never padded: FluidAudio's padding flips decisions) with a
running peak gain to -6 dBFS (max +30 dB) go in order to one task. After speech
(≥ 0.5), four chunks from the first one below 0.35 (1.024 s) make a pause; the
cut lies 350 ms before the detecting chunk's end. `audioPause` sends
`cutSample` and `endSeconds`, React forwards them in `preparePause`, and the
speech worker (`PauseCache` in `Text/Audio.swift`) decodes up to the cut when at
least 4 s of unprocessed audio precede it (no PCM check) and caches completed
phrases in memory. Every part passes the energy gate. At stop, the `audio`
event carries `speechEnd` (where Silero last heard speech; operator-native waits up
to 300 ms for the queued chunks); without speech after the last cut the worker
skips the silent tail, which Whisper otherwise turned into an invented sentence. Silero never
scores the last partial 4,096-sample chunk, so the tail counts as silent only when the energy of
the last full and partial chunk agrees (2026-11-11, the rule SentenceWindow already used): a short
last word after a pause is decoded; a breath earlier in a long silent tail stays skipped.
Silero also gates audio before language detection and every local or server-backed decode
(`Text/SpeechPresence.swift`), including live passes. The energy check rejects silence cheaply;
Silero distinguishes speech from noise that clears that check. Its bundled 256 ms model combines
eight short decisions: one weak spike from the recording cue, breath or key noise is insufficient.
The worker accepts a clear probability (at least 0.8), or three consecutive independent chunks
at least 0.5. An overlapping final chunk cannot count again toward that duration.
No speech returns an empty result
without calling Cohere or Whisper. It uses the bundled CPU model and peak gain, with exact chunks
and an overlapping final chunk to keep words just before stop. It never trims audio or filters
phrases after decoding. Model failure and clips under 256 ms fail open. Nothing runs while idle.
`scripts/test-speech-presence.sh` proves noise, breath, clicks and silence never call the decoder,
and checks spoken phrases at normal and quiet levels. For explicit microphone validation only,
launch the app with `--env OPERATOR_TEST_CAPTURE=<existing private directory>`: the worker writes
the first six seconds of each stopped recording as PCM WAVs (0600), and logs its request ID and
filename. Normal native Mac dictations retain full audio in the review archive; this test flag is separate. Disable the flag after testing and remove the
captured audio. `operator-native
--pause-check <wav>...` runs files through the same path (tests, replays).
Live cost on a Mac mini (M4): about 5 ms of operator-native CPU per second of audio (each
256 ms chunk wakes an idle core for about 1 ms); none between recordings.
The worker reads the recording's in-memory samples; every sample stays until the
final result. On stop, the worker decodes the remaining tail, cleans the combined text once, then emits the sole final result.
There is no partial history or paste. Recording feedback stays in recording mode.
**Stream text ( off by default; Settings → General → Stream text, `operator.streamText`):**
each pause pass also sends `streamText` with the words so far (committed sentences plus the open
one, `SentenceWindow.preview`). Operator shows them in the status card and on the recording pill.
The paste at the end is still the one full transcript. Operator has no switch and never sends `stream`.
One background request may be in flight; failures or changed prompts fall back
to full transcription. Session IDs guard stale events and cancellation. Keep
dictionary/context identity checks and all-sample continuity. See
`docs/pause-transcription.md` for thresholds, research, tests, measurements and limitations.
**Live transcription (Cohere Transcribe, 2026-10-02; `Text/SentenceWindow.swift`):**
the window starts again only at a confirmed sentence end (below) or after 30 s; Silero's pauses (at
least 1 s: four quiet 256 ms chunks) and short gaps between sentences never cut it (a full cut at a pause inside a phrase made the words before it a sentence of their
own, "tester of your. Bad code."; periods inside phrases
6/60 → 1/60 on the Mac mini and on the GPU server, 7/38 → 0/38 on long clips, the 1 left is Cohere's own;
`OPERATOR_PAUSE_CUT=1` restores the cut for measurements). operator-native's `SentenceRule` (`PauseRule.swift`) still finds them
(20 ms frames of the raw samples: silent when ≤ 10 dB over the noise floor, the 5th percentile so
far, and ≥ 25 dB under the loudest frame; after 200 ms of silence, with Silero in speech and ≥ 2 s
since the last hint; none in a noisy room; Silero cannot see these gaps) and sends `audioPause`
with `sentenceCut: true`. Each hint makes the worker transcribe the **open window** again: all audio
since the window start, so Cohere always has the context and punctuates as without cuts. React
keeps the newest hint while one is in flight and sends it when that is ready (a
sentence hint never replaces a waiting Silero pause). **Commit**: a sentence is
committed as soon as a pass has the next sentence started after it (Cohere heard the speaker go on
and still ended the sentence there); the last, still-growing sentence never is. Later passes still hear committed audio, but
only the words after the committed ones count (`Sentences.remainder` aligns them by word edit
distance; at most one word in eight may differ, else the pass commits nothing). Each committed
sentence with Dictionary proposals (or a repeated word) gets one Qwen call that decides them (see
Dictionary decisions under Speech stack; the dictation's mapping means a sentence Qwen has
seen is never sent again, and global edits apply to every sentence). Open sentences are cleaned
ahead, so a sentence that commits (or is new at the stop) unchanged reuses that result. With
`OPERATOR_QWEN_EDITS=off` Qwen rewrites the sentence as before, with the cleaned sentences since the
last real pause as `Before:` (60 words). **Window start** (stop latency): where a
pass ended exactly after sentences a later pass starts with, that audio position is a known
committed sentence end (Cohere heard the speaker go on and still ended the sentence there; a gap
inside a sentence never qualifies), and the window starts there at once (`rollAfter` 0;
`OPERATOR_WINDOW_ROLL=8` restores the former rule, only at a Silero pause or past 8 s, which left
7–14 s open at the stop; Cohere costs about 0.027 s per second of audio on a Mac mini (M4)). Passes that ended
after the new start keep their text after the dropped sentences, so the next pass can confirm the
newest end. Committed sentences with no known end (SentenceRule finds no gap between many
sentences) get one from the audio (`locateEnd`): the quietest 100 ms within 1.5 s of where their
share of the letters puts it, accepted only when Cohere hears exactly the committed words before it
(ending a sentence) and exactly the open words after it (two short passes during the recording;
`located`, `unconfirmed`; `OPERATOR_LOCATE_END=off`).

**Local Cohere verification.** Full and Nano encode the current audio and use the previous pass's
token IDs as a draft. After the load-time exactness check passes, the decoder verifies up to 64
inputs at once with row-exact projections and short attention groups. It trims rejected self-attention
keys and values at the first mismatch. A top-two logit margin below 0.5 triggers a serial retry
of that row, including its cache entries. A failed load check keeps decoding serial.
`SentenceWindow` reuses recognition for identical sample ranges and PCM, including both
`locateEnd` probes. Cleanup reuse requires the same raw sentence and preceding cleaned context.
The window clears both caches when the dictation changes.

**Self passes** (`SelfPass`). After the first hint, the worker checks every 0.25 s while the queue
is idle. At the default cadence, 2 s of new speech can trigger one interruptible local draft.
It commits no text and moves no boundary. Stop can cancel it and still uses the normal final
audio and silence checks. At 4 s of speech the regular pass runs the same `update` as a sentence
hint, even if a single packet crossed both thresholds. Both use the quietest 100 ms of the
newest second. Only the regular pass can advance the window to a confirmed end. Stop can wait
for a running regular pass. `OPERATOR_SELF_PASS=<s>|off` changes the cadence or disables self passes.

**Tail preparation** (`TailPrep`). Typical stops follow 0.42 s of silence
(median), but most ran Cohere and the cleanup model after the stop: a pass needs a hint or 4 s of
speech. The app sends the stop's request without audio when the recording runs (`prepareTail`,
built by the same `stopRequest` as `transcribe`; again when the screen context arrives, and after
`prepareSpeech` when the worker loads during the recording: a restarted worker has no route). After 0.2 s of silence that follows 0.1 s of new speech (20 ms frames against
SpeechActivity's threshold; one stray loud frame allowed) the worker runs a tail pass: Cohere on
the audio the stop would transcribe, then the stop's cleanup calls. It is disposable. It commits
nothing, records no pass, moves no window, decides no language, shows no text and answers
nothing. It ends for the stop, for other work and when the speaker goes on (Cohere between
decoder steps, the rewrite between passes, variant decisions between items; a running encoder pass
or prefill finishes first). Each stored request has a token (`TailRequests`): a pass scheduled
before a cancel (`discardPauses`), the stop or a newer request does not start, and a pass never
waits for audio (`SessionAudio.available`). It reads its own dictation's edits but never starts or
replaces the edit mapping (`DictationEdits`), and checks that the window is free or its own before
it builds anything.
It is lossless. The stop still transcribes the exact final audio, with the tail pass's tokens as
its draft (verified in the decoder). It takes a tail pass's cleanup result only for the same call:
the same text and context, and the same settings (`tailSettings`: model, language, Dictionary
words and details, screen context, app, layout, cleanup model, its mode and load). Results a
hint's pass would not have had never count as drafts, so the stop joins sentences as before.
Another request at the stop (`PauseCache.identity`) drops everything, as before. No tail pass
runs with the Operator server or in a window that holds another dictation; with edits
(`OPERATOR_QWEN_EDITS`) it runs Cohere only. `OPERATOR_TAIL_PREP=off` disables it (no request is stored, no digest is made); `OPERATOR_TAIL_SILENCE=<s>` sets the
silence. Results add `pauseTranscription.tail`: `passes`, `stopped`, `cleaned`, `seconds`,
`stopCleanupCalls` and `match` (the stop heard the tail pass's words).
`whisper/scripts/tail_prep_check.py` checks it through the protocol with the real models.
So the sentence before a pause is still heard
with what follows (no seam). Without a known end the window stays open across a Silero pause; only
30 s (`limit`) is a full cut (everything before it is final). `OPERATOR_WINDOW_OVERLAP=1` keeps one confirmed sentence before the
open text as context (measured: 0.12 s slower at the stop for 0.4 points less error; off).
**Stop** (only the last sentence): the window starts at the newest known committed sentence
end, so Cohere hears the last sentence or two, whatever the dictation's length; it transcribes them
once more, unless the audio after the newest pass has under 0.1 s of speech against the whole
recording's noise floor (then that pass's text stands, also from a pass the stop interrupted;
`reusedPass`, `afterPassSpeech`; a slice alone has its floor inside the speech and counts last
words as silence). The newest pass's finished open sentences (heard with more context) stand where
the stop's text ends a sentence after the same words, with the same last word (`Sentences.keep`,
`keptOpen`; before 2026-10-03 words said after the pass that Cohere joined to that sentence, "on
my Mac?" after "on my?", fell within the one-in-eight tolerance and were dropped). Sentences cleaned ahead unchanged keep that; the rest go
to Qwen only with Dictionary proposals or a repeated word, in one call. Results
add `stopTranscribeSeconds` (Cohere at the stop). A tail with under 1 s of speech after a full
cut is transcribed together with the window before it (Cohere writes "Thank you." for a breath or a
click when the speech gate lets one through; silence and noise are gated); a silent tail
(`speechEnd` before the window start, and under 0.1 s of speech in the last full and the partial
256 ms chunk, which Silero cannot judge) is skipped. The worker skips hints that arrive after the
stop's `transcribe` (its reader thread notes the stop) and commits nothing more in a running pass.
Results add `pauseTranscription.passes`, `rolls`, `sentences` (committed during the recording),
`stopSentences`, `stopCleaned`, `drafts`, `reused`, `joinedTail`, `reusedPass`, `selfPasses`, `selfSeconds`,
`liveSeconds` (all window passes during the recording); `segments` counts
full cuts. **Warm-up** (any speech model): a `prepareSpeech` (recording start) after more
than 2 minutes without work first runs throwaway passes through the loaded models (Whisper's
detection on 0.5 s of silence when Whisper detects, Cohere on 0.5 s of silence, one Qwen step on a
copy of the fixed prefix: `Cleaner.warm`, the dictation's reference stays), logged on stderr;
`OPERATOR_WARM_AFTER=<s>` or `off` for measurements. A first dictation after 67 minutes was
slower (0.48 s against 0.16 s warm). On a Mac mini (M4) 5 minutes of idle cost nothing with or without it
(0.46 s both; the warm-up takes 0.36 s at the recording start); check on a real Mac after a long break.
Whisper as speech model ignores sentence hints and keeps Silero pause parts (a pass would decode a
whole 30 s window). `OPERATOR_SENTENCE_CUT=<min s between hints>,<gap ms>,<floor dB>,<peak dB>` or
`off`, `OPERATOR_WINDOW_ROLL=<s>`, `OPERATOR_CONTEXT_SENTENCES=<n>` and `OPERATOR_LIVE_WINDOW=off` (the
former sentence-cut parts) are for measurements. Measured on a Mac mini (M4, 16 continuous TTS dictations of
12–53 s, English and Dutch, 23 Dictionary terms, everyday settings):
stop → text 0.28 s median, 0.65 s p90, 0.26–0.29 s median
in every length band (main before: 0.96 / 1.65 s, 0.68 s at 12–16 s to 1.21 s at 50 s); Cohere
after the stop 0.25 s median on 7.3 s of audio (main 0.38 s on 12.3 s); Qwen after the stop 0 s
median (main 0.57 s). Error with punctuation and case 4.2% (main 4.3%). With Dictionary decisions
(same clips): stop → text 0.30 / 0.69 s, 20 Qwen calls for
120 sentences, Qwen after the stop 0 s median, 0.17 s p90, Dictionary terms 54/56. Limit: where the last gap hint came long before the stop (about 10 s in 2 of 16
clips), the stop still hears that much. The window's first measurement had no seams ("directly, which
makes", "Horizon queue"), against sentence cuts and no cuts.
`/status` adds `pauseTranscription`, `pausePreparedSeconds`, and
`lastPauseTranscription` (counts/timings only). With post-processing on, each
prepared part is also cleaned right after it is decoded (see Post-processing). These describe preparation, not
proof of transcript accuracy or accepted paste.

## Microphone selection

Settings → Microphone lists CoreAudio input devices (hidden devices excluded) plus System default. The helper emits `microphones` at launch, on `{"action":"microphones"}`, and when devices or the default input change. React sends the saved UID with each `record` command. `MicrophoneCapture` uses an input-only AUHAL unit (EnableIO input on, output off) bound to the chosen device ID, or the current default input ID. Do not switch to AVAudioEngine: it created a `CADefaultDeviceAggregate` from the default input and output, which opened the AirPods microphone even when the MacBook mic was chosen. That forced Bluetooth headset mode, interrupting music and delaying recording start. The I/O callback only renders, into preallocated memory, and commits each block to a lock-free single-producer, single-consumer ring (`RenderRing`; no allocation, lock or Objective-C call on the real-time thread, 2026-11-11); a user-data dispatch source wakes a serial queue, which converts each block, exactly as the device delivered it and from two reused input buffers, to 16 kHz mono with downmix and hands the floats to `CaptureBuffer`, which keeps the meter and the audio clock and appends 16-bit samples to the recording's session (rounded like AVAudioFile, so they equal the former WAVs). Levels are linear RMS of 40 ms slices, matching the former AVAudioRecorder power scale. Slices are queued (max 4) and released one per meter tick, holding the last value when none is ready. Never report zero between buffer bursts: the overlay's fast attack turns that into jitter. `stop()` stops the unit and drains the ring and the conversion queue before `audio` is emitted. The meter sends one level per 20 ms; the Mac computes no band spectrum (the bars draw from the level; the iPhone keeps its own `ios/App/VoiceBands.swift`). The unit is built and initialized ahead of time (`prepareMicrophone`, sent by React when the helper comes online and when the setting changes) and reused across recordings, so a recording only points it at its session and starts the device; it is not running between recordings. `stillValid()` checks that the device is alive, still the default when no UID is chosen, and has the same rate and channels; a reused unit that fails to start is rebuilt once. Device or default-input changes drop and rebuild it (after the current recording). Bluetooth inputs are never held while idle: they are built per recording as before. A disconnected chosen device falls back to the system default; the `recording` event's `inputDevice` reports the actual name, Bluetooth flag and `fellBack`. Choosing a wired or built-in input avoids switching AirPods to their lower-quality headset mode.

## Open at login

Settings → Open at login calls `login_item_status` / `set_login_item` in `src-tauri/src/login_item.rs`, which use `SMAppService.mainApp` through objc2 (ServiceManagement framework). macOS owns the setting: it appears in System Settings → General → Login Items and is not stored in localStorage. `requiresApproval` opens that settings page and shows a hint. `notFound` is reported for a never-registered main app, so the switch treats it as off and still allows registering; registration errors are shown under the switch. It is off by default. The registration is tied to the installed bundle's path and signature, so keep `~/Applications/Operator.app` and the stable signing identity.

## Ideas for later (not started)

- **Polished mode with a cloud model:** a separate mode (own shortcut, or per app such as Mail) for text meant to be read by people. Call a fast model (e.g. Claude Haiku) through its API directly, not through a CLI harness: open the connection and send the cached prefix (instructions, Dictionary words, screen terms, active app) at recording start, send pause parts as they finish, close after paste. Opt-in, needs internet, falls back to the local text when offline or slow. Measure latency first.
- **Bundle the models:** ship Whisper Turbo and Qwen3.5 4B inside the app (about 4.7 GB) so first launch needs no download and Post-processing is a plain choice; larger models stay downloads. Needs delta updates (e.g. Sparkle) so updates don't re-download the models.
- **More app context for post-processing:** the reference line is now prefilled during the recording (see Post-processing). Putting the app name and window title into the reference was measured and hurt (the model inserted the app name); app context needs another prompt form (e.g. a separate, clearly non-content line) and a new measurement. Possibly per-app style hints later.
- **Guard leniency:** "check if quen runs on towery and ping fork smith" → "… and Forksmith?" was accepted (Qwen3.5 4B dropped "ping"). The two-word deletion allowance is too loose for content words.

## Server transcript history

When self-hosted transcription stays enabled for the same account, Operator sends each nonempty final dictation to the signed-in platform's
`POST /api/devices/transcripts` through `server_transcript` (Keychain token, main window only).
The payload includes the recording ID, final text, destination application name and bundle ID,
creation time, language, audio length and transcription time. Commands stay local. The local
history is saved first and remains available if the platform write fails. This currently has no
retry/backfill for failed desktop history uploads. Coordinator coverage is in `warmup.test.tsx`.

## Dictation and commands

Operator includes Stream text, Sentence rewrite, Paragraphs and lists, Operator server,
device sign-in, Dictionary sync, transcript upload and voice commands in one application.

### Held deployment identities (Operator rename, 2026-10-13)

Native `ProductIdentity.swift` also owns the repository URL and model CDN base URL. TODOs name
The maintainer's deployment/migration decisions. `sync-product-identity.py` generates the helper build’s
CDN text file. The legacy Rust shell retains matching held identities with TODOs. Do not move
remote repositories, hostnames, CDN files, database tables or columns during this rename.
The iOS identities are in `ios/Shared/ProductIdentity.swift`; its generator and VM tests are
documented in `ios/AGENTS.md`. Server environment fallbacks and deployed Docker volume identities
are documented in `server/README.md`.

## Review hardening (2026-10-14)

The native audio writer retries `EINTR` and pipe backpressure. A broken native fd-3 pipe exits
the helper so the supervisor reports the lost recording and restarts with a fresh pipe; it must
never silently accept later recordings with audio streaming disabled. Samples remain in bounded
8,000-sample frames, independently of CoreAudio callback size. OCR cancellation checks use a
locked generation token and never synchronously wait for the main queue. Control settings use
unique owner-only temporary files for atomic saves. Coverage: `scripts/test-audio-stream.swift`
and Core's cancellation and control tests. Server sync isolation is enforced at the engine;
`DictionarySyncPass` consumes only the authenticated owner's response.


## Exact-reference cleanup cache (2026-10-24)

Successful dictation retains one in-memory cleanup reference prefix. Reuse requires equality of
the complete reference, including ordered Dictionary terms, screen terms and any language line.
Each cleanup call copies the KV state; generated text, sentence context, edits and layout are not
retained between recordings. Cancellation, errors and model unload still invalidate the prefix.
Local and remote Auto-detect with profanity filtering skip the unusable auto-language prewarm and prepare
the resolved reference on the first cleanup call. Fixed-language preparation stays unchanged.

`whisper/scripts/remote_worker_regression.py` extends the disposable Worker regression harness
with a loopback WebSocket peer. It checks skipped remote prewarm, resolved-prefix reuse, real
eviction/re-registration, reconnect, local fallback and cancel ownership. Only the test copy
adds deterministic speech and introspection; the shipping worker has no test flag.

## Bounded wired model memory (2026-10-24)

The speech worker wires the active MLX stack on Metal 3 hardware: selected speech,
Whisper when required by Auto-detect or voice commands, and enabled Qwen cleanup.
The budget follows active allocations plus 1 GiB of measured working/cache headroom,
rounded to 64 MiB and capped by the lower of one third of physical RAM and Metal's
recommended working set. Disabling/unloading models lowers the budget; no local
models means zero. Refusal or unsupported hardware does not fail dictation.
This is an allocator budget, not a claim that named weight tensors or the whole
process are pinned, and it does not reserve CPU/GPU time.

`WiredMemoryPolicy.configureRefresh()` runs before MLX access. The narrow upstream
residency-refresh backport in `whisper/patches/RESIDENCY.md` renews residency once
per second without GPU work. Explicit `MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS`
overrides remain available for diagnostics. Sanitized stderr diagnostics report
requested/applied budget and active bytes; actual physical wired bytes require
OS measurement and are not inferred from setter success.

Run `bash mac/scripts/test-wired-memory.sh` from the root for policy/limit checks.
Physical-Mac acceptance uses synthetic audio/text, paired workers and OS residency
measurements under bounded memory monitoring. The 2026-10-24 build was also
tested directly on a physical Mac; this does not change the normal VM build rule.

## Pause-to-stop handoff (2026-10-25)

A completed pause keeps allocator scratch buffers only when its matching stop is already
queued and the existing cache cap is respected. Finalization, intervening requests and
errors release retention; wired-budget refresh remains enabled. This is transient reuse,
not an additional permanent memory reservation or a cache of generated text.

After stop, optional Cohere boundary discovery may end between stages or tokens. It never
rolls the audio window on incomplete left/right evidence. Ordinary transcription and active
Qwen cleanup still finish normally; prompts, context and exact draft keys are unchanged.

`scripts/test-whisper.sh` includes interrupted-boundary/finalization checks.
`whisper/scripts/stop_handoff_regression.py` instruments an explicitly disposable worker
copy for real-model malformed-request, cancellation, error and unload/recovery checks;
its `--disable-buffer` variant is an expected-failure control. No test flag ships.

Before revisiting these optimizations, measure first. Small measured gains may justify moderate
code; do not weaken transcription quality or add unrelated timing medians to claim a gain.

## Screen reference for Qwen (2026-11-02)

Qwen has a separate screen selector, Vocabulary.cleanupDetails. Whisper still uses
promptDetails with its original 96-screen / 223-total token limits. Cohere takes no
speech prompt. The cleanup reference keeps the first 60 valid, unique Dictionary terms
(OPERATOR_REFERENCE_TERMS still overrides that Dictionary cap for measurements) plus
up to 320 screen tokens, counted with the loaded Qwen tokenizer. All Dictionary entries
still participate in term decisions and guard/profanity protection.

Distinctive screen words come first in OCR's nearest-first order, using at most half
the screen budget. The remaining room admits nearest-first runs of up to three words
between stop words, punctuation and line breaks. Common words such as "Swamp serve"
are allowed; pure numbers and words shorter than three characters are omitted.
Dictionary and screen duplicates are removed case-insensitively. OCR stays bounded to
8,000 characters. Screen text remains reference data, never prompt instructions.

Recording-time preparation and Stop call the same builder with the request's configured
language (including Auto), independent of the speech model's detected language. A request
selects once for its sentences and report, and the worker reuses the result for the same
dictation while everything it reads (context, Dictionary, language, tokenizer) is unchanged.
Exact-reference KV reuse is unchanged. Selection counts a candidate as the selection's tokens
plus its own ", term" when Qwen3.5's split pattern cuts after the selection's last character
(a letter, mark or number), and stops once nothing can fit; other patterns count the whole
join. Checks.swift compares the selection with a frozen copy of the former code (2026-11-11).
Settings' Words chosen shows the selected Qwen screen terms, and its full preview shows
the Reference line; counts use Qwen tokens. Cleanup off, unavailable cleanup, and
Dictionary-only mode do not claim that screen terms reached a rewrite.

Checks: scripts/test-whisper.sh, Core Swift tests, and the disposable real-Qwen
whisper/scripts/screen_reference_regression.py harness.


## Mac transcription review (2026-11-04)

Main Transcriptions adds Review and play recording. The flyout keeps its quick-copy behavior.
`TranscriptArchive` stores each dictation in indexed SQLite under `state/transcription-archive`;
`runs.json` is imported once without inventing missing originals. The flyout is bounded to 100;
Browse archive uses cursor pages (50 results, at most 500 scanned records per search page).
Only one page is loaded. Deletion removes that run's recording, stages and correction history,
with a tombstone preventing a late writer from restoring it. Commands are excluded. Empty
results are retained for review in the archive but omitted from the quick-copy feed.

`RecordingArchive` writes original full capture PCM on its own serial disk queue, during capture.
The stop finalizes a private WAV without waiting on the paste path. Its lifetime is independent
of `AudioSessions.release` and replay. Names are derived from SHA-256 of the stable run ID;
legacy arbitrary audio paths are never opened. A full partial WAV can recover only when its
byte count matches the stopped recording's expected sample count. Other partial/missing/failed
recordings are labelled honestly. No periodic purge applies to this archive. Short cancellations
are discarded; existing cancelled-long-dictation behavior retains the transcription and audio.

`ReviewTrace` records local Cohere chunks before trim/join, speech responses before loop suppression
and filler rules, and
actual Qwen inputs/outputs before validation and unit symbols. Every call, live draft, boundary
check and fallback is separate; the assembled recognition text is explicitly labelled as
stitched/rule-processed, never raw Cohere. Exact prompt tokens and loaded local revision are
retained where available. Remote revisions are unknown. Settings, Dictionary details and relevant
context accompany requests; no server credentials enter evidence. Experimental edit-mode prompt
tokens are explicitly unavailable. Diagnostics remain bounded but review evidence is not capped.
Remote recognition is the exact server response; untrimmed remote decoder text is unavailable.
No extra inference is used to manufacture missing evidence. Pending records recover after restart
as interrupted dictations with no invented final result.

Recognition and formatting targets append separate dated correction records. Untouched predictions
are not approved. Approve unchanged is explicit and validated against the original. Each formatting
label saves its exact input snapshot and source, even if recognition is corrected again later.
These edits never paste, rerun or train anything. Evidence, audio and review labels stay local;
existing optional final-text upload behavior is unchanged. Update `docs/privacy.md` with changes.
See `docs/transcription-review.md` for validation and limits.

The Dictionary word editor labels variants **Commonly mistaken for** and the optional note
**When to use**. Suggestions (a spelling of an existing word, an app-specific phrase or a new word)
require edits in at least two separate recordings; several edits of one recording count once.
Each qualifying review edit links to an active recognition fault. Keep older corrections,
untouched approvals, formatting edits and deleted or interrupted runs out of the evidence.
Dismissals stay local. Save a suggestion only on explicit approval.

`observed_edits` in the archive holds corrections made to pasted text in other apps
(`TranscriptHistory.recordObservedEdit`). They are evidence for
suggestions only: never write them to `corrections` or `faults`, or show them as review labels. The
heard words come from the raw Cohere `recognition` stages when the neighbouring words fix one place
there, else from the pasted span. An explicit review outranks an observed edit of the same words, and
marking a transcription correct withdraws its edits. New words and observed edits need the bundled
common-word list (`CommonWords`): one common word for another ("send" → "sent") is a revision.
See `docs/dictionary-notes.md` and the isolated `OPERATOR_UI_DICT_SUGGESTIONS=1` demo.

**Learn from corrections** (`Settings.learnFromCorrections`, off by default, in Dictionary) records
them. `paste` carries `watchCorrections` only with it and the Dictionary on. Once the paste check
says `landed == true`, operator-native's `CorrectionWatcher.swift` reads the pasted span ± 40 UTF-16
units after 0.25 s (baseline: the pasted text must be there as sent) and at 3, 7 and 12 s, and an
edit again 1.2 s later. Before every read: no secure input, same frontmost PID, the same focused
element (`CFEqual`), not a secure field; any doubt ends the watch. An `AXObserver` also ends it when
the focus or the app changes between reads; an app that cannot be observed is not watched. The
changed span must end exactly where the text after the paste starts (length and a hash of its first
20 units), so an undone paste or typing next to it is no correction; a span that is gone or cannot
be placed ends the watch. An intact paste with text typed at its edge is no correction either. A
span without an unchanged word needs a word next to the paste and a closer likeness, or a cleared
and refilled chat field would count. For a paste over a selection, `noteReplaced` reads that text
once, after `pasteKey` was sent so ⌘V never waits, and keeps hashes of its words. All of that text
back in the span means Undo and ends the watch; part of it does not, since a new sentence often
keeps a name. If the paste landed first, the words are unknown and a correction needs an unchanged
word of the paste. An Undo followed by retyping words of the paste before the next check looks the
same as a correction and counts. Between checks it keeps the transcript, hashes and lengths, never
editor text, and it logs nothing. `observedCorrection` carries only the one or two changed words.
The coordinator accepts it for the newest paste only and sends `cancelCorrectionWatch` when either
switch turns off; `record` and `paste` cancel in the helper. Checks:
`scripts/test-correction-watcher.swift`.
