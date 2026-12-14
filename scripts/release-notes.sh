#!/bin/sh
# release-notes.sh — print the CHANGELOG.md section for one version (without its heading).
#
# Usage: scripts/release-notes.sh <version> [changelog-file]
#   <version>  X.Y.Z, or "Unreleased"
# Exits 1 if the section is missing or empty.
set -eu

[ $# -ge 1 ] || { echo "usage: $0 <version> [changelog-file]" >&2; exit 64; }
version="$1"
file="${2:-$(dirname "$0")/../CHANGELOG.md}"

notes=$(awk -v v="$version" '
    /^## \[/ {
        if (on) exit
        h = $0
        sub(/^## \[/, "", h); sub(/\].*$/, "", h)
        on = (h == v)
        next
    }
    on { print }
' "$file")

# strip leading and trailing blank lines
notes=$(printf '%s\n' "$notes" | awk 'NF { p = 1 } p { buf[++n] = $0 } END { while (n && buf[n] == "") n--; for (i = 1; i <= n; i++) print buf[i] }')

if [ -z "$notes" ]; then
    echo "release-notes: no entries for [$version] in $file" >&2
    exit 1
fi
printf '%s\n' "$notes"
