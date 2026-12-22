# Operator platform: architecture

The platform is the web side of the Operator server (`server/web`): accounts and teams, the apps
and devices that dictate, and the GPU workers that run the speech models. The Mac app and the iOS
app also work alone with local models.

## Concepts

- **Team**: owns everything below. Every user has a personal team and may join others (roles:
  owner, admin, member). Ported from Laravel's official React starter kit (team support since
  2026-03), which shares our stack.
- **Device**: an app on a device where a user is signed in (Operator on a Mac, Operator on an iPhone).
  Add device opens a modal with a device name field and generates a single-use QR code
  for the current user and team,
  valid for 10 minutes. iPhone Camera opens a web handoff, then `operator://pair` asks the user
  to confirm the server before redeeming the code at `/api/devices/pair`. The code is encrypted
  in storage and carried in the handoff URL fragment. The app receives a normal device token.
  Devices also sign in through the device-code flow: Operator opens the browser, the user logs in, and the
  platform gives that device its own token, tied to the user and the device (name, platform, last
  used). Headless tools use the device-code flow (a short code confirmed in the browser). There
  are no API keys for the platform itself. At most ten devices per user; an eleventh sign-in asks to sign one out first. A device
  unused for 90 days is signed out. Signing out, or revoking a device in the web UI, stops its
  token at once. Users see and manage their own devices; owners and admins can see a member's
  devices (name, platform, last used, no usage or content) and sign them out, for support.
  Removing a member signs out all of that member's devices for the team.
  Signed-out devices are soft-deleted: gone from the devices list and the limit, kept for usage.
  Each device sends a stable device id (Mac: a salted hash of the hardware UUID; iPhone: a random
  id kept in the Keychain, `identifierForVendor` as fallback; no fingerprinting, which App Store
  privacy rules forbid). Signing in again with the same user and device id restores the record,
  with its history, under a new token. The id only links records; access always comes from
  signing in.
- **Usage**: minutes and dictations per device and per user. The breakdown per device includes
  signed-out devices, marked as such.
- **Dictation**: first audio to final text. One at a time per user, across all their devices and
  teams; a second one waits (the apps show waiting). All devices may stay connected meanwhile.
- **Worker**: one engine on one GPU. **Node**: a machine running workers (one container starts
  one engine per GPU it is given). Workers belong to the platform operator, not to teams.
- **Dictionary**: a user's words, stored on each device (the Mac app; on iPhone in the App Group
  the Operator app shares with the keyboard, so it works offline) and synced through the platform.
  A word applies to all apps or to chosen apps; both kinds sync between the Mac and iPhone.
  Devices report each app they see (bundle id and display name); the platform links a Mac app and
  an iPhone app with the same name (normalised: case, "for iPhone", "Microsoft " and the like)
  plus a short list of known exceptions, so a word for Slack on the Mac also applies in Slack on
  the iPhone. Where no counterpart is known yet, the word waits until that app turns up. At dictation time the device picks
  the all-apps words plus those for the current app (the Mac knows it; the keyboard reads its
  host app, `HostAppResolver`; unknown app: all-apps words only) and, as today, sends the server
  only the few candidate words of each decision. Picking words per app makes the keyboard better,
  which App Store guideline 4.4.1 allows.
- **Entries** (later, the history): what a user dictated or typed, per team; the source for search
  and MCP. Not built yet.

## Request flow

```
Operator (Mac, iOS) ──wss──▶ gateway ──▶ worker (GPU 1)
                                  │   └──▶ worker (GPU 2)  … on any node
                     platform (Laravel): teams, devices, tokens, usage, UI
```

- Apps only know the gateway's address. The gateway authenticates the device token, applies the
  team's limits, picks a worker and relays the existing protocol (audio frames, `transcribe`,
  `detect`, `decide`) unchanged. Operator needs no change beyond the address.
- **Affinity**: a device's connection stays on one worker (its audio sessions and Dictionary prompt
  cache live there). New connections go to the online worker with the shortest queue.
- **One active dictation per user** (see Dictation): the gateway queues a user's second dictation
  until the first is done.
- **Failover**: when a worker goes, the gateway closes its connections; apps fall back to local
  models and reconnect, landing on another worker. When none is left, apps use local models.
- **Workers dial out**: a worker opens a WebSocket to the gateway with a worker token, registers
  (GPU, memory, loaded models, version) and reports load every few seconds. No inbound ports on
  GPU machines; nodes can sit anywhere.

The gateway is the engine's Python code in a gateway mode (asyncio, the protocol already lives
there); the hot path stays out of PHP. It checks tokens against the platform (cached briefly,
revocation pushed) and reports usage back. Laravel serves the UI and an internal API.
