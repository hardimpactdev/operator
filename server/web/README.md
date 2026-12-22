# Operator server web UI

The Operator server's web UI: Laravel 13, Inertia v3 with React 19, Tailwind CSS v4 and VitePlus,
from `nckrtl/launch-starter-kit`. It manages devices, clients and transcripts through the engine's
admin API. The Docker image in `..` builds and serves it; `../README.md` covers that setup.

## Development setup

```bash
cp .env.example .env    # set the OPERATOR_ENGINE_* keys to reach an engine (../README.md "Web UI")
composer install
bun install
php artisan key:generate
touch database/database.sqlite
php artisan migrate
bun run build
```

Serve it with Orbit, or with `composer dev` (server, queue, logs and Vite) where nothing else
serves it.

## Commands

```bash
composer check                # Pint test, PHPStan, vp check, full Pest suite
composer fix                  # Rector, Pint, vp check --fix
composer test:browser         # build, then Pest browser tests (bunx playwright install chromium once)
composer audit:dependencies   # Composer and Bun advisory audits
```

Dependency updates follow the [dependency policy](docs/dependency-policy.md). Agent instructions
live in `AGENTS.md` (`CLAUDE.md` links to it).
