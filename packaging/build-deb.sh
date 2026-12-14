#!/bin/sh
# build-deb.sh — build the (architecture-independent) Debian package.
# Needs only dpkg-deb and gzip, so it runs in a plain debian:* image.
#
# Usage: packaging/build-deb.sh VERSION SUFFIX OUTDIR
#   VERSION  upstream version, e.g. 0.1.0
#   SUFFIX   distribution tag, e.g. deb12 (bookworm) or deb13 (trixie)
#   OUTDIR   where otel-shell_VERSION-1+SUFFIX_all.deb is written
#
# Env: MAINTAINER (default "otel-shell maintainers <noreply@users.noreply.github.com>"),
#      HOMEPAGE   (default empty)
set -eu

[ $# -eq 3 ] || { echo "usage: $0 VERSION SUFFIX OUTDIR" >&2; exit 64; }
version="$1"; suffix="$2"; outdir="$3"
maintainer="${MAINTAINER:-otel-shell maintainers <noreply@users.noreply.github.com>}"
homepage="${HOMEPAGE:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
debver="${version}-1+${suffix}"

stage="$(mktemp -d "${TMPDIR:-/tmp}/otel-deb.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
sh "$root/packaging/install.sh" "$stage" /usr

# man pages and the changelog are gzipped in Debian packages
gzip -9n "$stage/usr/share/man/man3/otel.sh.3"
cp "$root/CHANGELOG.md" "$stage/usr/share/doc/otel-shell/changelog"
gzip -9n "$stage/usr/share/doc/otel-shell/changelog"
rm -f "$stage/usr/share/doc/otel-shell/CHANGELOG.md"
if [ ! -f "$stage/usr/share/doc/otel-shell/LICENSE" ]; then
    printf 'No license file was shipped with this release.\n' > "$stage/usr/share/doc/otel-shell/copyright"
else
    mv "$stage/usr/share/doc/otel-shell/LICENSE" "$stage/usr/share/doc/otel-shell/copyright"
fi

size=$(du -sk "$stage/usr" | awk '{print $1}')
mkdir -p "$stage/DEBIAN"
{
    echo "Package: otel-shell"
    echo "Version: $debver"
    echo "Architecture: all"
    echo "Maintainer: $maintainer"
    echo "Installed-Size: $size"
    echo "Depends: bash, curl, awk"
    echo "Recommends: openssl"
    echo "Section: utils"
    echo "Priority: optional"
    [ -n "$homepage" ] && echo "Homepage: $homepage"
    echo "Description: OpenTelemetry logs, traces and metrics for shell scripts"
    echo " A single-file OpenTelemetry SDK for bash and zsh that sends logs, traces"
    echo " and metrics to any OTLP/HTTP endpoint using a JSON payload. Includes"
    echo " otel-wrap, which runs a command and ships its stdout and stderr as logs."
} > "$stage/DEBIAN/control"

mkdir -p "$outdir"
out="$outdir/otel-shell_${debver}_all.deb"
dpkg-deb --root-owner-group --build "$stage" "$out" >/dev/null
echo "$out"
