# Operator

A local macOS dictation app. The `native-app` branch builds a SwiftUI and AppKit app with a Swift audio helper and a Swift speech worker (Cohere Transcribe, Whisper and Qwen on MLX Swift).

The native app is one product: Operator includes dictation and voice commands.

Operator is the only Mac product, with bundle ID `com.nckrtl.operator` and Local API port 12321.
The older Tauri shell remains for reference and can still build as Operator.

## Use

Open `~/Applications/Operator.app`.

On first launch Operator opens on **Set up**: it checks the Mac (Apple silicon; 8 GB works but is tight), asks for the microphone and keyboard permissions, downloads the speech models (Cohere Transcribe 2.4 GB and Whisper large-v3 Turbo 1.6 GB, once; required) and, on a Mac with 16 GB of memory or more, Qwen3.5 4B (3.1 GB) in the background, and lets you try one dictation. Each download shows its progress, a plain message when it fails (offline, disk full, servers unavailable) and Retry.

1. Click **Allow** for the keyboard and enable **Operator** in System Settings → Privacy & Security → Accessibility. The keyboard listener runs inside the main app and reconnects automatically.
2. Click **Allow** for the microphone.
3. Focus a text field in another app. Double-tap **right Option** to start dictation; tap once to finish. To use another shortcut, click **Record shortcut** in Settings → General and press the keys: one modifier key (then choose double-tap or hold) or a key combination such as ⌃⌥Space (press, or hold to talk). Briefly press and release **right Option + right Command** together for a command (see [Voice commands](#voice-commands)). **Escape** cancels recording without transcription or paste.
4. Operator pastes into the focused text field. When nothing has focus, or the paste does not reach the field, the text stays on the clipboard and the transcript says "Not pasted".
5. Click the menu-bar icon to open the last 100 transcripts in a panel under that icon. Click a row to copy it. Click outside, press Escape, or click the icon again to close the panel. **Open Operator** and **Quit Operator** are at the bottom of that panel. The main window lists the same transcripts.

Closing the window keeps Operator available in the menu bar. Use **Quit Operator** to exit. Settings are few on purpose: the shortcut, sounds, microphone, screen context, the Local API.

## Model

Dictation runs on this Mac by default. In Settings → Remote transcription you can select a self-hosted Operator server or OpenAI GPT Transcribe. OpenAI requires your own API key. Both OpenAI modes send audio during dictation. **Standard** transcribes at pauses and when you stop. **Live** transcribes as you speak. **Stream text** controls the recording preview in either mode. See [Privacy](docs/privacy.md).

For local dictation, **Cohere Transcribe** writes the text (14 languages: English, French, German, Italian, Spanish, Portuguese, Greek, Dutch, Polish, Chinese, Japanese, Korean, Vietnamese, Arabic). **Whisper large-v3 Turbo** listens alongside and detects the language while you speak; when it is not sure, Operator uses your previous dictation's language, else English. Transcripts show the detected language when it is not English. The models prepare in the background while the microphone records at once. Operator frees their memory after 15 minutes without dictation; the next recording starts at once and the text arrives a few seconds later while they load.

While you keep talking, Operator transcribes finished sentences (pauses are found with Silero VAD on the CPU; its MIT-licensed Core ML conversion ships in the app, pinned under `native/Models/silero-vad/`), so the text is ready soon after you stop. See [design, research and validation](docs/pause-transcription.md).

**Dictionary:** names and terms you add are checked against what you say. When a word sounds like one of them, **Qwen3.5 4B** decides from the sentence whether you meant it ("quen" → "Qwen" in "I use quen for cleanup", but not in an unrelated sentence). Words can be limited to apps. Qwen3.5 4B needs about 4 GB of memory, so it runs only on Macs with 16 GB or more. Hover the time of a transcript to see what it decided. Details: [AGENTS.md](AGENTS.md#speech-stack).

## Model downloads

Models are not in the app. `whisper/Resources/models.json` pins each model's Hugging Face repo, revision and files with their sizes and SHA-256 hashes. Operator downloads them from Operator's download server (the Cloudflare R2 bucket behind `https://cdn.nckrtl.com/operator`; `<base URL>/models/<repo>/<revision>/<file>`) and falls back to Hugging Face. Every file is checked against the pinned hash, whichever server sent it; partial files resume. The base URL is fixed when the app is built: `MODEL_BASE_URL`, else `src-tauri/model-base-url.txt` (`https://cdn.nckrtl.com/operator`; every model is published there).

```sh
python3 scripts/model-manifest.py --check   # the pinned list matches the Hub
scripts/publish-models.sh --dry-run         # what would be uploaded to operator/models/… in the bucket
scripts/publish-models.sh                   # upload, skip what is there, read back and verify
```

The publish script reads the bucket credentials from `~/.config/r2/credentials` (never in git). Details, the Cloudflare setup and tests: [AGENTS.md](AGENTS.md#model-hosting-download-server). What Operator sends over the network: [docs/privacy.md](docs/privacy.md) (also in Settings → About).

## Shipping

Build and test the Apple apps in a dedicated macOS build VM, not on the Mac you use day to day.
Never reset the VM or take snapshots for this workflow. Your everyday Mac only receives a tested,
signed app through `scripts/install.sh`. Full details: [AGENTS.md](AGENTS.md#shipping).

From the repository root in the VM:

```sh
git pull --rebase
git -C ../design-kit pull --ff-only    # first time: clone DesignKit next to this checkout
OPERATOR_BUILD_VM=$(scutil --get LocalHostName) OPERATOR_SIGNING_IDENTITY="Developer ID Application: <you> (<TEAM ID>)" \
  bash mac/scripts/vm-build.sh         # tests, both helpers, Release app, keychain unlock, signing and bundle check
```

Full Xcode 27 and XcodeGen are required. Install missing XcodeGen, Bun or Rust with Homebrew;
do not reinstall tools that already work. DesignKit must sit beside this repository because
`app/project.yml` refers to `../../../design-kit/DesignKit`. The native app is `app/` (SwiftUI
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

## Legacy Tauri development

Requirements: macOS 27 or later on Apple silicon, Xcode command-line tools (Swift 6+), Rust and Bun.

```sh
bun run setup # First setup only
bun run app:dev # Native Operator development
```

```sh
bun run app:install # Host-only: install the native app built and tested in the VM
bun run app:build   # Creates a macOS .app (scripts/build-app.sh)
bun run test        # Native keyboard gesture regression tests
bun run build       # TypeScript check and frontend production build
bash scripts/release.sh # Developer ID signed, notarized Operator.app and DMG in release/
python3 scripts/smoke.py              # operator-stt on a public sample
```

### Fast iteration

`bun run app:dev` (`bun run app` is an alias) builds and runs native Operator through
`scripts/run-native.sh`. Pass a page such as `settings` for an isolated demo, or use
`--snapshots <absolute-dir>` for offscreen captures. Build outputs stay in `mac/build`.
`scripts/OperatorLauncher.swift` supplies LaunchServices launch for `--launcher` checks.
A live build shares the installed app's identity, data, API port and shortcuts; quit the
installed app while idle before a live test. Demo and snapshot modes isolate their storage.

The retained Tauri frontend has browser-only hot reload with `bun run dev`. This does not
validate microphone, global shortcuts, helpers or paste. `bun run app:build` builds the
legacy Tauri shell as Operator; `scripts/build-native-app.sh` builds the shipping native app.
Use the VM Shipping workflow above for delivery. Build each helper after changing its code.

On a Mac without a microphone, start the app with `open -n <app> --env OPERATOR_TEST_AUDIO=<audio file>`: recordings then play that file in real time instead of the microphone (see AGENTS.md, Recordings in memory).

Smoke tests download a public JFK speech sample from whisper.cpp and run actual inference. They download uncached weights and write results under `/tmp/operator-smoke`. They do not record the microphone or grant macOS permissions.

`bun run native:build` also builds the speech worker (`scripts/build-whisper.sh`). The Metal kernels (`mlx.metallib`) come from the pinned `mlx-metal` wheel on PyPI (downloaded once into `whisper/.deps`); they must be the same MLX version as mlx-swift, and the script stops otherwise.

The helpers, the speech worker with its resources, and the UI are bundled in the app; only the model downloads at first use. Swift and Rust dependencies are pinned in their lockfiles. Operator no longer uses `~/Library/Application Support/Operator/runtime` (the former Python environment, about 1.3 GB); it can be deleted.

## Storage and behavior

- Model files: `~/Library/Application Support/com.nckrtl.operator/models/` (Whisper, and the post-processing model once chosen), in Hugging Face's cache layout. Apple manages its own assets.
- Audio: new native Mac dictations retain the full recording privately in `state/transcription-archive` for playback and review. Commands and short cancellations are excluded. The archive does not expire at 100 records. See [Transcription review](docs/transcription-review.md) and [Privacy](docs/privacy.md).
- Last clip, settings and last 100 transcripts: local webview storage, shared by the main window and the menu-bar panel. Both keep the list after quit and relaunch. Blank results are not added.
- Keyboard handling: only standalone press/release cycles of the shortcut key shorter than 500 ms count; the second tap must finish within 350 ms of the first. A hold shortcut starts after 300 ms of holding the key alone. Other modifier combinations and Option+letter input do not activate dictation. If fn also opens emoji or macOS dictation, set System Settings → Keyboard → Press 🌐 key to Do Nothing.
- Paste is sent by the main app after the recording worker prepares the clipboard. If focus changed or paste cannot be dispatched, the transcript stays on the clipboard for manual paste. Clipboard restoration happens as soon as the focused field's text changes, or best-effort after 1.2 seconds when the field cannot be read, and does not overwrite a newer clipboard change; unusually slow receiving apps may need manual Copy.
- Microphone recording and real keyboard/paste behavior need an interactive test after the user grants macOS permissions. During arming and recording, Operator registers plain Escape as a Carbon system shortcut to cancel capture and consume the key before the focused app. It unregisters when capture ends. The passive event tap and local Escape remain fallbacks. `/status` reports `keyboard.secureInput` and `keyboard.escapeShortcut` (registration and OS error). Registration alone does not prove physical key delivery under Secure Input; validate that in the focused app.

## Local recording API

Enable **Local API** in Settings → Local API, then use the following while Operator is running (including with its window closed). The setting is saved in `~/Library/Application Support/com.nckrtl.operator/control.json`. It defaults to off for new installations. Turning it off closes the listener.

Scripts and terminal tools (requests without an `Origin` header) must carry the install's **token**: `Authorization: Bearer <token>` (or `X-Operator-Token: <token>`). Without it, or with a wrong one, Operator answers `401`. Web pages use website approval instead (see [From a web page](#from-a-web-page)). Read the token from `control.json`; Settings does not display it. Each install creates its own random token on first launch (installs from before the token get one on their first launch of a newer build) and keeps it in `control.json`, readable only by you (mode 0600). A script can read it from there:

```sh
TOKEN=$(python3 -c 'import json,os; print(json.load(open(os.path.expanduser("~/Library/Application Support/com.nckrtl.operator/control.json")))["token"])')
alias operator='curl -H "Authorization: Bearer $TOKEN"'
```

```sh
# Toggle: start, then stop/transcribe on the next request
curl -X POST -H "Authorization: Bearer $TOKEN" http://127.0.0.1:12321/dictate

# Explicit controls, safe to repeat
operator -X POST http://127.0.0.1:12321/dictate/start
operator -X POST http://127.0.0.1:12321/dictate/stop
# Stop and wait for transcription plus paste (up to 120 seconds)
operator -X POST http://127.0.0.1:12321/dictate-stop

# State and live macOS keyboard permission diagnostics
operator http://127.0.0.1:12321/status

# Record without pasting into the active app
operator -X POST http://127.0.0.1:12321/dictate/start \
  -H 'Content-Type: application/json' -d '{"paste":false}'
```

The API uses Whisper large-v3 Turbo and the saved spoken language. Recording starts while an unloaded model prepares in the background. A stop while the microphone opens finishes as soon as recording starts. If the model is still preparing after capture ends, the state remains `transcribing` and `queued` is true until transcription can start. Transcription returns `409` to start/toggle requests. Stop does not cancel an ongoing transcription. Repeated start while active does not restart the microphone.

`POST /dictate-stop` stops the active recording (or joins an in-progress transcription) and requests paste. It returns `200` with `{"status":"complete","transcribed":true,"pasted":true}` only after transcription and successful dispatch of the native paste shortcut. It overrides the recording's no-paste preference. This confirms the macOS shortcut was sent, not that the receiving app accepted it. No active dictation, cancellation, or changed focus returns `409`; silence returns `422`; worker/paste failures return `500`; a 120-second timeout returns `504`. Other API requests remain responsive while it waits. Transcripts are not included in HTTP responses. The existing `/dictate/stop` remains asynchronous and respects the recording's paste preference.

### Caller sessions

A caller that shows the text itself, such as Conn, can own its recordings by ID. Send `{"session": "<id>"}` to `/dictate/start`, `/dictate/stop`, `/dictate/wait` or `/dictate/cancel`. An ID is 1 to 200 characters of `A-Z`, `a-z`, `0-9`, `_` and `-`. A session never pastes and never changes the clipboard. Its transcript goes to the history, as with `paste: false`. `"paste": true` with a session, a session on `/dictate` or `/dictate-stop`, or `/dictate/wait` without one returns `400`.

```sh
operator -X POST http://127.0.0.1:12321/dictate/start -d '{"session":"note-1"}'
# 202 {"action":"start","status":"arming","session":"note-1"}
operator -X POST http://127.0.0.1:12321/dictate/stop -d '{"session":"note-1"}'
# 200 {"status":"complete","session":"note-1","text":"Hello there."}
```

One session records at a time. A start while another session records or arms ends that recording, as a stop does. The earlier session keeps transcribing in the background, and the new one records at once. Sessions that finish in the background do not show as busy and do not block a new recording. While a session records, Operator does not take Escape or Return; the caller handles stop and cancel. A start while a dictation without a session records or transcribes returns `409`. A repeated start of the recording session returns `200` unchanged; a start with an ID that was already used returns `409`.

A stop with a session stops it if it still records, and answers when its transcript is final: `200` with `text` (empty when no speech was heard). An unknown or expired ID returns `404`, a cancelled session `409`, a failed one `500`, and no transcript within 119 seconds `504`. A finished session's answer stays for 5 minutes (at most 32 sessions), so a repeated stop returns it again.

A wait with a session answers as a stop does, but never stops the recording. A caller sends it right after the start, so it learns when the session ends some other way: you press the dictation shortcut, or the caller's next session starts. On `504` the transcript is not final yet; send the wait again.

```sh
operator -X POST http://127.0.0.1:12321/dictate/wait -d '{"session":"note-1"}'
# 200 {"status":"complete","session":"note-1","text":"Hello there."}
```

A cancel with a session cancels only that session: `202`, `200` unchanged when it already ended, or `404`.

`202` means Operator accepted the action, not that recording or transcription has finished. Poll `/status` for `loading`, `arming`, `recording`, `transcribing`, `ready`, or an error. A request that the UI cannot acknowledge within three seconds returns `503`; inspect status before retrying a toggle. Responses do not expose transcripts or audio. Disable Local API or quit Operator to stop the server. A port conflict appears as an error in Settings. The main window's webview disables background throttling so commands can be acknowledged while it is hidden. No inference runs inside the HTTP handler.

By default, API recordings paste like shortcut recordings. `paste: false` disables paste for that recording; `paste: true` enables it. Focus must remain in the same app from the start of capture until paste. Keyboard permission is not needed to start or stop through HTTP, but macOS permission is still needed to paste. No permission is bypassed.

In macOS Shortcuts, add **Get Contents of URL**, use the `/dictate` URL, set the method to **POST**, and add the header `Authorization` with the value `Bearer <token>`. Opening the URL in a browser is a GET and does not start recording. The server binds only IPv4 loopback (`127.0.0.1`); other local programs can use it. Foreign Host headers are rejected.

### From a web page

A page cannot read the token, so Operator approves websites by their origin (scheme, host and port, as in the browser's `Origin` header). Expand **Allowed websites** inside Settings → Local API to view or edit the list. It is collapsed by default. An entry is one of:

| Entry | Covers |
| --- | --- |
| `http://myapp.test:8000` | That origin only. Without a port, the scheme's default (`http://myapp.test` is port 80). |
| `myapp.test`, `myapp.test:8000` | That host over http and https, on any port (or the given one). |
| `*.test`, `*.abc.test`, `https://*.abc.test:8443` | Every host below the suffix, at any depth (`x.abc.test`, `y.x.abc.test`), not the suffix itself (`abc.test`). Any scheme and port unless given. |

A wildcard may sit on any domain ending (`*.test`, `*.corp`, even `*.com`); you add it yourself, so you decide how wide it is. Operator refuses only `*`, `null`, paths, other schemes, wildcards in the middle and IP wildcards.

When a page from an origin that is not listed calls the API (its CORS preflight included) and **Ask when a website wants access** is on (the default), the request waits while Operator asks: a system alert names the website and what it wants, with **Always allow** (this origin), **Allow all of abc.test** (adds `abc.test` and `*.abc.test`; offered when the host has a domain above its suffix, so not for `localhost` or an IP address) and **Deny**. A TLD-wide pattern such as `*.test` can only be added in Settings. On approval the waiting request continues and gets its normal answer; Deny gives `403`, and so does no answer within 60 seconds. One alert at a time: requests from the same website join it, other unknown websites get `403` until it closes. Denied websites (and their sites) stay refused until Operator quits; adding one in Settings lets it in. With asking off, unknown websites get `403` at once. Refusals are JSON with a code, the origin and a message, and name the origin in CORS so the page can read them (a refused preflight is a network error to the page):

```json
{"error": "origin_denied", "origin": "http://tool.test", "message": "This website was denied in Operator. Allow it in Operator → Settings → Local API."}
```

Codes: `origin_not_allowed` (asking is off, another website is waiting, or the origin is `null` or not http/https), `origin_denied`, `approval_timed_out`. Settings → Local API also shows recent websites (origin, outcome, request count, last request; since launch, at most 30) with **Allow** for denied or blocked ones.

A request with a valid token gets in from any origin. Responses to allowed websites name the origin in `Access-Control-Allow-Origin` (never `*`) with `Vary: Origin`; preflights allow GET/POST, the Content-Type, Authorization and X-Operator-Token headers, and the private-network preflight header. Browser local-network permissions and the calling page's CSP still apply. Use `credentials: "omit"` in fetch; this API does not use cookies.

```js
const operator = (path, init = {}) => fetch(`http://127.0.0.1:12321${path}`, { credentials: "omit", ...init });
const response = await operator("/dictate/start", { method: "POST" });
if (response.status === 403) console.warn((await response.json()).message);
```

### Keyboard permission after an app update

The listener observes events without modifying them. Keyboard access needs Accessibility or
Input Monitoring; paste needs Accessibility. All signed builds use
the one Developer ID Application identity in `OPERATOR_SIGNING_IDENTITY` (`scripts/signing.sh`). The host installer verifies the
bundle and requires the installed app's designated requirement. Do not reset TCC for
routine updates. Avoid running multiple live builds with the same identity.

API integration checks: `python3 scripts/test-api.py` checks the token, read-only status, rejected requests and the origin paths that never prompt; `--allowed <origin>` and `--refused <origin>` check listed and refused websites. Add `--record` to explicitly test a short microphone recording, start/stop/toggle with paste disabled. This saves a short test clip in the normal history.

## Recording feedback

A transparent, non-focusable Tauri webview renders a React floating pill. A small Rust/AppKit bridge positions it and shows it without activating Operator. The pill appears at the bottom center of the display containing the pointer. Only monochrome voice bars driven by microphone energy are shown, with no timer or labels. A requestAnimationFrame loop smooths 25 Hz microphone levels, with quick attack and gentle release; the bars settle in silence and have no traveling animation while recording. The waveform tapers toward the edges. Bars follow different short slices of microphone history with individual attack and release rates, adding variation without autonomous motion; a stronger response curve lifts ordinary speaking volume while keeping the silence gate and capping peaks within the pill. During transcription, stationary dots show only a left-to-right opacity sweep (20–92% opacity), visible for at least 250 ms without delaying paste; it stops when hidden. The panel cannot take keyboard focus or intercept clicks. Start and stop play different short two-note cues. **Recording sounds** mutes them and is saved locally. Stop sounds play after microphone capture stops. Escape cancels and hides the panel.

Browser example:

```js
await fetch("http://127.0.0.1:12321/dictate", {
  method: "POST",
  credentials: "omit",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({ paste: true }),
});
```

## Dictionary

Open **Dictionary** in the sidebar. Add up to 300 names, acronyms or phrases (comma, Return or paste adds one); click a word to rename it, limit it to apps or delete it. **Export** and **Import** move words between installations and accept older exports. Cohere Transcribe takes no hints, so the words work after transcription: the term fix and a sound-alike shortlist propose a Dictionary word where the text has something that looks or sounds like it, and Qwen3.5 4B decides from the sentence. Nothing is replaced without that decision. Words limited to other apps are never proposed.


### Whisper decoding safeguards

Whisper uses temperature zero without random fallback and does not condition later windows on previous decoded text. This avoids reproduced invented tails on recordings just over 30 seconds. Each request still uses only its own audio and dictionary hints. `whisper/Sources/OperatorWhisper/Text/WhisperOutput.swift` rejects segments starting beyond the audio duration, plus low-confidence segments (average log probability below -1) ending more than 0.5 seconds beyond it. Uncertain speech within the recording is retained. This may omit a low-confidence final phrase with badly estimated timestamps; it is not a general guarantee against hallucinations.

Noise-only audio is never sent to any speech model. `Text/SpeechActivity.swift` counts 20 ms frames more than 3× above the clip's own noise floor (10th-percentile frame level, minimum -60 dBFS) and needs at least 0.15 seconds of them. With dictionary or screen-context hints, Whisper decoding room noise alone looped on hint words or invented phrases such as "and the other side of the screen"; this reached history when pause transcription decoded the silent tail after a pause. The gate also covers near-silent accidental recordings. Speech at or below the noise level may be dropped. As a backstop, `collapse_loops` keeps one copy of a phrase repeated four or more times in a row (at least eight words in total), including a final partial copy. Short emphasis such as "no no no no" is unchanged.

### Dictation cleanup

**Profanity filter** in Settings → Dictation cleanup removes known swear words using the detected or
configured language, then uses the existing Qwen cleanup to repair the sentence. It keeps
ordinary criticism and does not add politeness. Quotes, code, paths and Dictionary names are
protected. If Qwen cannot improve the sentence, the mechanically filtered text remains.
It is off by default and requires Qwen and Sentence rewrite. The conservative lists cover
26 languages, including all Cohere languages; unlisted words/languages stay unchanged.

**Abbreviate units** in Settings → Dictation cleanup uses standard symbols after written numbers:
`3 terabytes` → `3 TB`, `250 milliseconds` → `250 ms`, and `5 kilometers` → `5 km`.
Percent becomes `%` (`100 percent` → `100%`). Number words right before a unit or percent become
digits: `one hundred percent` → `100%`, `three terabytes` → `3 TB`.
It is on by default while cleanup is enabled, with no extra model call. Turning cleanup off
disables it without changing the saved preference.
The value, precision and scale stay unchanged. This first version covers common technical
units; other number words, quotes, code, compound units and general prose stay unchanged.
Turn it off to keep full unit spellings. It applies to new dictations, not old history or commands.

Settings → **Dictation cleanup** starts with **Enable cleanup**. Turn it on to show the cleanup
model, Sentence rewrite, Profanity filter, Abbreviate units, and paragraph/list options.
The model is **Qwen3.5 4B**. Turning cleanup off hides these options, unloads Qwen, and disables
model rewriting, Dictionary decisions, layout, filler removal and unit abbreviations.
All option values are retained for the next time you enable cleanup. The Apple
Foundation Models trial has been removed. Existing Apple selections become Qwen; Off and
all speech, Dictionary and layout preferences are preserved.

Rejected rewrites keep conservative Dictionary fixes. Rejected replies, when available,
stay in the run's `cleanup.diagnostics` field in
`~/Library/Application Support/com.nckrtl.operator/state/runs.json`. These private diagnostics
are removed with their transcript. The native Mac archive keeps all records; the quick-copy feed keeps the newest 100. Hover a transcript's
time for the outcome and retained fixes. Older Apple test history remains readable.

New transcriptions use the MIT-licensed [SpeakoFlow filler component](https://github.com/AbhishekBarali/dictation-cleanup-rules), pinned under `whisper/Resources/vendor/dictation_cleanup/` with its license and source revision. Operator uses only filler removal, not repetition, vocabulary, or emoji rewriting. A small adapter protects quoted words and technical tokens, repairs punctuation left by removal, and converts prose ellipses to periods. History, clipboard and automatic paste receive the same cleaned text. Existing history is unchanged.

Edit `whisper/Resources/cleanup_rules.json` to add/remove standalone filler words per language. An empty language list disables filler removal for that language; unsupported languages retain all words. `enabled: false` disables all cleanup; each punctuation option can be disabled separately. Auto-detection uses the language returned by Whisper. English defaults are um, uh, uhm, umm, uhh, uhhh and erm. Dutch also has eh and ehm. Ambiguous words such as ah, hmm, like and you know are retained by default. The English list is a conservative subset of upstream's dictionary plus erm; Dutch is an Operator addition. No LLM or network request runs during cleanup.

Restart development after changing rules; rebuild/install to update the standalone app. Tests cover upstream's 20 filler/stutter conformance cases separately from Operator's deliberate protections and punctuation behavior. Rule-based cleanup cannot distinguish every literal mention from a hesitation; quote a filler word to preserve it.

## Optional screen context

Settings has a disabled-by-default Screen context switch. When enabled, context is captured from whichever app is focused at recording start, excluding Operator and retired app identities. The previous app allowlist is no longer used. `ScreenContext.swift` reads a bounded Accessibility tree in the background, prioritizing the focused element. It skips identified secure fields and fails closed when the focused element cannot be identified. AX text may include off-screen text exposed by the app. If insufficient text is exposed, the optional ScreenCaptureKit/Vision fallback captures the matching foreground window, with existing Screen Recording permission only. The explicit permission button requests that permission; capture never prompts during recording. Window matching is by process and title; unavailable or ambiguous app support may yield no context. Screenshots are never saved. Do not claim this detects all sensitive text: users should disable screen context when working with sensitive content.

Stop takes only context already ready; cancellation and newer recordings invalidate old callbacks. No OCR wait is added to transcription. The native Mac review archive retains relevant context with its stage evidence; the legacy shell does not persist it. `operator.screenContext` stores the preference; legacy `operator.contextApps` is ignored. Whisper receives a combined initial prompt with dictionary priority and at most 96 screen-context tokens within the existing total 223-token limit. Previous-text conditioning stays off, so context primarily guides the first decoding window. It is a bias, not an instruction or accuracy guarantee. Prompt-budget checks (whisper-checks) and coordinator tests cover warmup, non-persistence and subsequent recordings; real AX/OCR accuracy requires a supported app and macOS permissions. Use `scripts/smoke.py --context "example topic"` for inference checks.

Settings displays last-completed-transcription screen-context evidence returned by the matching Whisper worker result. Counts describe the bounded screen terms selected for Qwen's Reference line, not merely captured text. Words chosen shows those terms, and the full preview shows the Reference line with Dictionary terms. Counts use Qwen tokens. Cleanup off or Dictionary-only mode reports no screen terms. `GET /status` exposes the same metadata as `lastScreenContext` (tokens, promptTokens, reason). The HTTP status endpoint exposes counts only, never captured text. This confirms prompt inclusion, not that it changed a word choice. Evidence resets on app restart; cancellation or stale results must not replace it.


Screen-context selection now excludes AX control labels, uses visible character ranges where available, and orders text by distance from the focused input with a penalty for other columns. OCR uses the same spatial priority. Capture is bounded to 300 AX nodes / 1.5 seconds and 8,000 characters. Qwen screen selection keeps distinctive terms first, nearest-first, then adds nearby phrases of up to three words between stop words, punctuation and line breaks. Common words such as "Swamp serve" are included. Numbers and words shorter than three characters are dropped. The 320-token screen budget uses Qwen's tokenizer, with half reserved for phrases; it is separate from the existing 60 Dictionary slots. Case-insensitive duplicates are removed, including Dictionary terms. English and Dutch stop words plus the configured language apply consistently at prefill and Stop. Whisper's own distinctive-term selection and 96-token screen limit remain unchanged. This is a heuristic, not semantic relevance or a guarantee of recognition. Whisper's total Dictionary-first budgeting remains unchanged.

Settings has an expandable preview of the chosen Qwen screen terms and Reference line returned by the matching inference result. The preview changes with the next result or restart. Native Mac stage evidence retains the reference privately in the review archive; HTTP status does not expose it. Screenshots are still never saved. Use this preview to check term inclusion before judging recognition accuracy.

Stop-word data and its license/revision are under `whisper/Resources/vendor/stopwords_iso/`. This filtering affects temporary context only, never the spoken transcription or saved dictionary. The preview shows the exact resulting terms; a filtered-only result is reported separately from missing context.


Screen-context trial now uses screenshot-only extraction, not Accessibility text. Accessibility is used to identify the focused field/window and skip identified secure fields; ScreenCaptureKit captures that window and Apple Vision runs accurate OCR with language correction disabled. Existing Screen Recording permission is required. Capture failures and missing permission appear as a source status rather than silently using AX text. The in-memory preview includes raw OCR text (bounded to 8,000 characters), selected Qwen terms, and the Reference line; HTTP status exposes the source label and counts only. No screenshot is saved. `scripts/test-screen-ocr.swift` exercises the same Vision function with a generated text image; this does not replace a live permission/window-capture check.

OCR is prepared on a synthetic image when screen context is enabled (including startup), without capturing the screen. Vision initialization was measured at ~29 seconds cold vs ~67 ms on the second test call. Recognition is serialized on a utility queue; obsolete recordings are checked before queued OCR starts. Vision failures retry on CPU. Capture and recognition failures include the error domain/code/message in the source status. Recording/transcription never waits for OCR.

After a live `TextRecognition.CRImageReaderError 1`, screenshot capture explicitly requests BGRA pixels and OCR materializes each image into owned 8-bit sRGB RGBA bytes, composited on white and bounded to 3,000 pixels on its longest edge. Both default and CPU recognition use this normalized image. This targets image-format/surface-read failures; do not describe the original error as proven sleep or idle eviction. The OCR test checks format conversion, sizing and technical-word recognition.

Screen capture matches the focused AX window against same-process, layer-zero ScreenCaptureKit windows by bounds (4-point tolerance), because browser AX titles can differ from capture titles. An exact title breaks a geometry tie; without bounds, only a unique nonempty exact title is accepted. Ambiguous or unmatched windows are skipped. Focus-change and window-match failures have separate Capture diagnostics. Validate selection with `swiftc native/Sources/OperatorNative/ScreenWindowMatch.swift scripts/test-screen-window-match.swift -o /tmp/operator-screen-window-match && /tmp/operator-screen-window-match`.

Screen capture permission uses a labeled settings switch reflecting macOS permission. Enabling requests access; disabling opens macOS Screen Recording settings because Operator cannot revoke its own permission. Permission state refreshes when Operator regains focus. The separate Screen context switch controls whether Operator uses that access.

## Voice commands

Operator includes voice commands. Turn on **Voice commands** in Settings → Commands (on by default). Briefly press and release **right Option + right Command** together, say a command, and tap right Option. Commands run on this Mac, without a model or network request. Anything Operator does not recognize is pasted as dictation, like a normal recording. Ordinary dictation and API recordings never run commands.

- An app: “Claude”, “T3”, “T three”, “Open Chrome”.
- A window: “T3 left”, “Chrome top right”, “Full screen” (the app you were in), “Maximize Chrome”.
- A display: “T3 to the Studio”, “Chrome left on the LG”, “Move T3 to the laptop”, “T3 to the other screen”. Use a word from the display's name, or laptop, main, external, the other screen, or the left/right/upper/lower screen.
- Close or quit: “Close window”, “Quit Spotify”, “Force quit Chrome”. “Quit” alone quits the app you were in.
- A website: “Open github dot com”, “Go to example.com in Safari”. Say the whole address; it must be the only one in the command.
- A room: “Orbit”, “Switch to DLF”, “Room DLF”.
- Several steps: “Open T3 on the right and then open its browser”.

Windows go to the display with the pointer unless you name one. Operator checks each result: the app is in front and the window bounds match within six points. A website counts as opened once the browser is in front. Escape cancels a command; an action already sent to macOS may still finish. See [Voice commands](docs/routines.md) for saved commands, custom triggers and history (the online planner and the app controls trial are off for now).

The Laya and Jev command models were removed on 2026-09-30. Git tag `laya-jev-last` marks the last version with them.

### Dictation features

Operator provides Sentence rewrite, per-app Paragraphs and lists, Stream text,
and Operator server with local fallback and Test connection. It supports device sign-in,
Dictionary sync and transcript upload alongside voice commands.

## Neutral appearance

Every app uses DesignKit's fixed neutral appearance: ink primary actions and neutral
selection. Settings has no Theme section or accent picker. Switches are system green
when on; iOS uses the native full size and macOS keeps the compact DesignKit size.
Old stored accent preferences are unused and left in place.

For active Settings switch captures, add `OPERATOR_UI_NATIVE_SNAPSHOT=1` to
`OPERATOR_UI_SCREEN=settings OPERATOR_UI_SNAPSHOT=<absolute PNG path>`.
The Debug-only mode captures its own window with ScreenCaptureKit and retains disposable
demo storage, with no helpers, event taps or API listener. Light/dark use
`OPERATOR_UI_APPEARANCE`; `OPERATOR_UI_SCROLL=about` captures the Settings bottom.

### Language and cleanup model

Settings → General → Language offers **Auto-detect** (default) and **English**.
English skips automatic language detection for live and final transcription, locally and
on the Operator server. For the smallest memory use, choose English and turn off the existing
Voice commands switch: Whisper is then neither downloaded nor loaded, and any loaded Whisper
is released. Auto-detect or Voice commands on needs Whisper. Cohere stays loaded. With English
and Voice commands on, Whisper supports acoustic command matching but does not detect language. Both language and cleanup model changes are disabled while recording
or transcribing.

With cleanup and **Abbreviate units** enabled, spoken quantities use digits: “one, two and three”
becomes `1, 2 and 3`, “three apples” becomes `3 apples`, and “three terabytes” becomes `3 TB`.
Common prose uses such as “one of them” and “one by one” stay as words.

The **Enable cleanup** switch in **Dictation cleanup** controls Qwen and all cleanup options. Off disables
sentence rewriting, Dictionary decisions, and paragraph/list layout. It cancels cleanup
downloads, unloads the cleanup model, and makes no local or server cleanup calls. It retains
the selected engine and rewrite/layout preferences. Filler removal and unit abbreviations are also disabled.
Existing Apple selections become Qwen. Saved language selections stay unchanged; missing language settings default to Auto-detect.
