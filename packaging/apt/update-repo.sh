#!/bin/sh
# update-repo.sh — add .deb files to a static apt repository tree and regenerate its metadata.
# The tree is served as-is by GitHub Pages (see README, "Install from the apt repository").
#
# Usage: packaging/apt/update-repo.sh SITE_DIR SUITE DEB [DEB...]
#   SITE_DIR  repository root (the gh-pages checkout)
#   SUITE     bookworm | trixie (becomes dists/SUITE and pool/SUITE)
#
# Layout:  SITE_DIR/pool/SUITE/*.deb
#          SITE_DIR/dists/SUITE/{Release,InRelease,Release.gpg}
#          SITE_DIR/dists/SUITE/main/binary-all/Packages{,.gz}
#          SITE_DIR/otel-shell.gpg                    public key (when signing)
#
# Signing: set APT_GPG_KEY_ID (a key already in the gpg keyring) to sign Release/InRelease.
#          Set APT_GPG_PASSPHRASE if the key has one. Without a key the repo is unsigned and
#          clients must use [trusted=yes].
# Needs apt-ftparchive (package apt-utils) and, when signing, gpg.
set -eu

[ $# -ge 3 ] || { echo "usage: $0 SITE_DIR SUITE DEB..." >&2; exit 64; }
site="$1"; suite="$2"; shift 2

mkdir -p "$site/pool/$suite" "$site/dists/$suite/main/binary-all"
cp "$@" "$site/pool/$suite/"

cd "$site"
apt-ftparchive --arch all packages "pool/$suite" > "dists/$suite/main/binary-all/Packages"
gzip -9nkf "dists/$suite/main/binary-all/Packages"

apt-ftparchive \
    -o "APT::FTPArchive::Release::Origin=otel-shell" \
    -o "APT::FTPArchive::Release::Label=otel-shell" \
    -o "APT::FTPArchive::Release::Suite=$suite" \
    -o "APT::FTPArchive::Release::Codename=$suite" \
    -o "APT::FTPArchive::Release::Architectures=all" \
    -o "APT::FTPArchive::Release::Components=main" \
    release "dists/$suite" > "dists/$suite/Release.new"
mv "dists/$suite/Release.new" "dists/$suite/Release"

if [ -n "${APT_GPG_KEY_ID:-}" ]; then
    set -- --batch --yes --pinentry-mode loopback --local-user "$APT_GPG_KEY_ID"
    [ -n "${APT_GPG_PASSPHRASE:-}" ] && set -- "$@" --passphrase "$APT_GPG_PASSPHRASE"
    gpg "$@" --clearsign -o "dists/$suite/InRelease" "dists/$suite/Release"
    gpg "$@" --armor --detach-sign -o "dists/$suite/Release.gpg" "dists/$suite/Release"
    gpg --batch --export "$APT_GPG_KEY_ID" > otel-shell.gpg
    gpg --batch --armor --export "$APT_GPG_KEY_ID" > otel-shell.asc
else
    echo "update-repo: APT_GPG_KEY_ID not set, repository is unsigned" >&2
    rm -f "dists/$suite/InRelease" "dists/$suite/Release.gpg"
fi
touch .nojekyll
