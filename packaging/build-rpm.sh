#!/bin/sh
# build-rpm.sh — build the noarch RPM. Needs rpmbuild (package: rpm-build).
#
# Usage: packaging/build-rpm.sh VERSION OUTDIR
#   writes OUTDIR/otel-shell-VERSION-1.noarch.rpm
#
# Env: PKG_LICENSE (default Apache-2.0), PKG_URL
set -eu

[ $# -eq 2 ] || { echo "usage: $0 VERSION OUTDIR" >&2; exit 64; }
version="$1"; outdir="$2"
root="$(cd "$(dirname "$0")/.." && pwd)"

top="$(mktemp -d "${TMPDIR:-/tmp}/otel-rpm.XXXXXX")"
trap 'rm -rf "$top"' EXIT
mkdir -p "$top/SPECS" "$top/BUILD" "$top/RPMS" "$top/SRPMS" "$top/BUILDROOT"

# add a changelog entry (rpm wants "Day Mon DD YYYY" in English)
spec="$top/SPECS/otel-shell.spec"
cp "$root/packaging/rpm/otel-shell.spec" "$spec"
printf '* %s otel-shell maintainers - %s-1\n- Release %s, see CHANGELOG.md\n' \
    "$(LC_ALL=C date -u '+%a %b %d %Y')" "$version" "$version" >> "$spec"

rpmbuild -bb "$spec" \
    --define "_topdir $top" \
    --define "dist %{nil}" \
    --define "pkg_version $version" \
    --define "srcroot $root" \
    --define "pkg_license ${PKG_LICENSE:-Apache-2.0}" \
    --define "pkg_url ${PKG_URL:-https://github.com}" >&2

mkdir -p "$outdir"
cp "$top"/RPMS/noarch/otel-shell-"$version"-1.noarch.rpm "$outdir/"
echo "$outdir/otel-shell-$version-1.noarch.rpm"
