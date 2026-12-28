# Operator server web UI: agent notes

Laravel 13 (PHP 8.5+), Inertia v3 with React 19, Tailwind CSS v4, shadcn on Base UI and VitePlus,
from `nckrtl/launch-starter-kit`. The UI reaches the engine (`../engine`) only through its admin
API (`config/operator.php`, `app/Services/Engine`). `../README.md` covers setup, the protocol and the
Docker image. `docs/agents.md` covers MCP, the frontend and the file map.

## Commands

Run them in `server/web`, or from the repository root with `composer --working-dir=server/web <script>`.

| Intent                      | Command                                                                          |
| --------------------------- | -------------------------------------------------------------------------------- |
| Full gate before hand-off   | `composer check` (Pint test, PHPStan level 9, `vp check`, Vitest, full Pest)     |
| Fix formatting and upgrades | `composer fix` (Rector, Pint, `vp check --fix`)                                  |
| Unit and Feature tests      | `composer test` (Pest `--tia`), or `composer test:full`                          |
| Browser tests               | `composer test:browser` (builds first; once: `bunx playwright install chromium`) |
| Dependency audits           | `composer audit:dependencies`                                                    |

- Tests run on in-memory SQLite without engine credentials, ignore a cached config and block
  unfaked HTTP (`phpunit.xml`, `tests/TestCase.php`). Fake the engine with `Http::fake()` and
  `tests/Feature/EngineFakes.php`.
- Feature tests disable Vite (`tests/Pest.php`). SSR is off (`vite.config.ts`).
- There are no git hooks here (see the root `AGENTS.md`). Do not set `hook.*` git config keys.
- Dependency changes follow `docs/dependency-policy.md`.

## Frontend conventions

Inertia owns page data, navigation, forms, validation, polling and history. Add no dependency just
to follow an example. Use Wayfinder `@/actions/` URLs, Base UI (no `@radix-ui/*`) and the tokens in
`resources/css/theme.css`. Use the Boost `search-docs` tool before you rely on an unfamiliar Laravel
ecosystem API.

## Completion gates

- Backend or domain changes need focused Pest tests. Inertia responses need assertions on the
  component and props. User-visible workflows need a Pest Browser test in `tests/Browser/`.
- UI changes also need a manual check in a real browser, including the console.
- Report the exact tests and browser checks that passed. If you skip browser checks, say why the
  change has no UI surface.

## Sign-in (Keyring)

`keyring/keyring` and `@keyringjs/keyring` own sign-in, registration, resets, email changes, sign-in
methods, sessions and trusted browsers. Pin both to the same exact version. `app/Providers/KeyringServiceProvider.php`
and `config/keyring.php` hold the policy, `app/Actions/Keyring` this app's part (invitations, personal
teams).

- `email` and `password` only change through Keyring. Trusted admin code uses
  `Keyring::withoutProtection()` with a reason (`app:user`).
- `User::devices()` is Keyring's: trusted browsers. The Operator apps are `User::pairedDevices()`.
- Only `TeamInvitation::emailedUrl()` proves the invited mailbox. Never show it, or its proof, to the team:
  with it a new account is verified and joins at once.
- Put `keyring.fresh:15m` on sensitive changes and `keyring.owner:15m` on routes that only end access.
  Send them from React with `useConfirmedAction()`: it opens the confirmation dialog on a 423 and
  sends the request once more.
- Settings → Profile and Security do not poll: Keyring keeps their progress in the session.
- Never add `unsafe-eval` to the CSP presets.
- The `two_factor_*` columns and the `passkeys` table are the old release's data. Only the container's one-time import
  reads them (`../docker/import-sign-in-methods.sh`, `../README.md` "Sign-in import"); a later migration drops them.

Checks: `tests/Feature/Auth`, `tests/Feature/Settings`, `tests/Feature/ContainerStartTest.php`,
`tests/Browser/SecurityTest.php` and `composer test:js`. In a browser test, act for another device
with a request from the page (`postFromDevice()`): one the test makes itself signs the page out.

## Transcripts

Overview shows the current team's summary plus personal counts of signed-in devices and
transcripts across teams in one divided statistics panel. It lists the latest 10 transcripts
(recorded time, then ID) and up to 10 signed-in devices (last used, then ID). All activity is owner-scoped and returned
as safe summaries with no-store/no-referrer headers. Checks: `tests/Feature/DashboardTest.php`
and `tests/Browser/DashboardTest.php`.

The Server page lists the current user's signed-in devices (safe summaries, team and usage),
including when the engine is offline. Add device uses the Devices pairing dialog; View all
opens Devices. Legacy tokens are managed separately. Checks: `tests/Feature/ServerTest.php`
and `tests/Browser/ServerTest.php`.

The Server page's Today card comes from the engine's daily server totals in `clients.json`,
including signed-in devices and legacy tokens. Audio counts newly received samples once;
requests count non-ping model requests (not recordings). Totals persist across restarts and
client deletion. The 2026-10-07 migration preserves legacy totals; earlier device traffic was
not recorded in daily server totals. Regression checks: `../engine/test_usage.py` and
`../engine/test_protocol.py`. The engine's day uses the server timezone (UTC in the Docker image).

Signed-in users have a private `/transcripts` overview (25 per page, newest first) and detail page.
All recordings use the name Transcript, including saved iPhone text; there is no notes filter.
Device and application, creation time (UTC), audio length, transcription time, language and word
count come from `Transcript`. Missing statistics are shown as Not recorded. History remains after
sign-out. `POST /api/devices/transcripts` accepts a signed-in device token; `/internal/transcripts`
accepts the engine admin token. Both derive the owner from the device and upsert by device/source ID.
The engine queues completed iPhone uploads/streams and saved text in a durable SQLite outbox and
imports existing saved text attributed to `device-<id>`. Legacy client-token text has no user owner
and is not imported. Cancelled/empty streams and intermediate model output are not stored.
Checks: `tests/Feature/TranscriptsTest.php`, `tests/Browser/TranscriptsTest.php`, and
`../engine/test_transcripts.py`. The app needs PHP 8.5. The Homebrew PHP 8.5 runner
has crashed with SIGBUS on a Mac; run Pest and PHPStan on Linux there. Production PHP 8.5 on Linux builds normally.

Team deletion signs out each active team device before deleting memberships and the team. It
clears stored tokens and asks the engine to evict cached credentials and disconnect sockets.
The device approval page and its approve/deny endpoints share a 20-per-minute throttle.
Regression checks: `tests/Feature/Teams/TeamsTest.php`, `tests/Feature/Devices/DevicesTest.php`.
Invitation actions return to Team settings explicitly because dashboard navigation suppresses
referrer headers; `back()` can otherwise return to the last full-page visit.
