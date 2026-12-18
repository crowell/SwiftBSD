#!/bin/sh
# Runs only on the amd64 FreeBSD installer, after choosing SwiftBSD from
# its welcome dialog or invoking swiftbsd-install at the live shell.
set -eu
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH
umask 077
dist=/usr/freebsd-dist
share=/usr/share/swiftbsd

stop() {
    printf '\n%s\n' "$1"
    if [ -t 0 ]; then
        printf 'Press Enter to return. '
        IFS= read -r unused || true
    fi
    exit 1
}

# Only a whole disk backing the expected, read-only installer may be the
# source. A missing label, duplicate label or unexpected topology is fatal.
source_disk() {
    mounts=$(mount -p) || return 1
    printf '%s\n' "$mounts" | awk '
        $2 == "/" && $1 == "/dev/ufs/SwiftBSD_Setup" && $3 == "ufs" && $4 ~ /(^|,)ro(,|$)/ { ok++ }
        $2 == "/mnt" || $2 ~ /^\/mnt\// { busy++ }
        END { exit !(ok == 1 && !busy) }
    ' || return 1
    labels=$(geom label status -s) || return 1
    printf '%s\n' "$labels" | awk '
        $1 == "ufs/SwiftBSD_Setup" {
            count++
            if (NF == 3 && $3 ~ /^(ada|da|nda|nvd|vtbd)[0-9]+s2a$/) {
                sub(/s2a$/, "", $3)
                disk=$3
            }
        }
        END { if (count != 1 || disk == "") exit 1; print disk }
    '
}

# GEOM propagates open counts from partitions and labels to the whole
# provider. This also excludes swap, active pools and mounted filesystems
# opened by aliases. Check mount output separately for plain device paths.
eligible() {
    [ "$1" != "$source" ] || return 1
    printf '%s\n' "$1" | grep -Eq '^(ada|da|nda|nvd|vtbd)[0-9]+$' || return 1
    [ -c "/dev/$1" ] || return 1
    mounts=$(mount -p) || return 1
    printf '%s\n' "$mounts" | awk -v disk="/dev/$1" '
        $1 ~ ("^" disk "($|[ps.])") { exit 1 }
    ' || return 1
    info=$(geom disk list "$1") || return 1
    printf '%s\n' "$info" | awk -v disk="$1" '
        $1 == "Geom" && $2 == "name:" && $3 == disk { found++ }
        $1 == "Mediasize:" && $2 >= 4294967296 { enough++ }
        $1 == "Sectorsize:" && $2 == 512 { supported++ }
        $1 == "Mode:" && $2 == "r0w0e0" { idle++ }
        END { exit !(found == 1 && enough == 1 && supported == 1 && idle == 1) }
    ' || return 1
    printf '%s\n' "$info"
}

[ -t 0 ] && [ -t 1 ] || stop 'Use an interactive console.'
[ "$(uname -m)" = amd64 ] && [ "$(sysctl -n machdep.bootmethod)" = UEFI ] &&
    [ "$(sysctl -n machdep.efi_arch)" = amd64 ] || stop 'Boot the installer with 64-bit x86 UEFI.'
mkdir /tmp/swiftbsd-install.lock 2>/dev/null || stop 'Another installation is active. Reboot before retrying.'
trap 'rmdir /tmp/swiftbsd-install.lock' EXIT
trap 'exit 1' HUP INT TERM
source=$(source_disk) || stop 'Cannot uniquely identify the installer disk, or /mnt is in use.'

printf '\nSwiftBSD installation with FreeBSD 15.2 bsdinstall\n'
printf 'Installer disk %s is excluded. Only idle, whole disks with 512-byte sectors and at least 4 GiB are listed.\n' "$source"
disks=$(sysctl -n kern.disks) || stop 'Cannot list disks.'
choices=
for disk in $disks; do
    if info=$(eligible "$disk"); then
        printf '\n%s\n' "$info"
        choices="$choices $disk"
    fi
done
[ -n "$choices" ] || stop 'No eligible disks found.'
printf 'Destination disk name (blank cancels) > '
IFS= read -r disk || exit 1
[ -n "$disk" ] || stop 'Cancelled.'
case " $choices " in
    *" $disk "*) ;;
    *) stop 'Disk was not listed. No disk was changed.' ;;
esac
snapshot=$(eligible "$disk") || stop 'Destination is unavailable or busy.'
printf 'Filesystem (ufs or zfs) > '
IFS= read -r fs || exit 1
case "$fs" in
    ufs) ;;
    zfs)
        kldload -n zfs || stop 'ZFS is unavailable.'
        pools=$(zpool list -H -o name) || stop 'Cannot inspect ZFS pools.'
        [ -z "$pools" ] || stop 'Export active ZFS pools before continuing.'
        ;;
    *) stop 'Cancelled.' ;;
esac

echo 'Verifying the offline installation files...'
[ "$(sha256 -q "$dist/base.txz")" = @BASE_SHA@ ] &&
    [ "$(sha256 -q "$dist/swift.tar")" = @SWIFT_SHA@ ] &&
    [ "$(sha256 -q "$share/ufs")" = @UFS_SHA@ ] &&
    [ "$(sha256 -q "$share/zfs")" = @ZFS_SHA@ ] || stop 'Checksum mismatch. No disk was changed.'
work=$(mktemp -d /tmp/swiftbsd.XXXXXXXX)
sed "s/SWIFTBSD_TARGET/$disk/g" "$share/$fs" > "$work/plan"
printf '\n%s\n' "$snapshot"
printf 'WARNING! FreeBSD will erase ALL partitions and data on /dev/%s and create a new GPT with %s.\n' "$disk" "$fs"
printf 'Experimental storage. Use a disposable disk. Native login builds can persist changes on supported AHCI and NVMe disks. Check mount after boot.\n'
printf 'To proceed, type exactly ERASE %s %s > ' "$disk" "$fs"
IFS= read -r answer || exit 1
[ "$answer" = "ERASE $disk $fs" ] || stop 'Confirmation did not match. No disk was changed.'
again=$(source_disk) && [ "$source" = "$again" ] &&
    current=$(eligible "$disk") && [ "$snapshot" = "$current" ] ||
    stop 'Disk identity or usage changed. Installation cancelled.'

# A clean environment prevents inherited targets and BSDINSTALL_CONFIGCURRENT
# from changing the selected partition plan or firmware boot entries.
echo "Starting bsdinstall on /dev/$disk. Leave the installer connected."
if ! env -i PATH="$PATH" TERM="${TERM:-xterm}" TMPDIR="$work" BSDINSTALL_DISTDIR="$dist" \
    BSDINSTALL_LOG="$work/log" /usr/sbin/bsdinstall script "$work/plan" </dev/null; then
    tail -30 "$work/log" || true
    stop "Installation failed. The target may be partially written. See $work/log."
fi
if [ "$fs" = ufs ]; then
    tunefs -L SwiftBSD_RW "/dev/${disk}p2" || stop 'Failed to label the installed UFS root.'
fi
sync
echo SWIFTBSD-INSTALL-OK
echo 'Installation complete. Shut down and remove the installer before booting the new disk.'
