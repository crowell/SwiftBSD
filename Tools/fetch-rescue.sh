#!/bin/sh
# The FreeBSD release archive stores /rescue/echo and /rescue/sh as hard
# links to /rescue/[. Extract that one file without installing a rootfs.
set -eu
cd "$(dirname "$0")/.."

# SHA256 of base.txz from each release MANIFEST and of its rescue binary.
case ${1:-arm64} in
    arm64)
        build=.build
        platform=arm64/aarch64
        archive_sha=3728bedd87e5eb2d5c8c9c050603d4b1c1ba2407412f65c2a3334415f0a022c5
        rescue_sha=af47b48d5afa7cc226e3359622b9ee5189087eb2789fe81cc662b634cd58e99d
        ;;
    amd64|x86_64)
        build=.build/x86_64
        platform=amd64/amd64
        archive_sha=832a89c513861f73a8e5c13ef36be481dc06e4d3375c82c306ec76c239437a17
        rescue_sha=1657d110e92f0d5090ce1d60b98b25da7033bbebabf509dd5dbd7a598b3b1e89
        ;;
    *)
        echo "usage: $0 [arm64|amd64]" >&2
        exit 2
        ;;
esac
release=https://download.freebsd.org/releases/$platform/15.2-RELEASE
mkdir -p "$build"
cd "$build"

verify() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s  %s\n' "$1" "$2" | sha256sum -c -
    else
        printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c -
    fi
}

if [ -f base.txz ] && [ -f rescue ] && verify "$rescue_sha" rescue; then
    exit 0
fi
if [ ! -f base.txz ] || ! verify "$archive_sha" base.txz; then
    curl --fail --location --retry 3 --output base.txz.part "$release/base.txz"
    verify "$archive_sha" base.txz.part
    mv base.txz.part base.txz
fi
tar -xOf base.txz './rescue/[' > rescue.part
verify "$rescue_sha" rescue.part
mv rescue.part rescue
