#!/usr/bin/env bash
#
# release.sh — cross-compile, package, and publish a release.
#
#   make release                       # on GitHub Actions (.github/workflows/release.yml)
#   make release-local BUMP=patch      # the same script, from this machine
#
# Steps:
#   1. Preflight: version is well-formed, unused, and follows the last tag;
#      the working tree is clean and pushed (a tag must name code others can get);
#      the tests pass.
#   2. Cross-compile a static, reproducible binary per platform. -trimpath is
#      not cosmetic: without it the binary embeds the build machine's absolute
#      paths (/Users/<name>/...), which then ship to every downloader.
#   3. Package each as a .tar.gz, plus a SHA256SUMS file.
#   4. Upload everything to a draft GitHub release, then tag and publish it, so
#      nothing public is ever missing a file.
#   5. Point the Homebrew formula at it (scripts/bump-formula.sh).
# A run that stopped in 4 or 5 is finished by running it again.
#
# Env knobs: BUMP=patch|minor|major or VERSION=v1.2.3 · VERIFY=1 (stop after
#            packaging: nothing tagged or published) · DRAFT=1 · FORCE_VERSION=1 ·
#            TAP (tap checkout, default ~/Projects/active/homebrew-tap)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BINARY="${BINARY:?set BINARY (the Makefile and the release workflow do)}"
VERSION="${VERSION:-}"
BUMP="${BUMP:-}"
export TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"
# Space-separated os/arch pairs. macOS-only tools override this.
PLATFORMS="${PLATFORMS:-darwin/arm64 darwin/amd64 linux/amd64 linux/arm64}"
OUT="$ROOT/dist"

command -v gh >/dev/null || { echo "error: gh CLI required" >&2; exit 1; }

# 1. preflight ---------------------------------------------------------------
# VERSION is typed by hand, and a tag is the permanent record of what shipped.
# Check the two mistakes that record cannot recover from: reusing a version, and
# skipping one (a gap in the tags is indistinguishable from a release whose
# artifacts went missing).
git fetch --tags --quiet origin
LAST_TAG="$(git tag -l 'v*' --sort=-v:refname | head -1)"

release_state() { # tag -> published, draft, or nothing; fails if GitHub can't say
  gh release list --limit 100 --json tagName,isDraft \
    --jq ".[] | select(.tagName == \"$1\") | if .isDraft then \"draft\" else \"published\" end"
}

# The tag is pushed once the draft holds every file, so a last tag that isn't
# published, or that the formula doesn't point at, is a release to finish first.
if [[ -n "$LAST_TAG" && -z "${VERIFY:-}" ]] && [[ -z "$VERSION" || "$VERSION" == "$LAST_TAG" ]]; then
  state="$(release_state "$LAST_TAG")"
  formula_version="$(./scripts/bump-formula.sh --current)"
  if [[ -z "$state" ]]; then
    echo "error: tag $LAST_TAG has no GitHub release. Release it by hand from that tag (v* tags cannot be deleted)" >&2
    exit 1
  elif [[ "$state" == draft || "$formula_version" != "${LAST_TAG#v}" ]]; then
    echo "==> finishing $LAST_TAG (release: $state, formula: $formula_version)"
    [[ "$state" == published ]] || gh release edit "$LAST_TAG" --draft=false
    ./scripts/bump-formula.sh "$LAST_TAG"
    echo "✓ finished $LAST_TAG"
    exit 0
  fi
fi

# BUMP picks the next version after the last tag.
if [[ -z "$VERSION" ]]; then
  [[ "$BUMP" =~ ^(patch|minor|major)$ ]] \
    || { echo "error: set BUMP=patch|minor|major or VERSION=v1.2.3" >&2; exit 1; }
  IFS=. read -r lm ln lp <<< "${LAST_TAG:-v0.0.0}"; lm="${lm#v}"
  case "$BUMP" in
    patch) VERSION="v$lm.$ln.$((lp + 1))" ;;
    minor) VERSION="v$lm.$((ln + 1)).0" ;;
    major) VERSION="v$((lm + 1)).0.0" ;;
  esac
fi
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || { echo "error: VERSION must look like v1.2.3 (got '$VERSION')" >&2; exit 1; }

state="$(release_state "$VERSION")"
if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null || [[ "$state" == published ]]; then
  echo "error: $VERSION already exists — releases are immutable; cut the next version" >&2
  exit 1
fi

if [[ -n "$LAST_TAG" ]]; then
  IFS=. read -r lm ln lp <<< "${LAST_TAG#v}"
  EXPECTED=("v$lm.$ln.$((lp + 1))" "v$lm.$((ln + 1)).0" "v$((lm + 1)).0.0")
  if [[ ! " ${EXPECTED[*]} " =~ " $VERSION " && -z "${FORCE_VERSION:-}" ]]; then
    echo "error: $VERSION does not follow $LAST_TAG — expected one of: ${EXPECTED[*]}" >&2
    echo "       (FORCE_VERSION=1 to skip a version deliberately)" >&2
    exit 1
  fi
fi

[[ -z "$(git status --porcelain)" ]] \
  || { echo "error: working tree is dirty — commit or stash before releasing" >&2; exit 1; }
git fetch --quiet origin main
main="$(git rev-parse FETCH_HEAD)"
[[ "$(git rev-parse HEAD)" == "$main" ]] \
  || { echo "error: HEAD is not origin/main ($main) — a release is cut from the pushed tip of main" >&2; exit 1; }
echo "==> running the tests"
go vet ./...
go test ./...
echo "==> releasing $BINARY $VERSION (previous: ${LAST_TAG:-none})"

# 2. build -------------------------------------------------------------------
rm -rf "$OUT"; mkdir -p "$OUT"
LDFLAGS="-s -w -X main.version=${VERSION#v}"

for platform in $PLATFORMS; do
  GOOS="${platform%/*}"
  GOARCH="${platform#*/}"
  STAGE="$OUT/${BINARY}_${GOOS}_${GOARCH}"
  mkdir -p "$STAGE"

  echo "==> building $GOOS/$GOARCH"
  CGO_ENABLED=0 GOOS="$GOOS" GOARCH="$GOARCH" \
    go build -trimpath -ldflags "$LDFLAGS" -o "$STAGE/$BINARY" .

  # The binary must not carry the build machine's paths to every downloader.
  text="$(strings "$STAGE/$BINARY")"
  if grep -q '/Users/' <<<"$text"; then
    echo "error: $platform embeds absolute /Users/ paths — is -trimpath being applied?" >&2
    exit 1
  fi
done

# 3. package + checksums -----------------------------------------------------
for platform in $PLATFORMS; do
  target="${platform%/*}_${platform#*/}"
  STAGE="$OUT/${BINARY}_$target"
  cp README.md LICENSE "$STAGE/"
  tar -czf "$OUT/${BINARY}_${VERSION#v}_$target.tar.gz" -C "$STAGE" .
  rm -rf "$STAGE"
done
( cd "$OUT" && shasum -a 256 ./*.tar.gz | sed 's|\./||' > SHA256SUMS )
echo "==> artifacts"
( cd "$OUT" && ls -1 ./*.tar.gz | sed 's|\./|    |' )

# The formula installs one archive per platform and a published release can't
# gain files later, so only the full set is ever published.
[[ "$PLATFORMS" == "darwin/arm64 darwin/amd64 linux/amd64 linux/arm64" || -n "${VERIFY:-}" ]] \
  || { echo "error: PLATFORMS='$PLATFORMS' — a release publishes every platform the formula installs" >&2; exit 1; }

if [[ -n "${VERIFY:-}" ]]; then
  echo "✓ verified $BINARY $VERSION: built and packaged; nothing tagged or published"
  exit 0
fi

# 4. draft, tag, publish -------------------------------------------------------
# A draft with no tag is what a failed upload left behind.
[[ "$state" != draft ]] || gh release delete "$VERSION" --yes

echo "==> uploading $VERSION as a draft"
gh release create "$VERSION" "$OUT"/*.tar.gz "$OUT/SHA256SUMS" --draft \
  --target "$main" --title "$BINARY $VERSION" --generate-notes
if [[ -n "${DRAFT:-}" ]]; then
  echo "✓ $BINARY $VERSION is a draft. Publish it, then: ./scripts/bump-formula.sh $VERSION"
  exit 0
fi

echo "==> tagging and publishing $VERSION"
git tag -a "$VERSION" -m "$BINARY $VERSION"
git push --quiet origin "$VERSION"
gh release edit "$VERSION" --draft=false

# 5. formula -----------------------------------------------------------------
./scripts/bump-formula.sh "$VERSION"

echo "✓ released $BINARY $VERSION (formula bumped)"
