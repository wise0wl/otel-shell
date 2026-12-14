#!/bin/sh
# install.sh — install otel-shell into a directory tree. Used by the deb and rpm builds,
# and usable directly:  sh packaging/install.sh / /usr/local   (as root)
#
# Usage: packaging/install.sh DESTDIR [PREFIX]    (PREFIX defaults to /usr)
#
# Layout:
#   PREFIX/share/otel-shell/otel.sh          the library (source this)
#   PREFIX/bin/otel-wrap                     command wrapper (examples/otel-wrap.sh)
#   PREFIX/share/man/man3/otel.sh.3          man page (not compressed; packagers do that)
#   PREFIX/share/doc/otel-shell/             README, CHANGELOG, LICENSE (if present), examples
set -eu

[ $# -ge 1 ] || { echo "usage: $0 DESTDIR [PREFIX]" >&2; exit 64; }
dest="$1"
prefix="${2:-/usr}"
root="$(cd "$(dirname "$0")/.." && pwd)"
d="${dest%/}$prefix"

install -d "$d/share/otel-shell" "$d/bin" "$d/share/man/man3" "$d/share/doc/otel-shell/examples"
install -m 0644 "$root/otel.sh"            "$d/share/otel-shell/otel.sh"
install -m 0755 "$root/examples/otel-wrap.sh" "$d/bin/otel-wrap"
install -m 0644 "$root/man/otel.sh.3"      "$d/share/man/man3/otel.sh.3"
install -m 0644 "$root/README.md" "$root/CHANGELOG.md" "$d/share/doc/otel-shell/"
for f in "$root"/LICENSE "$root"/LICENSE.md "$root"/LICENSE.txt; do
    [ -f "$f" ] && install -m 0644 "$f" "$d/share/doc/otel-shell/"
done
install -m 0644 "$root"/examples/basic-*.sh "$d/share/doc/otel-shell/examples/"
