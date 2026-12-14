#!/bin/sh
# prepare-release.sh — turn the Unreleased changelog entries into a release.
#
# Usage: scripts/prepare-release.sh X.Y.Z [YYYY-MM-DD]
#
# - sets the version in otel.sh (header comment and _OTEL_VERSION) and the README status line
# - renames "## [Unreleased]" to "## [X.Y.Z] - date" and opens a fresh empty Unreleased section
# - refuses to run if Unreleased has no entries, or if X.Y.Z is already in the changelog
#
# Run it on a release/X.Y.Z branch, review `git diff`, commit, and open a PR into main.
set -eu

[ $# -ge 1 ] || { echo "usage: $0 X.Y.Z [YYYY-MM-DD]" >&2; exit 64; }
version="$1"
date="${2:-$(date -u +%Y-%m-%d)}"
case "$version" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) echo "prepare-release: '$version' is not X.Y.Z" >&2; exit 64 ;;
esac
case "$version" in *[!0-9.]*) echo "prepare-release: '$version' is not X.Y.Z" >&2; exit 64 ;; esac

root="$(cd "$(dirname "$0")/.." && pwd)"
changelog="$root/CHANGELOG.md"

"$root/scripts/release-notes.sh" Unreleased "$changelog" >/dev/null \
    || { echo "prepare-release: nothing under [Unreleased] to release" >&2; exit 1; }
if grep -q "^## \[$version\]" "$changelog"; then
    echo "prepare-release: $version is already in CHANGELOG.md" >&2; exit 1
fi

tmp="$(mktemp "${TMPDIR:-/tmp}/prepare-release.XXXXXX")"
awk -v v="$version" -v d="$date" '
    /^## \[Unreleased\]/ { print; print ""; print "## [" v "] - " d; next }
    { print }
' "$changelog" > "$tmp"
cat "$tmp" > "$changelog"
rm -f "$tmp"

# version in the library: _OTEL_VERSION="x" and "otel.sh — OpenTelemetry Shell SDK vx"
tmp="$(mktemp "${TMPDIR:-/tmp}/prepare-release.XXXXXX")"
sed -e "s/^_OTEL_VERSION=\".*\"/_OTEL_VERSION=\"$version\"/" \
    -e "s/\(OpenTelemetry Shell SDK v\)[0-9][0-9.]*/\1$version/" \
    "$root/otel.sh" > "$tmp"
cat "$tmp" > "$root/otel.sh"
rm -f "$tmp"

tmp="$(mktemp "${TMPDIR:-/tmp}/prepare-release.XXXXXX")"
sed -e "s/^> Status: v[0-9][0-9.]*\./> Status: v$version./" "$root/README.md" > "$tmp"
cat "$tmp" > "$root/README.md"
rm -f "$tmp"

echo "Prepared release $version ($date). Review the diff, commit, and open a PR into main."
