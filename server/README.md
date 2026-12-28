# Operator server

Runs Operator's speech models on another computer with an NVIDIA GPU, so the Mac does not have to.
Operator uses it when Settings → Operator server is on, and runs the models itself when the server
cannot be reached.

The server runs four model calls and nothing else:

| Call | Model | Local equivalent (operator-stt) |
| --- | --- | --- |
| `transcribe` | Cohere Transcribe (bf16) | `CohereTranscriber.transcribe` |
| `detect` | Cohere Transcribe 2 (bf16), its language token only; for Mac builds from before Transcribe 2 | `Transcriber.detect` |
| `decide` | Qwen3.5 4B or Gemma 4 E2B, constrained digits | `Cleaner.decide` |
| `rewrite` | Qwen3.5 4B or Gemma 4 E2B, greedy text | `Cleaner.complete` |

All rules stay in operator-stt: routing, live transcription, the term fix, the shortlist and
the decision prompt (it sends token IDs). A change to Operator's prompt never needs a server
change. Pinned model revisions are in `operator_server/models.py`.

The default cleanup model is Qwen3.5 4B. To use Gemma instead, set
`OPERATOR_SERVER_DECISION_MODELS=gemma4-e2b` in the engine container. The pinned Gemma weights
require access to the Google repository on Hugging Face for the initial download. Use a
read token with access to that model. Its text layers and output head use BF16. The large
untied embedding table uses four bits per weight. The Qwen weight setting does not affect Gemma.
Run `HF_HUB_OFFLINE=1 python test_gemma4_cuda.py` from the engine directory in a separate GPU
container with the weights cached to check the Mac token IDs, draft rejection and prefix reuse.

Each call replays CUDA graphs captured at start (`cohere_graph.py`: the encoder per padded
length, one decoder step, and verify passes of up to 512 tokens; `qwen_graph.py`: one pass per input length 1–192 on fixed state
buffers, inputs up to 9 tokens per key/value bucket 512/1024/2048; `gemma4_graph.py`: fixed key/value
buffers for the text layers with shared attention, draft verification up to 33 tokens, and one-pass
rewrites with drafts up to 128 tokens; `detect` runs
transformers' code: one encoder pass and one decoder step), instead of thousands of kernel launches from
Python. Same output as transformers' code (191/192 texts identical on the TTS set, the other one
"room's"/"rooms"; every language and decision the same); Cohere 56 → 32 ms per call.
`OPERATOR_SERVER_GRAPHS=off` runs transformers' own code. vLLM, FP8 and PyTorch 2.13/CUDA 13 were
measured and not faster for single requests. No graph is captured after the start: a shape without
a graph runs the same code without one.

Speed without other text (`engine/bench/README.md` has the measurements and how to repeat them):

- **Encoder sizes.** Each 35 s chunk of a long recording runs in the smallest encoder graph that
  holds it (256, 512, 1024, 2048 or 3520 mel frames; a 35 s chunk has 3,501). The 3584-frame
  graph was a third slower than 3520. A chunk over 3520 frames, which the pinned feature
  extractor never makes, runs on transformers' own code.
- **Drafts for Cohere.** On the stream route a pass over the recording keeps its tokens. The next
  pass, over more audio, does not decode a complete 35 s chunk again when its samples, language
  and limits are the same, and it uses the last chunk's tokens as a draft: one verify pass checks
  them all, and a token is kept only where it is the greedy one. Passes of different shapes round
  differently, so where the two best logits are closer than 0.5 the step graphs decide, replayed
  from the last position they decided. The tokens are plain step decoding's.
- **One-pass rewrites on Gemma.** The prompt's rest and a draft of up to 128 tokens go through the
  first 15 layers together; only the drafted positions go on. Where the two best logits are closer
  than 1.0 (`OPERATOR_SERVER_GEMMA_TIE_GAP`), the passes from before decide that token, so the text
  is theirs. `OPERATOR_SERVER_GEMMA_TAIL=off` uses only those passes. A decision reads the output
  layer's rows of its allowed tokens only (the same logits).
- **Opt-in, because they change close calls:** `OPERATOR_SERVER_MEL=gpu` (log-mel features on the
  GPU; 2 of 120 real passes gave another token at a tie) and `OPERATOR_SERVER_COMPILE=gemma-tail`
  (`torch.compile` kernel fusion; see the bench notes). The compiled code goes to
  `OPERATOR_SERVER_COMPILE_CACHE` (default `torch-compile` in the data folder), which is made
  only when the option is on; a pass that fails to compile runs uncompiled.

## Run it

Needs Docker with the NVIDIA container toolkit and a 16 GB GPU or larger: about 18 GB in 16-bit, about
14.7 GB with the 8-bit Dictionary model. **Model precision** (Server page, or `OPERATOR_SERVER_WEIGHTS`
which then wins): Auto (default) loads 16-bit on cards with 20 GB or more and Qwen in 8-bit below
that; speech stays 16-bit. A change restarts the engine. Startup takes
about 30 s after the models are cached (loading, kernel compilation, graph capture).

```sh
docker compose up -d --build        # the first start downloads about 14 GB into the models volume
docker logs -f operator-server         # "listening on 0.0.0.0:12330" when ready (about 1 minute later)
docker exec operator-server artisan app:user you@example.com   # an operator; prints a password
```

Then open the web UI on port 12332 and add a client for each app (or
`docker exec operator-server python -m operator_server --create-client "My Mac" --kind operator`).

One image holds both parts: the engine (ports 12330 and 12331) and the web UI (FrankenPHP on
12332; `docker/entrypoint.sh` starts both, and the container stops when either stops). The UI
keeps its database, app key and storage in the data volume (`/data/web`) and reaches the admin API
inside the container. `OPERATOR_SERVER_WEB=off` runs the engine alone. A watchdog ends the engine when the GPU is gone (a model call
stuck for 60 s, or a CUDA error; running out of memory only fails that request) and probes an idle
GPU every 30 s; the container stops with it and `restart: unless-stopped` starts it again (Docker
itself never restarts an unhealthy container). `/health` answers 503 with the reason. Behind a TLS proxy set
`FORCE_HTTPS=true`.

The compose file publishes the ports on 127.0.0.1 only. Publish it on the server's WireGuard
address with `OPERATOR_SERVER_BIND=<address>`, or on several addresses with a
`compose.override.yml`. The server has no TLS of its own: WireGuard encrypts the connection.
A LAN address works too, but carries recordings and the token in plain text.

In Operator: Settings → Operator server → Address `<WireGuard address>:12330` (more addresses
separated by commas, tried in order: WireGuard first) and the token.

Environment: `OPERATOR_SERVER_NAME` (shown in Operator), `OPERATOR_SERVER_TOKEN` (else `/data/token`,
made on the first start), `OPERATOR_SERVER_PORT` (12330), `HF_TOKEN` (for gated models only).

Checks: `python3 check.py ws://host:12330 <token> <16 kHz wav>…` against a running server;
`server/engine/test_protocol.py` (stub models, part of `bun run test`) for the protocol.

## Clients

Every app that uses the server is a client with its own token (`operator_server/clients.py`):
`<data>/clients.json` (0600) keeps each client's name, kind (`operator`, `diction`, `gateway`,
`other`), the SHA-256 of its token and the first six characters for recognition, when it was
made, last seen and revoked, and usage (connections, requests, seconds of audio). A token is shown
once, when the client is made or its token rotated. A revoked or rotated token stops at once and
closes the client's open connections. The first start after the switch to clients turns the old
single token (`<data>/token`) into "First client", so existing apps keep working.

```sh
python -m operator_server --create-client "My iPhone" --kind diction   # prints the token
python -m operator_server --list-clients
```

These go through the running server's admin API, or edit `clients.json` when no server runs.

**Admin API** (`operator_server/admin_api.py`, for the web UI in `server/web`): `127.0.0.1:12339`
by default (`OPERATOR_SERVER_ADMIN_HOST`, `OPERATOR_SERVER_ADMIN_PORT`), with the admin token as
`Authorization: Bearer` (`OPERATOR_SERVER_ADMIN_TOKEN`, else `<data>/admin-token`; print it with
`--print-admin-token`). `GET /admin/status` (with `performance`: per kind of model call in the last
15 minutes, the count, errors, and median and 95th-percentile queue wait and GPU time); `GET /admin/clients`; `POST /admin/clients`
`{name, kind}` (answers with the token); `PATCH /admin/clients/{id}`; `POST
/admin/clients/{id}/rotate`; `POST /admin/clients/{id}/revoke`; `DELETE /admin/clients/{id}`.

**Web UI** (`server/web`, Laravel): sign in, an overview (engine, models, GPU memory, today's
usage, addresses). Legacy client controls live on Server; the old `/clients` page redirects
to Server. A new client token is shown once.
In the image it needs no settings. Outside the image (development) it reads `OPERATOR_ENGINE_ADMIN_URL` and `OPERATOR_ENGINE_ADMIN_TOKEN` (or `OPERATOR_ENGINE_ADMIN_TOKEN_FILE`),
and `OPERATOR_ADDRESS_OPERATOR`, `OPERATOR_ADDRESS_OPENAI`, `OPERATOR_ADDRESS_DICTION_GATEWAY` for the addresses
it shows (`OPERATOR_ADDRESSES_FROM_REQUEST=true`, set in the image, fills unset Operator and OpenAI
addresses from the host the browser used). Accounts: anyone can sign up (each account gets a personal team; an invitation link joins a
team, Settings → Team). A new account signs in once its address is verified, which needs outgoing mail (below);
one made from the link in an invitation's email is verified already and joins the team at once. The link the team
copies in Settings proves no mailbox: that account verifies first, then accepts the invitation. Owners and admins can invite members to their current team, including a personal team. Operators see the engine (Server) and its clients; make one with
`php artisan app:user <email> --name=<name>` (prints a password; run it again to reset it and sign that user
out everywhere; a second factor stays). Design:
`docs/platform.md`. Checks: `composer --working-dir=server/web check`.

**Sign-in** (`server/web`, [Keyring](https://github.com/keyringauth/keyring)): passwords, authenticator apps,
passkeys and recovery codes; a second factor is optional. Settings → Security also lists sessions and
trusted browsers. Those are browsers: the Operator apps are paired devices, on the Devices page, and
stay signed in when a browser session ends. Set `APP_URL` to the URL people open: passkeys only work on it.
A daily job in the container removes ended sessions and old security events.

**Mail**: verification links, password resets, security notices and invitations are emailed. The image's
default, `MAIL_MAILER=log`, sends nothing and writes them, links included, to the container's log. For real mail set these
next to `compose.yml` in `.env`, or in the environment, and start the container again:

```sh
APP_URL=https://operator.example.com
MAIL_MAILER=smtp
MAIL_HOST=smtp.example.com
MAIL_PORT=587
MAIL_USERNAME=operator
MAIL_PASSWORD=…
MAIL_FROM_ADDRESS=operator@example.com
MAIL_FROM_NAME="Operator Server"
# MAIL_SCHEME=smtps   # TLS from the start; port 465 uses it by itself
```

**Sign-in import**: the first start of a release with Keyring copies the sign-in methods of the release before it
(`docker/import-sign-in-methods.sh`), after the migrations and before the web UI starts: a dry run, the
import, then it clears the sessions, so everyone signs in again. The reports are `/data/web/sign-in-import/dry-run.txt`
and `import.txt`. Success writes `/data/web/sign-in-methods-imported`, and later starts skip the import. Never delete that
file: a second import can bring back a passkey its user removed. Back up `/data/web` before this
start. When something cannot be imported the container stops, engine included, and says why in its log
(Docker's restart policy tries again, so stop it first):

- "will be refused at sign in" for RS256: add `'webauthn' => ['algorithms' => ['ES256', 'EdDSA', 'RS256']]`
  to `web/config/keyring.php`, build the image again and start it.
- "can't be decrypted": `/data/web/app-key` is not the key the old release used. Put that one back.
- "an earlier import left this out": a start was interrupted during the import. Nobody has signed in
  since, so empty the table and start again.

Also empty the table before you go back to the old image after a failed start. Once people have signed in on the new
release, do not go back: the old one still has the sign-in methods they removed.

```sh
docker compose run --rm operator-server python -c "import sqlite3; db = sqlite3.connect('/data/web/database.sqlite'); db.execute('delete from keyring_authenticators'); db.commit()"
```

**Devices**: Add device opens a modal where you name the iPhone and generate a single-use
QR code for the current user and team, valid
for 10 minutes. Scan it with the iPhone Camera, tap Open Operator, then confirm the server in Operator.
The code stays in the URL fragment; the app redeems it with
`POST /api/devices/pair {code, name, platform: ios, device_key}` and receives a normal device token. The web name overrides the phone’s reported name.
The existing device-code flow remains available (`DeviceSignInController`, `docs/platform.md`
"Device"): `POST /api/devices/authorize {name, platform: mac|ios|other, device_key}` answers
`device_code`, `user_code`, `verification_uri_complete` (the app opens it; the user approves at
`/device` and picks the team); the device polls `POST /api/devices/token {device_code}` (errors
`authorization_pending`, `access_denied`, `expired_token`, `invalid_grant`) until it gets its
token. `GET /api/devices/me` and `POST /api/devices/sign-out` take it as `Authorization: Bearer`.
Ten devices per user; unused for 90 days: signed out (`devices:prune`, daily, run by the
container). The timer records its last successful UTC day in the web data volume. It catches
up at startup and retries a failed prune after five minutes. Pairings stay for a day after expiry.
Settings → Devices lists them with usage, signed-out ones too.


## Other dictation apps (Diction)

Port 12331 serves the OpenAI transcription API (`operator_server/openai_api.py`):
`POST /v1/audio/transcriptions` with a multipart `file` (any format ffmpeg reads; an iPhone's
M4A works; a 16 kHz mono 16-bit WAV is read directly, with the same samples and without starting
ffmpeg), limited to 30 minutes and decoded off the event loop, optional `language` (else Cohere Transcribe 2 writes the language token itself before the text, in the same pass, and the response's `language` is that code; long audio uses its first chunk's language),
`response_format` json, text or verbose_json; `GET /v1/models`, `GET /health`. It needs a
client's token or a signed-in device's token as `Authorization: Bearer`
(`OPERATOR_SERVER_OPENAI_AUTH=off` drops that).

Signed-in devices use server-side Qwen cleanup by default. It gives the Mac's text: `operator_server/mobile_cleanup.py` runs the Mac's pipeline with Operator's defaults
(Sentence rewrite on, Dictionary decisions and the term fix on, profanity filter off, Abbreviate
units on): the loop backstop, the filler rules, then per sentence the Dictionary proposals (the
account's active, global words, up to 300; the Reference line takes the first 60), strong ones
replaced by default, one guarded rewrite with the Mac's prompt and `CleanupGuard`, and a refused
or missing reply keeps the replacements and the filler rules' work. Units and number words follow
the layout pass (`3 terabytes` → `3 TB`, `one hundred percent` → `100%`). Other languages keep the
filler-free transcription. The ports live in `cleanup_text.py` and `cleanup_terms.py`; the prompts
are encoded as the Mac encodes them. Only screen context differs: the phone has none, so the
Reference line holds Dictionary words only. `engine/parity/` checks all of it against the Swift code
(see its README).

Spoken punctuation ("base colon 5" → `base:5`, "feature slash login" → `feature/login`,
"0 dot 5 dot 6" → `0.5.6`; the Mac's Settings → Spoken punctuation) is on by default. The
iPhone's Settings → Spoken punctuation sends `punctuation=false` (multipart, `/v1/layout` JSON) or
`"punctuation": false` in the streaming `start` when it is off; the words then stay as spoken.

Set multipart `cleanup=false` to bypass all cleanup. Legacy/API client tokens keep raw
transcription by default and can opt in with `cleanup=true`. Streaming accepts the same
option as a JSON boolean in `start`, before any audio. Dictionary changes apply to the next
recording. Streaming partials, the full final result and its tail all use cleanup; cleanup
time is included in the reported processing seconds. Mac model calls remain client-managed.
The profanity filter is ported but has no phone setting yet, so it stays off (the Mac's default).

`GET /v1/stream` (WebSocket, Operator for iPhone): the app streams the recording while you talk, so
the stop waits for no upload. Binary messages: the samples in order (16 kHz mono int16,
little-endian). Before the samples the app may send `{"type": "start", "pause": <seconds>, "language"?}`
(how long a silence lasts before a phrase is sent; 0.2 to 3, default 0.8; the iPhone setting
"Pause before a phrase"). An optional language code fixes the language of live phrases; omitted,
Cohere writes it with the first phrase, and later phrases keep it. The iPhone's Transcription → Language setting applies to notes, keyboard
dictation, and upload fallback. Then `{"type": "stop", "samples": <count sent>, "language"?}`. While
you talk, that pause after at least 0.16 s of speech sends `{"type": "partial", "text", "language",
"seq", "samples"}` (the words since the previous pause) and leaves the socket open. Speech is a
frame about 10 dB above the noise of the last two seconds, and at least −60 dBFS, so a whisper
still counts and room noise does not keep the phrase open. That pause is
when the phone shows the phrase, so you can type and then keep talking. Answer:
`{"type": "result", "text", "language", "duration", "seconds", "tail", "partials"}` (the same rules
as an uploaded file) or `{"type": "error", "code", "message"}` (`audio-missing`, `too-long` over 30 minutes, as long as an upload may be;
`bad-request`, `failed`), then the server closes. `text` is always the whole recording in one pass.
`partials` counts the phrases already sent; `tail` is the speech after the last of them (with no
pause yet, `tail` repeats `text`). When phrases were sent, the stop first sends
`{"type": "tail", "tail", "language", "partials", "seconds", "layout", "layoutRequested"}` and
keeps the socket open: the tail is transcribed, cleaned and laid out (after the sent phrases, as
read-only context) before the passes over the whole recording, so the keyboard types it without
waiting for work that grows with the recording. The `result` follows with the whole `text` and
the same `tail`; clients that do not know `tail` ignore it. A start with `"live": false` (the
iPhone with Stream text off, and its notes: it streams the audio but shows nothing until the stop)
gets no phrases and no `tail` message, only the `result`: what the app types or saves is the
whole-recording `text` (builds 37 to 43 typed phrases and a tail joined, each
transcribed alone, and gained "Thank you." and stray words). The text then arrives after the whole
pass, not early. Clients that do not send `live` get phrases and the `tail` message as before. If the app leaves during the stop,
the server skips the remaining passes. The history write (signed-in devices) happens after the
answer. A trailing closing is removed when that ending is much quieter than the speech before it.
That is how Cohere and Whisper report a breath or silence: "thank you", "thanks for watching",
"bye", "please subscribe", "dank u", "doei", "opnieuw". A closing said at the same loudness,
or a dictation that is only that closing, stays. A bare "you" is left as it is. `{"type": "cancel"}` closes without a result. One
dictation at a time per user, as on port 12330. The final text is never cut at pauses: Cohere hears the
whole recording (split only past 35 s, at the quietest moment). A partial is only the live phrase.

With `live: false` and cleanup enabled, the server prepares the result at every pause of the
recording, whatever its length, and keeps that work on that connection only. A later pass uses
a piece of it only for the exact input it was made from:

- a complete 35 s chunk of the recording (Cohere cuts at the quietest 0.1 s of each 35 s
  stretch's last 5 s, so a chunk before the last no longer changes) with the same samples,
  language, mode and token limit is not decoded again;
- the last chunk is always decoded again on the audio as it is at that pass. Its earlier tokens
  are only a draft, checked token by token, so samples after the last pause (a quiet last word)
  are never lost;
- a sentence is cleaned again unless its input, language, preceding text and Dictionary settings
  are the same; a layout call is made again unless its prompt and input are the same;
- the whole text is used as it is only for the same number of samples and the same language.

At the stop, a pause pass over exactly the final audio and language is finished and used. Any
other pass in flight is obsolete: its model call in flight finishes, the rest is dropped, and the
stop's pass uses what was finished. A failed preparation retries at Stop.

Uploads and streamed phrases, tails and final results bypass the models without 0.15 s of speech,
the Mac's energy gate (`SpeechActivity.swift`): 20 ms frames above 3× the recording's 10th-percentile
level, at least −60 dBFS (a clip under 2 s counts the rest as silence). A phrase and the tail are
measured on the samples that are transcribed, against the whole recording so far. Speech already
heard is always transcribed, whatever the floor: the whole recording after a phrase was sent, held
or heard (speech, then a pause), and the tail when it holds a held word, so steady sound after the
voice that raises the floor cannot lose it. They return empty text, so
opening and closing the microphone or steady room noise cannot become "Thank you.". A phrase whose
text is one word or a closing, heard in under 1 s of speech since the last held part, is not sent
alone: its audio joins the next phrase, or the tail (the Mac transcribes a part with under 1 s of
speech together with the audio around it). The tail is transcribed on its own; a short word said
there stays, loud or quiet (a breath heard there as a word that is not a closing stays too). Closing
checks also apply to live phrases. A whole closing attributed to under 150 ms of sound is
discarded. Trailing-closing removal otherwise still needs a quieter separate ending; the phrase
list alone is not grounds to delete spoken words. The Mac also checks every decode with Silero VAD;
the server does not run Silero. Protocol checks cover these cases.

- Diction's iPhone app, no streaming: Self-Hosted → URL `http://<server address>:12331`,
  API Key = a client token (`--create-client "iPhone" --kind diction`).
- With streaming: Diction's gateway in front of it (`CUSTOM_BACKEND_URL=http://operator-server:12331`,
  `CUSTOM_BACKEND_AUTH="Bearer <client token>"`, `DEFAULT_MODEL=custom`); the app then points at the
  gateway. Run it as a separate container, for example `operator-diction-gateway`.

## Notes

Operator for iPhone keeps its notes on the server (`operator_server/notes.py`, `<data>/notes.sqlite3`),
on port 12331 with a client or device token: `GET /v1/notes` (live notes; `?since=<now from the last
answer>` lists every change, deleted notes too), `PUT /v1/notes/{uuid}` `{text, created_at?,
language?, audio_seconds?}`, `DELETE /v1/notes/{uuid}` (kept as deleted, so other apps sync it).
The app makes the ids; the last write wins. Notes and dictionary words are private to the
signed-in user, shared across that user's devices and teams. Legacy client tokens have separate
lists; authentication-off requests have a separate open list. UUIDs, tombstones, duplicates and
limits are scoped to that owner. The engine migrates old attributed rows when their original
device authenticates; it never guesses an account for unattributed or other devices' rows.
Already-synced local words cannot be safely removed automatically after the old global-store bug.

## Dictionary

Dictionary words use the same sync (`operator_server/dictionary.py`, `<data>/dictionary.sqlite3`):
`GET /v1/dictionary` (live words; `?since=` lists every change, deleted words too),
`PUT /v1/dictionary/{uuid}` `{word, apps?}`, `DELETE /v1/dictionary/{uuid}`. `apps` is
`[{id, name}]`; none means the word is used in every app. A word is at most 80 characters,
and each owner holds at most 300 live words.

## Protocol (version 1)

One WebSocket per Operator worker: `ws://host:12330/v1` with `Authorization: Bearer <token>`.
Wrong or missing token: HTTP 401. `GET /health` answers `ok`.

The server first sends `{"type": "ready", "protocol": 1, "version", "server": <name>, "models"}`.

**Audio** goes as binary messages in operator-native's fd 3 frame format (little-endian): u8 kind
(1 samples, 2 drop), u8 id length, id (UTF-8), u32 offset, u32 count, count × i16 (16 kHz mono).
A session starts at offset 0; samples the server already has are skipped (a replay after a
reconnect sends everything again); a frame after a gap is ignored. Sessions belong to their
connection (at most 8). The worker streams every recording while it grows, so a request only
names samples: `"audio": {"session": <id>, "start": <sample>, "end": <sample>}`. A request
waits up to 5 s for its samples (`audio-missing` after that). Audio that is in no recording
(imports) is sent as a session of its own and dropped after the request.

**Requests** are JSON with an `id`; the answer is `{"type": "result", "id", …}` or
`{"type": "error", "id", "code", "message"}`. Model calls run one at a time on the GPU.

| Request | Fields | Result |
| --- | --- | --- |
| `ping` | | |
| `transcribe` | `audio`, `language` (Cohere's 14; `auto` or none: Cohere writes it) | `text`, `language` (the code used), `seconds` |
| `detect` | `audio` (its first 30 s), `frames` (ignored; Whisper's window before Transcribe 2) | `probabilities` (Cohere's 14 languages → p), `seconds` |
| `prefix` | `ids` (the decision prompt's fixed prefix), `tokens` (special token name → id) | `prefix` (its key) |
| `decide` | `prefix`, `input` (the user turn's ids), `items` (`forced` ids, `allowed` digit ids), `threshold` | `choices`, `probabilities`, `seconds` |
| `rewrite` | `prefix`, `input` (ids after the prefix), `limit` (at most 512), `stop` (ids that end the reply), `drafts` (optional: token runs the reply likely copies, the transcript first) | `tokens` (the reply's ids, without the stop id), `seconds` |

`prefix` prefills the fixed prefix once; its key is the first 32 hex digits of SHA-256 over the
ids as little-endian int32. Client token arrays must contain integer IDs within the model's
vocabulary. The prefix, request tokens and maximum reply must fit the 2,048-position cache;
invalid arrays fail with `bad-request` before CUDA state changes. Each model keeps 16 exact prefixes, ordered by last registration or validated `decide`/`rewrite` use.
Invalid requests do not refresh recency. A valid request refreshes recency before inference, even if
inference then fails. Cache mutation and inference stay on the single GPU queue. A prefix dropped while a request waits
also answers `unknown-prefix`; `decide` or `rewrite` with an unknown one fails with
`unknown-prefix` (the worker sends the prefix again and retries). `tokens` must match the
server's tokenizer (`tokenizer` error otherwise). `decide` works as `Cleaner.decide`: the input
plus the first item's forced ids is one prefill; each further item is one pass over the chosen
digit plus its forced ids; the choice is the likeliest term with p ≥ `threshold`, else 0.
`rewrite` (Operator's Sentence rewrite, 2026-10-08) works as `Cleaner.complete`: greedy, and with
`drafts` speculative (several drafted tokens checked in one verify graph; a rejected token rolls
the linear layers back and runs the kept ones again). Its prefix is the rewrite prompt plus the dictation's
"Reference:" line. It was added without a protocol change: an older server answers
`unknown-request` and Operator rewrites on the Mac.

**Cancel** (2026-11-11, no protocol change): `{"type": "cancel", "call": <id>}` has no `id` and
no answer. Operator sends it when a call missed its timeout and ran on the Mac. The server drops
that request: one still waiting for its audio, its turn or the GPU thread never reaches the GPU,
and one already running finishes without an answer. A connection that closes drops its requests
the same way, so a retry never queues behind work nobody waits for. Pings answer on the event
loop, also while the GPU works. An older server answers `cancel` with `unknown-request` and
`"id": null`, which Operator ignores.

Audio sessions accept at most 30 minutes of 16 kHz PCM. An over-limit session answers audio
requests with `too-long` until it is dropped. Replayed samples count only once.

Error codes: `too-long`, `audio-missing`, `unknown-prefix`, `tokenizer`, `unknown-request`, `failed`.

### Logo

`../branding/operator.svg` is Operator's shared mark. Run `bash scripts/generate-branding.sh`
from the monorepo root to refresh the UI component, favicons and Mac/iOS assets.
For a UI-only preview on a deployed server, build the Docker `web` target from the deployed source,
then copy its `public/build/` and changed public assets into `operator-server:/app/web/public/`.
Keep that deployed source updated for the next full image build. This does not restart the speech engine. Back up the existing public files first.

### Transcript history

After signing in, open **Transcripts** in the web UI. The private table lists your recordings
with their device, destination application (Mac), creation time, audio length and word count.
Open a row for the full text, language and transcription time. Saved iPhone recordings share
this list; there is no separate notes category. Related streams remain separate entries.

The engine saves completed iPhone streams/uploads and mirrors saved iPhone text through a
retryable `/data/transcript-outbox.sqlite3` queue. Existing saved recordings attributed to a
signed-in device are staged once on the first startup after upgrade. Later note saves stage
the latest text with the note in one transaction. The periodic history flush retries pending
entries until they are queued in the durable outbox. Older hand-made client tokens have no user owner,
so their saved recordings are not assigned to an account. Operator sends its final dictation
and application context to `POST /api/devices/transcripts`; failed Mac uploads remain only in
local history for now. No audio is stored by transcript history.

Checks: `web/tests/Feature/TranscriptsTest.php`, `web/tests/Browser/TranscriptsTest.php`, and
`uv run --with websockets --with numpy --with aiohttp python3 engine/test_transcripts.py`.

## Docker deployment

Deploy a copy of this folder to the GPU machine. Put host-specific settings in a
`compose.override.yml` next to `compose.yml` (keep it out of git: it holds addresses and tokens).
Compose project, container, image, network and volumes are all `operator-server`
(`operator-server-data`, `operator-server-models`).

```sh
cd /path/to/operator-server
docker compose -p operator-server -f compose.yml -f compose.override.yml build
docker compose -p operator-server -f compose.yml -f compose.override.yml up -d --no-build --pull never --wait --wait-timeout 600
curl --fail http://127.0.0.1:12330/health
curl --fail http://127.0.0.1:12332/up
```

The web UI listens on port 12332. Put a TLS proxy in front of it for a public host name. Because
the web host does not carry the dictation WebSocket or the OpenAI API, set
`OPERATOR_ADDRESS_OPERATOR` and `OPERATOR_ADDRESS_OPENAI` in the override to the addresses your
devices use (for example `192.0.2.7:12330` and `http://192.0.2.7:12331`).

The GPU holds one server at a time, so a restart stops dictation through the server until the new
container is healthy (about 90 s: model load and warm-up); Operator works on the Mac meanwhile.
Never print the override or commit it.

Settings are `OPERATOR_*` environment variables.

Checks (no GPU/model download required): run `engine/test_environment.py`, `engine/test_usage.py`,
`engine/test_protocol.py`, `engine/test_transcripts.py` and `engine/test_security.py` with Python 3.12+ and the engine's
websockets/numpy/aiohttp dependencies. In the engine image (ffmpeg, soundfile and the pinned
Cohere processor, no GPU): `engine/test_wav_decode.py` (the direct WAV path against ffmpeg, bit
for bit), `engine/test_cohere_session.py` (chunk boundaries, kept chunks and what makes them
stale, encoder buckets) and `engine/test_stream_workahead.py` (pause passes past 30 s, the stop
with more samples or another language, two streams at once, obsolete passes, a stop during the
first live phrase, a stream that ends while a model call runs, the reported processing time) and
`engine/test_fusion.py` (the compile option's cache folder and its fallback). In `web`, run `composer check` (all PHP tests, Pint,
PHPStan and Vite+ checks), then `composer test:browser` (production frontend build and browser tests).

Security regressions: from `engine/`, run
`uv run --with aiohttp --with numpy --with websockets python test_security.py`.
These cover private sync and migration, transcript delivery retries, CPU token validation before
model state changes, and bounded upload decoding.

On a GPU, from `engine/` in a separate container: `test_cohere_cuda.py` (drafted decoding against
step decoding at every boundary, forced close calls, transcripts that fill the buffers, no state
between calls) and `test_gemma4_cuda.py` (one-pass rewrites against the passes from before, the
512-position sliding window, 128-token drafts, the sliced output layer, a soak without new graphs).

CUDA regressions are opt-in: from `engine/`, run
`HF_HOME=<cached-model-directory> OPERATOR_SERVER_GRAPHS=on python test_cuda.py`
with the engine's full dependencies on an NVIDIA GPU. The pinned Qwen config must already be
cached; missing CUDA or config fails the test. Run in a separate container with the source and
model cache mounted read-only, and writable, executable scratch space for Triton (a Docker
tmpfs needs `exec`). Do not mount the live service's data or change its files.
The test uses random weights in a reduced-width, four-layer Qwen model with the production
vocabulary, attention head dimensions and layer types, limiting its CUDA allocator to 12% of
GPU memory. It checks rejected requests leave caches intact, valid inference after rejection,
graph replay, speculative verification/rollback, prefix switching and the exact cache boundary.
It does not test the full 4B model's output quality. On an RTX PRO 4000 Blackwell, all five
checks passed on 2026-10-14 using the deployed image's dependencies; the live engine stayed healthy.

Prefix recency regression: `python engine/test_prefix_cache.py` with the image's dependencies
(no GPU or weights). It runs real Decider methods with CPU model doubles in both execution
branches, including invalid input, actual-use eviction order, re-registration, model isolation
and a held GPU-queue call followed by registration. `test_cuda.py` also checks actual-use
recency and exact repeated tokens in both graph and eager execution on the reduced model.
