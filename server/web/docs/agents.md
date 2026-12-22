# Operator monorepo: guide for coding agents

Operator is a dictation product: a Mac app that dictates on device, and the Operator server, which runs
the same speech models on an NVIDIA GPU for Operator and other dictation apps. Direct user requests
take precedence over repository guidance.

| Folder              | What                                                                                                                                                                                                                                                                                                                               | Guide                                                                                                                                                                          |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `mac/`              | Operator: SwiftUI/AppKit app, Swift helpers and MLX Swift speech worker; retained Tauri shell                                                                                                                                                                                                                                      | `mac/AGENTS.md` (build, ship, speech stack, every product decision)                                                                                                            |
| `server/`           | The Operator server: `engine/` (Python, CUDA: Cohere, Whisper, Qwen; WebSocket protocol for Operator, OpenAI-compatible API for other apps), `web/` (the web UI: Laravel 13 from `nckrtl/launch-starter-kit`, Inertia + React; manages clients through the engine's admin API and private transcript history) and the Docker files | `server/README.md` (setup, protocol), `server/web/AGENTS.md` (commands, conventions, web features), `mac/AGENTS.md` "Operator server" (how Operator uses it, deployment)      |
| `ios/`              | Operator for iPhone (prototype): notes app and keyboard, dictating through the Operator server (SwiftUI, XcodeGen; builds in the build VM)                                                                                                                                                                                         | `ios/AGENTS.md`                                                                                                                                                                |
| `shared/` (planned) | Swift code the Mac and iOS apps share (server client, protocol, text and decision logic)                                                                                                                                                                                                                                           |                                                                                                                                                                                |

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
- Shipping the Mac app: build and test in a macOS build VM; `mac/scripts/install.sh` installs the
  tested, signed app on your everyday Mac. See `mac/AGENTS.md` "Shipping". Deploying the server:
  see `mac/AGENTS.md` "Operator server".

## Branding

`branding/operator.svg` is the shared Operator mark supplied by the maintainer.
Run `bash scripts/generate-branding.sh` to regenerate the server logo and favicons,
the white Operator Mac app icon, and iOS app and recording marks.
Keep the five symmetric bars and their proportions; UI marks use the current text color.
