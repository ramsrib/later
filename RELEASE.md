# Releasing later

Releases are static binaries for macOS and Linux, published to
[GitHub Releases](https://github.com/ramsrib/later/releases) as `.tar.gz`
archives with a `SHA256SUMS` file, and installed via
[Homebrew](https://github.com/ramsrib/homebrew-tap).

```sh
make release                  # next patch after the last tag, released and the formula bumped
make release BUMP=minor       # or major
make release VERSION=v1.2.3   # exactly this version
make release-verify           # build and package the next version; publish nothing
```

That one command runs the release on GitHub Actions and follows it to the end. It
releases `origin/main`, so it refuses while you have commits that are not pushed.
Without a checkout, `gh workflow run release -R ramsrib/later` does the same
(`-f bump=minor`, `-f version=v1.2.3`, `-f verify=true`).

## What a release does

`.github/workflows/release.yml` runs `scripts/release.sh` on a GitHub-hosted
Linux runner:

1. **Preflight.** The version is unused and follows the last tag
   (`FORCE_VERSION=1` skips one deliberately, from `make release-local`); the
   tree is clean and pushed, because a tag must name code others can fetch; the
   tests pass.
2. **Build.** `CGO_ENABLED=0` binaries for each target in `PLATFORMS`, with
   `-trimpath`: without it a binary embeds the build machine's absolute paths.
   The script fails if any `/Users/` path survives.
3. **Package.** One `.tar.gz` per platform (binary, README, LICENSE) and
   `SHA256SUMS`. `make release-verify` stops here and keeps them as a run
   artifact for 14 days.
4. **Publish.** Uploads everything to a draft release, then pushes the tag and
   publishes it, so nothing public is ever missing a file.
5. **Formula.** `scripts/bump-formula.sh` sets `Formula/later.rb` in the tap to
   the new version and the sha256 of each archive as GitHub serves it, and pushes.

**A run that fails partway** is finished by running `make release` again. Before
the tag exists it starts over; after that it publishes the draft or bumps the
formula, whichever is missing. Releases are immutable once published, and `v*`
tags can't be moved or deleted (a tag ruleset): to fix a bad release, cut the
next patch version.

The binaries are not code signed. Homebrew installs them without the quarantine
flag that makes macOS check a download, and later needs no macOS privacy grant (the
reason a tool would need a stable signature). Go signs Apple Silicon binaries
ad hoc, which is all macOS requires to run them.

## Secrets

One: `TAP_DEPLOY_KEY`, the private half of the write deploy key
"later-release formula bump (CI)" on `ramsrib/homebrew-tap`. It lives in the
`release` environment, which only `main` may deploy to, so a workflow on another
branch can't read it. The workflow refuses to run until it is set.

## Releasing from your machine

`make release-local` (same `BUMP` / `VERSION`) runs the same script here. It
needs Go, `gh` signed in with push access, and a clean checkout of
`ramsrib/homebrew-tap` at `~/Projects/active/homebrew-tap` (or `TAP=`).
`DRAFT=1` creates a draft and leaves the formula alone.

## Versioning

Semantic versioning, `v`-prefixed. The version is compiled in via
`-X main.version=`, so `later --version` reports exactly what shipped.
