# Operator monorepo: guide for coding agents

Operator is a dictation product: a Mac app that dictates on device, and the Operator server, which runs
the same speech models on an NVIDIA GPU for Operator and other dictation apps. Direct user requests
take precedence over repository guidance.

| Folder | What | Guide |
| --- | --- | --- |
| `mac/` | Operator: SwiftUI/AppKit app, Swift helpers and MLX Swift speech worker; retained Tauri shell | `mac/AGENTS.md` (build, ship, speech stack, every product decision) |
| `server/` | The Operator server: `engine/` (Python, CUDA: Cohere, Whisper, Qwen; WebSocket protocol for Operator, OpenAI-compatible API for other apps), `web/` (the web UI: Laravel 13 from `nckrtl/launch-starter-kit`, Inertia + React; manages clients through the engine's admin API and private transcript history) and the Docker files | `server/README.md` (setup, protocol), `server/web/AGENTS.md` (commands, conventions, web features), `mac/AGENTS.md` "Operator server" (how Operator uses it, deployment) |
| `ios/` | Operator for iPhone (prototype): notes app and keyboard, dictating through the Operator server (SwiftUI, XcodeGen; builds in the macOS build VM) | `ios/AGENTS.md` |
| `shared/` (planned) | Swift code the Mac and iOS apps share (server client, protocol, text and decision logic) | |

Rules:
- Work inside a part's folder (`cd mac` for the Mac app: `bun run …`, `scripts/…`). Paths in a
  part's guide are relative to that part, except where they start with `../`.
- The protocol between the apps and the server is versioned (`ServerClient.protocolVersion`,
  `server/engine/operator_server/server.py` `PROTOCOL`). Change both sides in one commit.
- `server/web/` has no git hook setup: the kit's `prepare: vp config` would point the whole
  repository's hooks at the web app. Run its checks with `composer --working-dir=server/web check`
  before you hand off web work. Its tests use in-memory SQLite and no engine credentials.
- Dependencies: routine Composer and Bun releases wait seven days; security fixes ship at once.
  See `server/web/docs/dependency-policy.md`. Audits: `composer --working-dir=server/web audit:dependencies`.
- MCP: `.mcp.json` and `.codex/config.toml` start Laravel Boost for `server/web`
  (`server/web/docs/agents.md`).
- Shipping the Mac app: build and test in a macOS build VM (no VM snapshots or resets).
  `mac/scripts/install.sh` installs the VM-built signed app on your everyday Mac; see
  `mac/AGENTS.md` "Shipping". Deploying the server: see "Operator server" there.

## Build in a macOS VM

Build, run and test the Mac and iPhone apps in a macOS build VM, not on the Mac you use day to day.
Set `OPERATOR_BUILD_VM` to the VM's LocalHostName; the VM scripts refuse to run elsewhere.
Several agents may build in the VM at the same time:

- Work in your own checkout or worktree.
- Build from the command line, with output in a git-ignored folder of your
  checkout. Do not open Xcode.app.
- Create your own simulator (`xcrun simctl create "operator-<task>" "iPhone 18 Pro"`),
  pass its UDID to every build, test and screenshot, and delete it when done.
- Never kill or shut down Xcode, simulators, Metro or apps you did not start.
- Before a GUI step, run `mkdir /tmp/vm-gui.lock` in the VM (retry every 20 s)
  and `rmdir /tmp/vm-gui.lock` right after.

## Names

Everything is named Operator: bundle IDs (`com.nckrtl.operator`, `com.nckrtl.operator.ios`), data
folder, Keychain service, Local API (`X-Operator-Token`), storage keys (`operator.*`) and the server
deployment (`operator-server`). Never add or keep an older product name.
The Mac identities live in `mac/app/Core/Sources/OperatorCore/ProductIdentity.swift`.
The explicit CodingKeys in `StatusSnapshot.swift` retain the `/status` fields.


## Branding

`branding/operator.svg` is the shared Operator mark supplied by the maintainer.
Run `bash scripts/generate-branding.sh` to regenerate the server logo and favicons,
the white Operator Mac app icon, and iOS app and recording marks.
Keep the five symmetric bars and their proportions; UI marks use the current text color.

## DesignKit

The Mac app (and the iPhone app) use DesignKit, a SwiftUI design-system package that lives in its
own repository. Today that is the private `nckrtl/design-kit`; it is being open-sourced as
`hardimpactdev/design-kit`. Clone it next to this repository (`../design-kit`), or set
`OPERATOR_DESIGNKIT_PATH`. When the public repository exists, change these references:

- `mac/scripts/notices.py` (`DESIGN_KIT` source URL and license, then regenerate
  `mac/app/Resources/third-party-notices.txt` and `mac/public/third-party-notices.txt`);
- `mac/AGENTS.md` and `mac/README.md` "Shipping" (the clone instruction);
- `mac/scripts/designkit-path.sh`, `mac/scripts/run-native.sh`, `mac/scripts/release.sh` and
  `scripts/generate-branding.sh` (the default path, if you move the checkout);
- `mac/app/project.yml` and `ios/project.yml` (local package path `../../design-kit/DesignKit`),
  then regenerate the Xcode projects with XcodeGen. A remote package
  (`url: https://github.com/hardimpactdev/design-kit`) can replace the local path.
