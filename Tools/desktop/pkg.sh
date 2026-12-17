#!/bin/sh
# The desktop can ask the host for a small, verified view of quarterly.
# pkg-static handles solving, downloads, checksums, scripts and registration.
pkg=/usr/local/sbin/pkg-static
if [ -z "${SWIFTBSD_QUARTERLY:-}" ] || [ "${1:-}" != install ]; then
    exec "$pkg" "$@"
fi
names=
for arg in "$@"; do
    case "$arg" in
        install|-*) continue ;;
        ''|*[!a-zA-Z0-9_+.-]*) echo "Use exact quarterly package names" >&2; exit 64 ;;
        *) names=${names:+$names,}$arg ;;
    esac
done
[ -n "$names" ] || exec "$pkg" "$@"
dir=$(mktemp -d /tmp/pkg.XXXXXXXX) || exit 1
trap 'rm -f "$dir/Quarterly.conf"; rmdir "$dir"' EXIT
printf 'Quarterly: { url: "%s/%s", enabled: true }\n' "$SWIFTBSD_QUARTERLY" "$names" >"$dir/Quarterly.conf" || exit 1
"$pkg" -R "$dir" update -f || exit 1
"$pkg" -R "$dir" -o REPO_AUTOUPDATE=false "$@"
