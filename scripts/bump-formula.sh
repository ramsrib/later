#!/usr/bin/env bash
#
# bump-formula.sh — point the Homebrew formula at a published release.
#
#   scripts/bump-formula.sh v0.1.0     # set version + sha256s, commit, push the tap
#   scripts/bump-formula.sh --current  # print the version the pushed formula points at
#
# Each sha256 is of the archive GitHub serves, the file brew downloads and
# verifies, not of a local copy. scripts/release.sh runs this as its last step;
# run it by hand to finish a release that stopped short.
# TAP: the ramsrib/homebrew-tap checkout (default ~/Projects/active/homebrew-tap).
set -euo pipefail

NAME="later"
REPO="ramsrib/later"
TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"
FILE="$TAP/Formula/$NAME.rb"
[[ -f "$FILE" ]] || { echo "error: no formula at $FILE (set TAP to the homebrew-tap checkout)" >&2; exit 1; }

current() { sed -nE 's/^  version "(.*)"$/\1/p'; }
if [[ "${1:-}" == --current ]]; then
  git -C "$TAP" fetch --quiet
  git -C "$TAP" show "@{upstream}:Formula/$NAME.rb" | current
  exit 0
fi

VERSION="${1:?usage: bump-formula.sh vX.Y.Z | --current}"
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || { echo "error: version must look like v1.2.3 (got '$VERSION')" >&2; exit 1; }
V="${VERSION#v}"

[[ -z "$(git -C "$TAP" status --porcelain)" ]] \
  || { echo "error: $TAP has uncommitted changes" >&2; exit 1; }
git -C "$TAP" pull --quiet --ff-only
if [[ "$(current < "$FILE")" == "$V" ]]; then
  git -C "$TAP" push --quiet   # a bump committed by a run whose push failed
  echo "==> formula $NAME already at $V"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
gh release download "$VERSION" -R "$REPO" -p '*.tar.gz' -D "$work"

# Each sha256 line belongs to the url line above it.
new="$work/$NAME.rb"
target="" shas=0
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ ^\ \ version\ \" ]]; then
    line="  version \"$V\""
  elif [[ "$line" =~ _((darwin|linux)_(arm64|amd64))\.tar\.gz\"$ ]]; then
    target="${BASH_REMATCH[1]}"
  elif [[ "$line" =~ ^(\ *)sha256\ \" ]]; then
    indent="${BASH_REMATCH[1]}"
    archive="$work/${NAME}_${V}_$target.tar.gz"
    [[ -n "$target" && -s "$archive" ]] \
      || { echo "error: $VERSION has no archive for '$target'" >&2; exit 1; }
    line="${indent}sha256 \"$(shasum -a 256 "$archive" | cut -d' ' -f1)\""
    target="" shas=$((shas + 1))
  fi
  printf '%s\n' "$line"
done < "$FILE" > "$new"
[[ "$shas" -eq 4 ]] || { echo "error: expected 4 sha256 lines in $FILE, set $shas" >&2; exit 1; }

# Not `brew style`: it installs dozens of gems for one check.
ruby -c "$new" >/dev/null
cat "$new" > "$FILE"
git -C "$TAP" commit --quiet -m "$NAME $V" -- "Formula/$NAME.rb"
git -C "$TAP" push --quiet
echo "==> formula $NAME → $V, pushed"
