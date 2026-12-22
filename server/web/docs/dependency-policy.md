# Dependency policy

Operator uses Composer (`server/web/composer.lock`) and Bun (`server/web/bun.lock`, `mac/bun.lock`).
Commit the lockfiles. Do not add npm, Yarn or pnpm lockfiles.

## Routine updates wait seven days

- Composer: the `laravel/vet` plugin skips releases younger than 7 days during resolution
  (`minimum-release-age` in `server/web/vet.json`).
- Bun: `bunfig.toml` in `server/web` and `mac` sets `install.minimumReleaseAge = 604800` (7 days).

Both settings apply only when a version is resolved. `composer install` and
`bun install --frozen-lockfile` (the Docker build) use the lockfiles as they are. `vet.json` holds
no trust baseline, so Vet prints a notice on install; you can ignore it.

Update only the packages you need (`composer update vendor/package --with-dependencies`,
`bun update package`). Review the lockfile diff and run `composer check`.

## Security fixes ship at once

A fix for a known CVE or GHSA advisory does not wait seven days.

1. Link the advisory in the pull request.
2. If the fixed release is younger than seven days, add only its exact package name to
   `minimum-release-age-exclude` in `vet.json`, or to `install.minimumReleaseAgeExcludes` in
   `bunfig.toml`.
3. Run `composer audit:dependencies` and `composer check`, and get a review.
4. Remove the exclusion when the release is seven days old.

Do not silence an advisory that has no fix. Record it in the pull request with the advisory link
and the reason the risk is acceptable.

## Audits

`composer audit:dependencies` runs `composer audit --locked`, then `bun audit`. The audits are
separate from `composer check`, so a new upstream advisory does not block unrelated work.
