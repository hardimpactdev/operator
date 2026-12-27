# Operator for iPhone (prototype)

A notes app and a keyboard that dictate through the Operator server (`../server`). No speech models
on the phone. Own app (not a Dictus fork), notes on the Operator server for now.

## Parts

- `App/`: the app. `NotesView` lists notes; the record button records a note. `NotesStore` keeps a
  copy of the server's notes in the App Group (`notes.json`) and sends offline changes on the next
  sync. `OperatorServer` calls the server's port 12331 (`server/README.md` "Other dictation apps",
  "Notes"). **Dictations stream**: `DictationStream` sends the recording to
  `/v1/stream` while you talk (100 ms messages, from `Recorder`'s sink), so the stop waits only for
  the text; the server cuts nothing at pauses. Settings → "Pause before a phrase" (0.2–3 s,
  default 0.25) is sent with each dictation (`{"type":"start","pause"}`); the server waits that
  long before it sends a phrase. A phrase the keyboard never inserted is not lost:
  the stop still carries the whole transcript, and the keyboard types that when it has no phrase
  yet. **Tail first** (2026-11-11): after phrases, the server sends the tail at the stop before it
  transcribes the whole recording (`{"type":"tail"}`); a keyboard dictation with a delivered phrase
  publishes its result from it at once (`spoken` = the phrases and the tail). The final result then
  only updates `lastResult` (Save as note); it is never typed again, and a stream that fails after
  the tail does not upload (`diagnostics.lastDictation`: `tailFirst`, `stopToFinalMs`, path
  `stream-tail`). **Notes and Stream text off: the whole-recording text** (as before builds 37/38): builds 37 to 43 typed or saved the phrases and a tail joined, each
  transcribed alone, which added "Thank you." and stray words; now what is typed or saved is the
  single whole-recording result, with the server's closing filter. It arrives after the whole pass,
  not early. A note streams with `live: !quiet` like the keyboard: with Stream text on its phrases
  show in the note while you talk (the tail does not change it), and the result then replaces them;
  an empty result keeps them. One request at a time: no recording starts while a note or a quiet
  dictation waits for its result (the keyboard already ignores its mic then), so a note keeps its
  note, language and upload recovery. A live keyboard dictation is idle at its tail; its final
  result stays scoped to its request (`tailsPublished`). When the stream fails, the kept recording
  is uploaded (and once more after 2 s); when that fails too, the note keeps its phrases and the
  tail that came (`noteTail`), and the error shows (audio is not kept after that, as before). The
  note editor is read only while the note's live text owns it (recording, transcribing) and
  unlocks on every end (result, failure, cancel). Ending the keyboard session (End, or a
  microphone taken away) stops its microphone and heartbeat but keeps a request whose Stop was
  accepted (its samples are still being copied, or its result is pending), and Cancel (lock screen,
  keyboard) only drops a recording: after Stop the request finishes on its own, and owns its
  samples (taken under the recorder's lock when Stop is accepted; only the WAV is built on a
  worker). A keyboard waits while the app, alive (session heartbeat), records or transcribes and
  for 5 minutes after its mic tap; a recording left behind by an app that died types no phrase.
  It types a result
  only within 5 minutes of that result's publication, so a long dictation is still typed and an
  old result never lands in a field opened later; after that it follows the stored text while its
  draft is unedited and saves only a changed draft (`NoteDraft`). `quietSource` is `final` or
  `upload` for notes.
  **Stream text off** changes only what shows while you talk, never how audio
  travels: the app still streams (start `"live": false`); the server sends no phrase and no tail,
  and at the stop the app types the whole-recording result once (laid out when Paragraphs and lists
  applies; `quietSource` = `final`). A server from builds 37 to 43 still sends phrases and a joined
  tail to such a stream; the app ignores them before anything changes, so an empty result is "No
  words came back" and never types them. The final result also updates `lastResult` and
  history. Before build 37 the setting opened no stream and uploaded a WAV at the stop (~430 ms
  more on Polar for a 1.4 s dictation).
  **Spoken punctuation**: Settings → General → Spoken punctuation, on by default
  (`dictation.spokenPunctuation` in the app group, `Shared.spokenPunctuation`). Off sends
  `punctuation: false` in the stream's start (captured when the stream opens), the upload and
  `/v1/layout`, so the server's `format_units` leaves "base colon 5" and "feature slash login" as spoken.
  **Timing** (2026-11-11): `diagnostics.lastDictation` holds the running dictation and
  `diagnostics.recentDictations` the last 20 (oldest first), both in the app's standard defaults.
  Keys (ms): `tapToStopMs` (keyboard stop tap → app got `.stop`; the keyboard writes
  `keyboard.stopTapUptime`), `captureCloseMs`, `socketOpenMs` / `readyMs` (from the socket's
  creation at the recording's start), `lastAudioSentFromStopMs`, `stopSendCompletedFromStopMs`,
  `tailReceivedFromStopMs`, `finalReceivedFromStopMs`, `stopToPublicationMs`, `stopToFinalMs`,
  upload `uploadDNSStart|DNSEnd|ConnectStart|ConnectEnd|RequestStart|RequestEnd|FirstByte|EndFromStopMs`
  (+ `uploadReusedConnection`), and from the keyboard's `diagnostics.lastInsertion` (App Group,
  with `resultID`): `publicationToInsertionRequestMs`, `proxyCallMs`, `stopToInsertionRequestMs`,
  `tapToInsertionRequestMs`, merged into the entry with that `resultID`. An empty transcript is an error ("No words came back"), not a silent success. The app keeps
  the samples: when the stream fails (no connection, a lost message, no text within 4 s plus 1% of
  the recording, or the stop is not accepted within 3 s), it uploads the
  recording to `/v1/audio/transcriptions` (16 kHz WAV, every address in turn), and once more after
  2 s if that fails. The last dictation's path (`stream`/`upload`/`upload-retry`), stop → text and
  errors are in `diagnostics.lastDictation`; `diagnostics.log` keeps the last 50 microphone and
  dictation problems with their time (both in the app's standard defaults: `xcrun devicectl device
  copy from --domain-type appDataContainer --domain-identifier com.nckrtl.operator.ios --source
  Library/Preferences`). Notes use `/v1/notes`. Settings: sign in to an Operator server, or scan Add device’s QR code in the web UI.
  `operator://pair` validates the server and code, asks for confirmation, then redeems the code
  at `/api/devices/pair` and saves the normal server sign-in. There is no
  preconfigured server. Legacy addresses and client tokens still work: addresses are tried in
  order, 15 s without an answer moves on, and the last working address goes first next time. Prefer a WireGuard address; without it the app falls back to the LAN, where the
  token and audio travel unencrypted.
- `Keyboard/`: the keyboard extension, v1 of the design in `design/DESIGN.md` (round 2):
  `KeyboardView.swift` (sheet, keys on the design's grid, strip, space bar trackpad, dictation key
  with the server dot), `Waveform.swift` (the Mac overlay's motion across the space bar),
  `KeyboardViewController.swift` (state, typing, dictation), `Suggestions.swift` (suggestions and
  the typing language: NaturalLanguage, chosen suggestions, the dictation's language). Words come
  from Dictus's C++ engine (`Engine/AOSPTrie`, vendored, Apache-2.0) behind `Engine/OperatorWordEngine.mm`,
  with `Dictionaries/` (Dutch built in `prediction-test/`, English from Dictus; `.bin`, because
  Xcode reads `.dict` as a property list; not in the repository: generate them as
  `Keyboard/Dictionaries/NOTICE.md` says). Needs Allow Full Access for the App Group.
  Recording: the strip shows Cancel (drops the audio), the timer and Pause /
  Resume (the app stops capturing; the server's stream only buffers audio in memory and
  transcribes at the stop, so a pause costs no GPU); the space bar turns light with a dark
  waveform. Minimal mode keeps its height: the bar holds Cancel, timer, waveform and a Pause pill,
  delete is Stop and return is Stop and send. The keyboard checks the server itself (`GET
  /health`, `ServerCheck` in Shared; the app mirrors its addresses into the App Group): a red dot
  when it does not answer; a tap on the dictation key then checks again and shows a 3 s notice
  ("No connection to the Operator server", error haptic) instead of recording. Errors show as that
  notice, never in the space bar.
- `Shared/`: compiled into both. A keyboard cannot record, so the app records for it: the first
  mic tap opens `operator://dictate`; the app starts a **keyboard session** (microphone on in the
  background, `UIBackgroundModes` audio, orange dot) and records at once, then opens the app you were typing in
  again (`operator://dictate?host=<bundle id>`: the keyboard finds its host app through UIKit's private
  keyboard arbiter, `Keyboard/Host/`, ported from Dictus; the way back is that app's URL scheme,
  `Shared/KnownAppSchemes.swift`). Unknown apps: you swipe back yourself. Private API: fine for
  the maintainer's build, a risk for the App Store.
  Then the keyboard starts and stops dictations with Darwin notifications (`Signal`) and reads
  state and results from the App Group defaults. The app flushes those defaults before it posts,
  and the keyboard reloads them before it reads (and again while it is waiting): without that, the
  keyboard kept a stale cache and a finished dictation sometimes never appeared while the server
  dot stayed green. The finished dictation is one JSON value (`dictation.result`): the id and the
  text used to be separate keys, the id arrived first, and the keyboard then dropped the words.
  The app writes a heartbeat every second. The
  session ends after 10 minutes without a dictation, or with End in the app.
- **Microphone recovery** (2026-10-04: dictations came back empty after iOS had stopped the
  microphone). iOS stops the engine for calls, Siri, other apps' recordings, a new input route and
  media services resets; `Recorder` starts it again (new tap and converter for the new format). The
  heartbeat checks every second that the microphone delivers audio; when it cannot be started
  again (iOS refuses that in the background), the session ends, so the keyboard's next tap opens
  the app. A dictation whose microphone delivered nothing ends with an error ("Operator heard
  nothing"), never silently.

## Design

Settings uses the Mac's design tokens (`mac/src/ui.css`) in custom SwiftUI cards and rows:
gray page, white / #2a2a2c cards, 24 pt corners, thin full-width separators and sentence-case
section titles. Controls use native Liquid Glass buttons (capsules; circular +/−) and a native
system switch. Confirmed setup steps use green checkmarks. Touch controls are at least 44 pt.
The sheet is one page (Operator server, General, Keyboard); Dictionary and Language open from
General. Text entry, keyboard links and the system server sign-in sheet retain native behavior.
Sign out and Remove server require confirmation; cancel keeps the connection. Test connection
shows its verification or failure message in a native alert.
The server address field has a trailing QR scanner button. It requests camera access when opened,
reads the server’s pairing QR, and asks for confirmation before connecting. Camera denial or
unavailability keeps manual address entry available.
Settings primitives live in `App/SettingsView.swift`, shared colors in `App/OperatorStyle.swift`.
Keyboard setup is a checklist with a disposable test field. The visible extension reports its
presence and `hasFullAccess` via Darwin notifications, including when App Group access is off.
The containing app stores the observed result and timestamp in its own defaults. Checkmarks
mean last confirmed, not a live read of iOS Settings; opening Operator in the test field checks again.
iOS has no public API to list enabled keyboards from the containing app.

Notes are saved on the phone in the App Group (`notes.json`) and synced to the server.
Signing out or removing the address keeps them. Full server fetches merge into local notes;
only explicit deletion removes a note. No notes and no server sign-in (including rejected
credentials) shows a centered welcome screen with no top title. Its Connect button opens
Settings, where the user can sign in to a server.
With saved notes, keep the list; a record tap without a server asks the user to connect before
requesting microphone access. Sync and dictation failures use a dismissible bottom notice that
hides after 5 seconds, never a permanent error above the notes. Background authentication
failures stay quiet; the next record tap directs the user to sign in.

Settings → General → Language defaults to Automatic. The picker exposes only
Cohere Transcribe's 14 languages (`App/TranscriptionLanguage.swift`, matching the server).
Snapshot the preference at capture start for both notes and keyboard dictation. Send its code
with the stream's start and stop, and every upload/retry. Automatic omits the code so the server
detects the language. The keyboard's typing/suggestion language remains independent.

The notes home and detail screens use Apple's soft scroll-edge blur. Home uses clear
DesignKit’s `kitGlassScroll` for the clear title and footer bars. The current day label sits
on the right, opposite Notes, and follows the same pinned day group while scrolling.
Register it with `UIScrollEdgeElementContainerInteraction` so the native top blur begins at
the first note and reaches through the label. Hide the top effect at the list's starting
position so the first note stays sharp. The day label uses uppercase 11 pt semibold text
with 1 pt letter spacing. Apple's public
edge-effect API has no radius control; `.hard` adds an opaque cutoff. Keep content visible
behind the soft blur. Do not cover it with opacity gradients,
page-color dissolves, dark dimming plates, or private blur filters.
Closed note rows do not draw a red Delete layer; render it only inside the revealed swipe area.
This avoids red flashes through the scroll-edge blur or app snapshots during keyboard handoff.

The idle notes dictate button uses the Operator mark.
The note editor has no recording footer; use the keyboard's dictation key. Its page background
extends behind the keyboard's rounded corners while text respects the keyboard safe area.

The recording note's red dot sits in the left 20 pt gutter, centered beside its first line.
Recording text keeps the same left inset as every other note.

Keep the search field mounted and focused while keyboard dictation records or transcribes.
Search always replaces the home footer, including its dictate button; closing search restores it.
When Operator hosts its own keyboard,
the first microphone tap posts the start signal to the foreground app; do not reopen Operator or
show a return-to-app prompt. Other hosts still use the URL handoff to start a session.

`Shared/VoiceMotion.swift` and `Shared/VoiceWaveform.swift` share the Mac's tapered motion
between the app and keyboard: gains, delayed microphone levels, attack and release.
`Shared/VoiceMotion.swift` is also the Mac motion reference. Before changing it, run
`bash ../mac/scripts/test-voice-parity.sh` and update `mac/src/voiceMotion.ts` to match;
that check compiles this Swift source and compares both engines frame by frame. Fit more
2.5 pt bars across wider controls, with roughly 2.5 pt gaps, sampling the same 19 motion values
across the full padded width. Keep the taper centered and the bars thin; do not draw the raw
frequency spectrum or stretch each glyph. Recording uses one vector path, without Canvas,
offscreen effects or one SwiftUI surface per bar. Apply the app's glass effect to the waveform
content itself so its white bars sit above the glass. Paused bars are still dots.

The lock-screen Live Activity is one dark panel with Cancel, Pause / Resume, a waveform and Stop.
Keep the waveform transparent, with no capsule background or recording title. White icons and
the centered clock remain visible. Its LiveActivityIntent is compiled into the app and widget
so controls run in the recording app without opening it. Pausing freezes the clock; resuming
updates its origin on the same activity.

### Live Activity (settled 2026-10-26, build 27)

What it shows. The lock screen and the expanded Dynamic Island draw the app's recording row:
Cancel (X), the mic with the timer, a waveform pill and a red Stop; the three grey pills share one
opaque grey (`WavePill.fill`, white 0.14) so Always-On keeps them. The pill holds the app's 2.5 pt
bars with 2.5 pt gaps, as many as fit its width (`VoiceBarPath.count`; 15 on a 6.3" phone, 22 on
a Pro Max). The compact Island shows five bars beside the timer, the minimal Island the same five
bars. Always-On and paused bars are still.

How it moves. `RecordingLive` publishes 19 bar heights four times a second from `LiveMotion`:
VoiceMotion's taper, per-bar gains and delay taps, driven by the real 25 ms loudness on a fixed dB
scale (-48 dBFS is the floor, -12 dBFS the top). The 0...1 loudness is multiplied by 1.5 and
expanded around 0.5 with exponent 1.6 (quiet down, loud up); a window at the floor is cut to 0;
every bar attacks at 30 and releases at 12 × 5 per second (uniform, so no bar drops far more than
another between samples); the profile is 0.15 + 0.85 × sin(i·π/18)^1.3; each snapshot takes every
bar's peak over the last 120 ms. Silence settles the bars at the floor and nothing more is sent
until speech; the speech grading is strict, so a window at exactly -48 dBFS is silence (a `>=`
there kept the bars moving through silence and burned the budget). The widget oscillates each bar
to its new height in five easeInOut legs over 1.05 s (350 ms × 3; an odd leg count ends on the
target), varied ±20 % per bar and delayed 16 ms per bar from the centre outward, so the row keeps
moving between updates. The Island's five bars sample the central 90 % of the 19; the pill the
whole row. The maintainer chose these constants in the Island simulator (ios/design ?island, preset
"Pick 1", from `operator-island-sim`); they live in `LiveMotion`, `SpeechLevel`,
`RecordingLive.glideDuration`, `BarRow.island` and `LiveBars.glide`, with no user settings
(builds 11-26 tried pickers, knobs, presets, synthetic "talking" shapes and a pulsing ring on
Polar and settled here).

Render budget. The system stops drawing an activity after roughly 600 updates (Polar, 4 Hz,
2026-10-26; the iOS 27 simulator after about 230) while `update` keeps completing. So after 300
sent updates the interval doubles and after 600 it quadruples; a long dictation keeps a slow pulse
instead of freezing. Requesting a replacement activity is refused in the background ("Target is
not foreground"), so there is no refresh. Pause/resume always goes out and holds meter snapshots
for 1 s. Keep one update in flight; a slow host gets the newest snapshot.

Platform facts (measured in the iOS 27 simulator and on Polar, 2026-10-25/26):
- No system waveform for third parties. Voice Memos' Island waveform is WidgetKit's private
  `AnimatingWaveformView`, fed by the system; archived in our activity it draws static resting
  bars. CallKit does not change that.
- An archived view animates nothing by itself except timer views (`Text(timerInterval:)`,
  `ProgressView(timerInterval:)`) and the transitions between content states.
- Script playback (a stack of frames revealed by `ProgressView(timerInterval:)` masks, ~50 views
  per update) looked right at 1 Hz but SpringBoard stopped drawing it at 3 Hz and above, on the
  simulator and on Polar.
- `.interpolatingSpring` and `.repeatCount(_:autoreverses:)` are replayed; `.bouncy` flattens to
  a plain ease.
Evidence: ios/build/island-waveform-20261025 (REPORT.md, evidence/figures, release/).

`-recordingActivityCheck` (Debug only) makes a synthetic activity for UI checks, with no microphone,
server upload or notes changes; `-recordingEnvelopeScript`, `Constant`, `Stale` and `Random` feed
it timed levels through the production SpeechGate and `RecordingLive` calls, and log every buffer
and snapshot with its uptime. `scripts/test-island-waveform-vm.sh` records the simulator screen
while `RecordingEnvelopeTests` shows each surface; the analysis tools in the evidence folder match
frames to the script. `DeviceKeyboardTests/testLockScreenRecordingControls` tests the system
lock-screen view and its actions; cleanup ends the synthetic activity.
`testLockScreenWaveformMoves` compares the bright pixel area of the bars across screenshots,
excluding the clock and controls, and requires at least four distinct shapes (one per meter
snapshot; the bars no longer blend for a second between snapshots). It also checks that the compact island's duration is visible.
The synthetic fixture holds a finite background task because it has no audio session.
`diagnostics.liveActivity` keeps one small snapshot each second in the app's standard defaults:
published, completed and overwritten updates, the budget and budget waits, the last 20
submission, completion, update-duration and buffer intervals in milliseconds, the last 2 s of
25 ms loudness, the speech level of the last 40 publishes, and the current and last 5 activities
(start, sent, completed, seconds), with no audio, text or credentials.

Verified and installed on Polar on 2026-10-07: all 31 keyboard tests, simulator recording controls,
and smooth lock-screen motion. The physical motion check captured sixteen distinct bar shapes;
its screenshot confirmed the larger compact mark and visible duration. The physical island's
accessibility timer reports an infinite frame, so test its existence and inspect the screenshot;
the frame-position assertion applies only to the simulator. Long recordings on a truly locked
phone remain outside the short synthetic check. The normal app was restored after testing.

Space bar trackpad. It copies Apple's keyboard, measured drag by drag in the
simulator (`HarnessUITests/SystemKeyboardTests`) and read from UIKitCore (iOS 26.2:
`_UIKeyboardTextSelectionInteraction`, `_UICubicPolyTangent keyboardTrackpadCurve`,
`_UIKeyboardTextSelectionController boundedDeltaForTranslation:`). Apple's rules:
- Space held for 0.375 s starts it (0.775 s when a key was released less than 0.375 s before).
- A point moves over the laid-out text with the finger, and the cursor takes the position
  closest to it. Each move adds a gain for its speed: (0.2 d)² for d points per touch event up
  to 2 pt, that curve's tangent up to 5 pt, then a square root. 100 pt at 50 pt/s moves 105 pt;
  at 600 pt/s 222 pt.
- Sideways the cursor stops at the end and the start of its line, hard or wrapped. It never
  crosses to another line.
- Half a line height of vertical travel (10 pt at 17 pt text) changes the line, each line height
  after that the next; beyond the first and last line nothing happens.
- The point keeps its x through line changes: over a short line and on, the cursor is back at
  the x it had.

What a keyboard extension has for this: `adjustTextPosition(byCharacterOffset:)`, and a window of
the text. Measured: about two sentences before the cursor (more than ten words), the rest of the
current sentence after it, 300 characters at most each way, and nothing beyond the next line
break. The app sends a new window within about 130 ms of a move; until then iOS shifts the old
one. So:
- `Keyboard/TextMemory.swift` remembers the text: everything typed, deleted and moved, and every
  window fitted onto it. A field that started empty is known whole.
- `Keyboard/TrackpadCursor.swift` lays the remembered text out with CoreText (system font, the
  user's body size, the field's likely width) and moves the point over it by Apple's rules.
  Where travel leads out of the remembered text it sends the cursor one character beyond (a
  probe) and reads the app's answer: more text, a line break, or nothing (no answer in 150 ms).
  A line change in a paragraph whose start is not remembered first probes back to that start,
  because the wraps depend on it. The cursor may be seen to hop there and back once.
- `Keyboard/TrackpadMotion.swift` is the finger's side: hold times and gain. Sideways travel is
  1.5 times Apple's (`speed`, the maintainer's choice); up and down is Apple's.

What cannot be copied: the field's real layout. Hard line breaks are certain. Where a paragraph
wraps is exact only when the width and font are the field's (`KeyboardModel.fieldLayout`: a
full-width text view with standard margins; narrower in message fields; one line for address,
search and form fields). With a guessed width the cursor stops only at hard line ends and moves
on along a wrapped paragraph, so a wrong guess never holds it in the middle of a line; a line
change then lands close, not always exact. The test app's probe field and Operator's own note
editor are marked exact.
`scripts/test-trackpad.swift` checks the logic against an app that shows text as iOS does;
`testTrackpadFollowsApples` runs the installed keyboard against Apple's in a real text view.

Testing the real keyboard (2026-11-11, after build 35 shipped a blurred emoji view): the test
app shows the keyboard's view, not the extension as iOS hosts it, and that difference hid a
scroll-edge blur (`EmojiGridView` now hides all four `UIScrollView` edge effects and pins section
titles horizontally while scrolling). Before a build goes to a phone, look at the installed
extension in a real app.
In a simulator: install the Operator app, `xcrun simctl spawn <udid> defaults write -g
AppleKeyboards -array 'en_US@sw=QWERTY;hw=Automatic' com.nckrtl.operator.ios.keyboard
'emoji@sw=Emoji'`, focus a field, and choose Operator from the globe key's menu.
`scripts/test-system-keyboard-vm.sh` does this for the UI tests; the test app's `-cursorProbe`
screen is a real text view that reports the cursor.

Delete held down: `Keyboard/HeldDelete.swift` follows Apple's keyboard
(`_UIKeyboardStateManager startAutoDeleteTimer`, `completeHandleAutoDelete`,
`deleteFromInputWithFlags:`). The touch deletes one character; after 0.5 s the repeat starts,
one character every 0.1 s, twenty times; from the twenty-first repeat it deletes two words every
0.35 s. A keyboard extension can only delete one character at a time, so a word is counted in
the text before the cursor (the spaces and punctuation after it, then the word; a run of emoji
counts as a word) and deleted character by character. Both delete keys use it: the key rows'
and the emoji bar's (`HeldDeleteTimer`). `scripts/test-held-delete.swift` checks the counts.

Emoji view: every emoji of Unicode 17 (1,914 without skin tone variants) from
`Keyboard/Dictionaries/emoji_catalog.tsv`, in Unicode's order under Apple's eight sections;
`EmojiCatalog` reads it when the view first opens and hides emoji newer than this iOS draws
(Emoji 17 needs iOS 26.4). Memory decides how it draws: iOS keeps the bitmap of every emoji a
font has drawn while that font lives (about 47 KB each at 30 pt; 90 MB for all of them in the
simulator), SwiftUI `Text` and `UILabel` draw with the system's emoji font, which is never
released, and CoreGraphics' cache resets and memory warnings free nothing. So the grid and the
search results are UIKit with recycled cells (`EmojiGridView`, about 50) that draw through
`EmojiInk`: a font of its own that is replaced after 160 emoji and taken out of CoreText's cache
(`CTFontRemoveFromCaches`, private, as the host lookup is). Never show the catalog's emoji
through `Text` or a label. `testBrowsingEveryEmojiSectionStaysLight` guards the memory. The strip
is the search field. A tap brings the letters back, which then type the query
(`EmojiSearchField`, a `TextTarget`), with a row of results above them; the keyboard grows 50 pt.
Results match Dutch and English names and keywords: every query word must start one. The X
returns to the grid; Done (in return's place) and the emoji key return to the letters. Not yet:
skin tones, and search by voice.

Minimal mode replaces 123 and emoji with one backspace key spanning both keys and their gap.
Space, period and dictate stay in the same positions; backspace supports hold to repeat (HeldDelete).
Minimizing closes the emoji panel. Recording retains Cancel and Pause on the left.

Every animation in the keyboard takes 100 ms or less; `KeyboardView` caps any
animation that reaches it. Shift and 123 act on touch-down and switch at once.

Opening (the bottom row showed too high and cut off, then jumped into place).
The keyboard must open as one layout, like Apple's. The keys are laid out before the view has its
final size (in the simulator at the full screen height, 956 pt, and narrower: the recording showed
the bottom row growing from the left edge). So never animate a key's frame: an animation keyed to
the frame slides that key in from the early layout, and in the simulator it stalled with the
bottom row missing for about 2 s. Keys take their place from the
geometry in every pass; the bottom row animates only its marks and colours (`MorphKey`).
Read the field's document identifier through `OperatorDocumentIdentifier` (Objective-C): Swift
imports it as never nil, a closed field answers nil, and the trap ended the keyboard's process on
every close (each open was then a cold start, and iOS sometimes showed Apple's keyboard instead).
`scripts/test-keyboard-open.sh` records the simulator while
`SystemKeyboardTests/testKeyboardOpensInOnePlace` opens the installed keyboard five times, and
`scripts/keyboard-open-frames.py` prints every key row in every frame (dark appearance), and
`scripts/keyboard-open-report.sh` fails the script when a frame of any opening, the first one too,
has a row missing, short or out of its place in the visible sheet (the most frequent four-row
layout; rows still below the screen while the sheet slides in are not judged). The script makes
Operator's keyboard the first one, so the recording shows only Operator's: which keyboard is up is
never read from the rows being judged, and another keyboard or the system's keyboard menu counts as
wrong. `bash scripts/test-keyboard-open-report.sh` checks the report on synthetic recordings
(`keyboard-open-fixtures.py`: clean exits 0; a missing row and rows 12 pt inward for 10 frames exit
1); it needs only python3 and ffmpeg. The UI test's own check runs only 3 s after each tap. On
a Mac (2026-11-28, iPhone 16 Pro Max simulator, iOS 27) four rounds passed and two openings
failed: at launch the sheet was 17 pt taller than later (first layout h285.7 against h268.7, the
keys at the same place on screen), and in the next opening it shrank by 17 pt while sliding in.
The keyboard log's `OPENTIME` line is the time from the
view's load to its first layout at its own size. Measured on an iPhone 16 Pro Max simulator
(iOS 27): before, 50 of 93 frames with the keyboard up had the bottom row missing or misplaced,
and the first layout took 270–550 ms (a new process each time); after, 0 of 93, and 35–45 ms
(the first open 160–400 ms).

Memory: iOS ends a keyboard near 60 MB without a crash report (it falls back to Apple's keyboard).
Draw keys with plain shapes: no blurred `.shadow`, `.brightness`, `.blur` or `drawingGroup` (each
key then renders offscreen at 3x; that cost about 40 MB). v1 runs at about 31 MB. The startup log
(`Keyboard/Breadcrumbs.swift`, in the extension's Caches) records the footprint.

The keyboard's design is worked out in a live mockup first: `design/DESIGN.md` (`bun run dev` in
`design/`, at `http://127.0.0.1:5800` or `MOCKUP_HOST`).

## Testing the keyboard (before every install)

Current workflow: run `bash scripts/test-vm.sh` in the build VM (`OPERATOR_BUILD_VM`). It creates its own
headless simulator, uses ad-hoc signing, tests the app and keyboard, exports light/dark captures,
and deletes only that simulator. Set `OPERATOR_IOS_EVIDENCE` to keep results at a chosen path.
Never disable signing for UI tests: the app needs its app-group entitlement. The runner checks
the executable’s embedded simulator entitlements before installation. `test-storage.sh` and
`test-simulator-preflight.py` prove missing storage/signing fails with exit 1, without a trap. Never use
`-allowProvisioningUpdates`, create/revoke certificates, or install on the maintainer's devices without a request.

Connection regression: `python3 scripts/test-server-check.py --old-keyboard <old.appex>
--candidate-keyboard <built-candidate.appex> --output <evidence-folder>` runs production
`ServerCheck` and `Breadcrumbs` in a disposable simulator app. It copies the ATS policy from
both supplied bundles, proves the old policy returns `NSURLErrorDomain -1022` without reaching
the fixture, and checks HTTP 200/204/503, refused connections, fallback and sanitized logs.
The fixture binds loopback on a free port; `127.0.0.1.nip.io` resolves there and supplies a
qualified hostname subject to ATS. No production server is contacted. Use the actual signed
keyboard bundle for acceptance; the dictation harness's permissive plist cannot prove packaging.
This validates transport policy on a simulator, not phone networking or extension hosting.

The app and keyboard must both allow the supported user-configured HTTP servers through ATS.
The keyboard's local log records health status or sanitized NSError domain/code, never URLs,
credentials, response bodies or transcripts. Local-network privacy is separate: extensions share
the containing app's permission, and its usage description belongs only in the app's plist
([Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)).

Repeated dictation regression: `bash scripts/test-dictation-vm.sh` runs the real keyboard controller,
app `Dictation`, Darwin notifications and `DictationStream` against a local WebSocket fixture.
It injects synthetic microphone samples, and tests separate consecutive streams, delayed results,
hide/show, retained hidden controllers, cancellation, stale/duplicate results and server failure
then retry. It creates and deletes only its own simulator, uses four build workers, and preserves
logs/results in `OPERATOR_IOS_EVIDENCE`. Run the VM disk guard before and after with global and
simulator cleanup disabled; other tasks share this VM. The fixture binds only loopback port 18765
and fails if that port is already used. It never contacts a real server.

The harness gives each dictation its own server address (`/run/<run>/<request>`), so the fixture's
events name the request they belong to, also when a cancelled stream never connected. The fixture
records `result` after its send succeeded, so the app can type a result before it is recorded:
count results with `settled(succeeded:cancelled:)`, which waits for the `closed` event of the
streams that must succeed, never right after `stop()`. Results of different streams can be recorded
in any order; the stops and the typed text show the order of the dictations. A dictation that must stream waits for
`recorded("start")` before its stop (`first` and `next` do, unless `streams: false`): a stop whose socket does not open within 3 s
falls back to the upload by design. Order test steps with the fixture's gates (`hold`, `hold_final`,
`hold_upgrade`, `hold_record`), not sleeps.

Only an appeared keyboard may consume shared results or phrases. A hidden controller can retain
both its Darwin observer and a non-nil text proxy; that proxy can discard insertion while shared
acknowledgement prevents the visible keyboard from inserting. `viewWillDisappear` closes that
gate and stops result polling; `viewDidAppear` opens it before refreshing. Cancelled requests must
not consume late phrases. A new request marks the previous phrase epoch consumed before posting
Start, so those phrases cannot revive while the app is still handling the signal. The simulator tests use a disconnected field double for this condition;
they do not establish real extension switching, background microphone retention, or insertion at
an iPhone cursor. Physical acceptance still needs two dictations in the same host field, a hidden
result followed by reappearance, and cancellation followed by another dictation.

Historical workflow (2026-10-03): `scripts/test-keyboard.sh` ran the UI tests on a remote Mac
(`OPERATOR_IOS_BUILD_HOST`), headless, on an iPhone 16 Pro Max simulator (440 pt), and copies the
summary and screenshots (`dark-typing.png`, `light.png`, `dark-compact.png`, `dark-messaging.png`)
to `/tmp/keyboard-tests`. The test app `Harness/` runs the keyboard's own view and touch code
over a fake text field (`FakeTextTarget`; the model types through `TextTarget`, on the phone
`ProxyTarget`); launch arguments `-dark`, `-compact`, `-messaging`, `-text`. `HarnessUITests/` taps
like a finger (key centres, gaps, edges; positions from `KeyboardLayout`), uses the trackpad, shift
and caps lock, numbers and symbols, swipe-down numbers, delete repeat, and checks suggestions,
emojis and the design's numbers. Add a test for every bug found. Look at the screenshots and
measure them (the sheet edge in the middle, not at the rounded corner).

Not covered by the simulator (check with the log and phone screenshots): memory (iOS ends keyboards
near 60 MB), iOS's real sheet and heights per app, the host app, dictation. The headless simulator
shows no third-party keyboard itself; that is why the test app hosts the keyboard view.

## Physical-device build and install

Build for a phone on a Mac that has Xcode 27, your signing account and the phone paired. Set
`OPERATOR_IPHONE_UDID` to your phone's UDID (`xcrun devicectl list devices`). The phone needs
Developer Mode on and must be unlocked for installs.

```sh
cd ios && xcodegen generate                    # after changing project.yml (brew install xcodegen)
xcodebuild -project Operator.xcodeproj -scheme Operator \
  -destination "id=$OPERATOR_IPHONE_UDID" -derivedDataPath build/device -allowProvisioningUpdates build
xcrun devicectl device install app --device "$OPERATOR_IPHONE_UDID" \
  build/device/Build/Products/Debug-iphoneos/Operator.app
```

- Signing: automatic, with the `DEVELOPMENT_TEAM` in `project.yml` (change it to your own team).
  Xcode needs a GUI login session to see the signing account; over plain SSH it sees none.
  Bundle ids `com.nckrtl.operator.ios` and `.keyboard`, App Group `group.com.nckrtl.operator`.
- Server settings without typing the token: copy `{"address": …, "token": …}` to the app's
  `Documents/server.json` with `xcrun devicectl device copy to --domain-type appDataContainer
  --domain-identifier com.nckrtl.operator.ios`; the app reads and deletes it at launch.
- Screenshots of the phone: `xcrun devicectl device capture screenshot --device <udid> --destination
  <png>`. The headless simulator shows no software keyboard; `-keyboardCheck` makes the app focus a
  text field.
- Simulator check: `-destination "generic/platform=iOS Simulator" -derivedDataPath build/sim`.

App icons, the welcome mark, keyboard marks and recording widget use `../branding/operator.svg`.
The keyboard uses the generated OperatorMark template asset in both dictation/return-key paths;
keep its mark copy in sync with the app. The app and keyboard share `AppIcon.icon`,
with the exact native PNG artwork on white and glass, shadow, specular and translucency off.
Do not restore `AppIcon.appiconset`: iOS adds a glyph shadow to that legacy packaging.
Operator’s branding script moves DesignKit’s final PNG into the shared `.icon` and removes
the intermediate legacy catalogs. Do not redraw the logo.
The idle notes dictate glyph is 23 pt and the keyboard dictate/return glyph is 25.6 pt;
keep their button frames unchanged.
Regenerate with `bash ../scripts/generate-branding.sh`; marks use template rendering in light and dark mode.

## Operator identity (2026-10-13)

`Shared/ProductIdentity.swift` owns the held app/extension/test bundle IDs, app group and
Darwin notification prefix. Each has a TODO for the maintainer’s migration decision. Run
`python3 scripts/sync-product-identity.py && xcodegen generate` after changing one.
There are no iOS Keychain services/access groups or discoverable Siri shortcut phrases in this
prototype. The existing Live Activity App Intent is named “Operator recording control”.
Both current and legacy URL schemes remain accepted for existing server handoffs.

The VM capture suite includes Dictionary, keyboard setup and the Live Activity in both
appearances. Widget captures reboot only their disposable simulator and request one activity
per run. On iOS 27’s simulator, a second activity request can leave an empty system-hosted cell;
the original repeated-activity control regression is retained, and its failure must be reported
separately from the single-activity capture checks. No phone validation is implied.
