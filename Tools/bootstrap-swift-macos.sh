#!/bin/sh
# Extract only the Swift.org toolchain payload. No system installation.
set -eu
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != Darwin ]; then
    echo "This toolchain package requires macOS." >&2
    exit 1
fi

module=usr/lib/swift/embedded/Swift.swiftmodule/aarch64-none-none-elf.swiftmodule
if [ -x .tools/swift/usr/bin/swiftc ] && [ -f ".tools/swift/$module" ]; then
    echo "Using existing .tools/swift"
    exit 0
fi

check_destination() {
    if [ -e .tools/swift ] || [ -L .tools/swift ]; then
        echo "Refusing to replace existing .tools/swift" >&2
        exit 1
    fi
}
check_destination
mkdir -p .tools
tmp=$(mktemp -d "$PWD/.tools/swift.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

pkg=swift-6.4.3-RELEASE-osx
url=https://download.swift.org/swift-6.4.3-release/xcode/swift-6.4.3-RELEASE/$pkg.pkg
sha=ccbfc46b166625613286abfa63b6e974b5b6a7c2205e5bc9e52d09f6e051e859
curl --fail --location --retry 3 --output "$tmp/swift.pkg" "$url"
printf '%s  %s\n' "$sha" "$tmp/swift.pkg" | shasum -a 256 -c -
pkgutil --check-signature "$tmp/swift.pkg" > "$tmp/signature" || {
    cat "$tmp/signature" >&2
    exit 1
}
cat "$tmp/signature"
grep -Fq 'Developer ID Installer: Swift Open Source (V9AUD2URP3)' "$tmp/signature" || {
    echo "Unexpected Swift package signer" >&2
    exit 1
}

pkgutil --expand-full "$tmp/swift.pkg" "$tmp/expanded"
payload="$tmp/expanded/${pkg}-package.pkg/Payload"
test -x "$payload/usr/bin/swiftc"
test -f "$payload/$module"
check_destination
mv "$payload" .tools/swift
echo "Swift toolchain ready in .tools/swift"
