#!/usr/bin/env bash
#
# gh-release.sh — `make release`: run the release workflow on GitHub and follow it.
#
#   make release                    # next patch after the last tag
#   make release BUMP=minor         # or major
#   make release VERSION=v1.2.3     # exactly this version
#   make release-verify             # build and package; nothing published
#
# The workflow (.github/workflows/release.yml) releases origin/main, so this
# refuses while the checkout has commits that are not pushed.
set -euo pipefail
CDPATH=
cd "$(dirname "${BASH_SOURCE[0]}")/.."

BUMP="${BUMP:-patch}"
VERSION="${VERSION:-}"
VERIFY="${VERIFY:-}"
REPO="$(git remote get-url origin | sed -E 's#.*github\.com[:/]##; s#\.git$##')"

# On a Mac signed in to several GitHub accounts, act as the repo's owner.
export GH_TOKEN="${GH_TOKEN:-$(gh auth token --user "${REPO%%/*}" 2>/dev/null || gh auth token)}"

git fetch --quiet origin main
if [[ -n "$(git rev-list origin/main..HEAD)" ]]; then
  echo "error: unpushed commits on $(git branch --show-current): the release builds origin/main, push first" >&2
  exit 1
fi

ARGS=(-f bump="$BUMP" -f version="$VERSION" -f verify="$([[ -n "$VERIFY" ]] && echo true || echo false)")
since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
gh workflow run release -R "$REPO" --ref main "${ARGS[@]}"

run=""
for _ in $(seq 30); do
  run="$(gh run list -R "$REPO" -w release -e workflow_dispatch -L 5 --json databaseId,createdAt \
    --jq "[.[] | select(.createdAt >= \"$since\")][-1].databaseId // empty")"
  [[ -n "$run" ]] && break
  sleep 2
done
[[ -n "$run" ]] || { echo "error: the run did not show up; see gh run list -R $REPO -w release" >&2; exit 1; }

echo "==> https://github.com/$REPO/actions/runs/$run"
status=0
gh run watch "$run" -R "$REPO" --exit-status --interval 15 >/dev/null || status=$?
gh run view "$run" -R "$REPO" --log 2>/dev/null \
  | awk -F'\t' '$2 == "Release" { sub(/^[^ ]+ /, "", $3); if ($3 ~ /^(==>|✓|error:|WARNING)/) print $3 }' || true
if [[ "$status" -ne 0 ]]; then
  echo "error: release run failed: gh run view $run -R $REPO --log-failed" >&2
  exit "$status"
fi
git fetch --quiet --tags origin
