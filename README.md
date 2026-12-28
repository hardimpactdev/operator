# Operator

Dictation for the Mac, with an optional server for an NVIDIA GPU.

- [`mac/`](mac/README.md): the Mac app, Operator.
- [`server/`](server/README.md): the Operator server (speech models on a GPU, for Operator and for
  other dictation apps through an OpenAI-compatible API).

Mac builds and tests run in a macOS build VM. Tested, signed builds go to your everyday Mac
through the [host installer](mac/AGENTS.md#shipping).

CI runs only the suites a change affects ([`scripts/ci/affected.py`](scripts/ci/affected.py)), and the
merge queue reuses a pull request's results only for identical inputs
([`scripts/ci/plan.py`](scripts/ci/plan.py)). Every push to main runs all suites. Before you hand off a
branch, run `scripts/task-check.sh` on Linux or macOS: a fast check of what your commits affect.
When the repository variable `ORBIT_STUDIO_CI_ENABLED` is `true`, trusted Mac and iOS suites run on the
self-hosted `orbit-studio` Mac; all other runs stay on GitHub-hosted runners.

The source code is licensed under the [MIT License](LICENSE). Product names, logos and app icons
are not: they remain all rights reserved (see [NOTICE](NOTICE)). Third-party components keep their
own licenses (see [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES), `mac/public/third-party-notices.txt` and
`mac/docs/license-decision.md`).

Building your own copy of the Apple apps? Set your own Apple Team ID (`DEVELOPMENT_TEAM` in the `project.yml` files) and bundle prefix (in place of `com.nckrtl`).

Agents and developers: start with [AGENTS.md](AGENTS.md).
