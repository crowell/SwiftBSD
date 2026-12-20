#!/usr/bin/env python3
"""Boot a private installed SwiftBSD root with HID and disposable USB disks."""
import argparse
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import time

import Display
from native_pread import ROOT, boot, clone, installer


def reference(args, work, image, runtime, media, prepare):
    stage = "format" if prepare else "verify"
    script = "set -eu\nd=/dev/vtbd2s1\n"
    if prepare:
        script += """newfs_msdos -F 32 -c 1 -L SWIFTUSB "$d"
mount_msdosfs "$d" /mnt
echo from-freebsd > /mnt/readme.txt
dd if=/dev/urandom of=/mnt/data.bin bs=1024 count=9
umount /mnt
"""
    else:
        script += """fsck_msdosfs -fn "$d"
mount_msdosfs -o ro "$d" /mnt
grep -qx from-freebsd /mnt/readme.txt
grep -qx from-freebsd /mnt/copy.txt
cmp /mnt/data.bin /mnt/copy.bin
umount /mnt
"""
    payload = work / f"{stage}.tar"
    with tarfile.open(payload, "x") as archive:
        installer.add(archive, "run.sh", (script + "echo REFERENCE-DONE\n").encode("ascii"))
    qemu, firmware, accel = runtime
    cmd = installer.reference.command(args.arch, qemu, firmware, media, payload,
                                      accel, memory_mib=3072, cpus=4)
    cmd += ["-drive", f"file={image},if=virtio,format=raw"]
    log = args.log.with_suffix(f".{stage}.log")
    output = installer.reference.run(args.arch, cmd, log)
    if b"REFERENCE-DONE" not in output.splitlines() or (not prepare and
            (b"Phase 3" not in output or b"? no" in output or b"not correct" in output)):
        raise RuntimeError(f"FreeBSD FAT32 {stage} failed, see {log}")


def run(args, work):
    disk = work / "root.raw"
    clone(args.disk.resolve(strict=True), disk)
    qemu, firmware, accel = boot.runtime(args.arch, firmware=os.getenv("QEMU_FIRMWARE"),
                                          accel=args.accel)
    cmd = boot.boot_command(args.arch, qemu, firmware, disk, accel, writable=True,
                            graphics=True, usb="xhci", cpus=4)
    image = work / "stick.raw"
    mbr = bytearray(512)
    mbr[510:] = b"\x55\xaa"
    mbr[450] = 12
    mbr[454:458] = (2048).to_bytes(4, "little")
    sectors = 131072
    mbr[458:462] = sectors.to_bytes(4, "little")
    with image.open("xb") as drive:
        drive.write(mbr)
        drive.seek(2048 * 512)
        drive.write(b"Q" * 1024)
        drive.truncate((2048 + sectors) * 512)
    # Keep the three input devices and both disks on direct xHCI ports.
    cmd[cmd.index("qemu-xhci,id=usb-bus")] += ",p2=8,p3=8"
    other = work / "boot-attached.raw"
    clone(image, other)
    if args.fat:
        runtime = qemu, firmware, accel
        media = installer.reference.media(args.arch, False, work)
        reference(args, work, image, runtime, media, True)
    cmd += ["-blockdev", f"driver=raw,node-name=stick,file.driver=file,file.filename={image}",
            "-drive", f"if=none,format=raw,id=second,file={other}",
            "-device", "usb-storage,bus=usb-bus.0,port=5,drive=second,id=bootstick"]
    log = args.log
    device = dict(driver="usb-storage", bus="usb-bus.0", port="4", drive="stick", id="stickdev")
    argv = Display.command(cmd, log)
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as guest:
        try:
            s = Display.Session(guest, work, log)
            s.deadline = time.monotonic() + 150
            s.wait(b"login: ")
            s.type("root\r")
            prompt = b"root@swiftbsd:~ # "
            s.wait(prompt)

            def start_command(line):
                start = len(s.output())
                for part in line.split("=")[:-1]:
                    s.type(part)
                    s.key("equal")
                s.type(line.split("=")[-1] + "\r")
                return start

            def shell(line):
                start = start_command(line)
                s.wait(prompt, start)
                result = s.output()[start:]
                print(result.decode(errors="replace"), flush=True)
                return result

            if b"da0s1" not in shell("ls /dev"):
                raise RuntimeError("boot disk missing")
            s.send("device_add", **device)
            time.sleep(0.5)
            if b"da1s1" not in shell("ls /dev"):
                raise RuntimeError("no partition")
            if args.fat:
                def checked(command):
                    if b": " in shell(command).split(prompt)[0]:
                        raise RuntimeError(command)

                checked("mount -t msdosfs /dev/da1s1 /mnt")
                if b"from-freebsd" not in shell("cat /mnt/readme.txt"):
                    raise RuntimeError("missing FAT32 file")
                # Reject writes through the raw device while its slice is mounted.
                if b"Device busy" not in shell("/rescue/dd if=/dev/zero of=/dev/da1s1 bs=512 count=1"):
                    raise RuntimeError("mounted slice was writable through raw I/O")
                checked("cp /mnt/readme.txt /mnt/copy.txt")
                checked("cp /mnt/data.bin /mnt/copy.bin")
                checked("fsync /mnt/copy.bin")
                checked("umount /mnt")
            else:
                if b"1+0 records out" not in shell("/rescue/dd if=/dev/zero of=/dev/da1s1 bs=512 count=1"):
                    raise RuntimeError("USB write")
                if b"fsync:" in shell("fsync /dev/da1s1"):
                    raise RuntimeError("USB sync")
                if b"300+0 records out" not in shell("/rescue/dd if=/dev/da1s1 of=/dev/null bs=512 count=300"):
                    raise RuntimeError("USB read across ring wrap")
            if args.fat:
                s.send("device_del", id="stickdev")
            else:
                # Observe reads at the backing node before removing the stick.
                # Detaching before open would only test failed name lookup.
                def reads():
                    for node in s.send("query-blockstats"):
                        if node.get("node-name") == "stick":
                            return node["stats"]["rd_operations"]
                    raise RuntimeError("missing QEMU disk counters")

                baseline = reads()
                start = start_command("/rescue/dd if=/dev/da1s1 of=/dev/null bs=512")
                while reads() < baseline + 8:
                    if time.monotonic() > s.deadline or prompt in s.output()[start:]:
                        raise RuntimeError("USB read did not start")
                    time.sleep(0.01)
                s.send("device_del", id="stickdev")
                s.wait(prompt, start)
                result = s.output()[start:]
                print(result.decode(errors="replace"))
                if b"Device not configured" not in result and b"Input/output error" not in result:
                    raise RuntimeError("unplug did not interrupt read")
            time.sleep(0.5)
            listing = shell("ls /dev")
            if b"da1" in listing or b"da0s1" not in listing:
                raise RuntimeError("wrong disk withdrawn")
            s.send("device_add", **device)
            time.sleep(0.5)
            if b"da1s1" not in shell("ls /dev"):
                raise RuntimeError("no reattached partition")
            if args.fat:
                checked("mount -t msdosfs /dev/da1s1 /mnt")
                if b"from-freebsd" not in shell("cat /mnt/copy.txt"):
                    raise RuntimeError("copy missing after unplug")
                checked("umount /mnt")
            s.type("/sbin/reboot -pq\r")
            if guest.wait(timeout=30):
                raise RuntimeError("shutdown")
        finally:
            if guest.poll() is None:
                guest.kill()
                guest.wait()
    with other.open("rb") as drive:
        drive.seek(2048 * 512)
        if drive.read(1024) != b"Q" * 1024:
            raise RuntimeError("boot-attached USB disk changed")
    with image.open("rb") as drive:
        if drive.read(512) != mbr:
            raise RuntimeError("partition map changed")
        drive.seek(2048 * 512)
        if not args.fat and drive.read(1024) != bytes(512) + b"Q" * 512:
            raise RuntimeError("wrong USB data")
    if args.fat:
        reference(args, work, image, runtime, media, False)
        print("FreeBSD verified FAT32 copies", args.arch, accel)
    else:
        print("Verified USB sector and neighbours", args.arch, accel)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "amd64"), required=True)
    parser.add_argument("--accel", choices=("hvf", "tcg"), required=True)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--fat", action="store_true")
    parser.add_argument("disk", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build") as d:
        run(args, Path(d))
