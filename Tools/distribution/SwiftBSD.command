#!/bin/sh
# Finder may start Terminal with only the system directories on PATH.
set -eu
PATH="${PATH}:/opt/homebrew/bin:/opt/local/bin:/usr/local/bin"
export PATH
cd -P "$(dirname "$0")"
exec ./swiftbsd "$@"
