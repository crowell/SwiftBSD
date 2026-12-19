"""Boot a UEFI disk or install from a CD, then start FreeBSD Xorg and Xfce."""
from contextlib import ExitStack
import argparse
import re
import secrets
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tools" / "desktop"))
from smoke import Console, Session, catalogue_check, start_xorg
from session import prepare, launch, open_desktop_apps, visible, wait_for_focus, windows


def command(args, work, disk=None, *, interactive=False, online=False, insert=False):
    disk = disk or work / "data.raw"
    if any("," in str(path) for path in (args.image, args.code, args.variables, work, disk)):
        raise ValueError("QEMU drive paths cannot contain commas")
    cpus = getattr(args, "cpus", 1)
    if type(cpus) is not int or cpus not in range(1, 5):
        raise ValueError("Expected 1 to 4 virtual CPUs")
    single = getattr(args, "iso", False)
    installed = getattr(args, "installed", None)
    controller = getattr(args, "controller", "virtio")
    if controller not in ("virtio", "ahci", "nvme"):
        raise ValueError("Unknown disk controller")
    if controller != "virtio" and (args.arm64 or not installed):
        raise ValueError("AHCI and NVMe require an installed amd64 desktop")
    if installed:
        boot = []
    elif not single:
        profile = [] if args.system else ["--desktop", "--size-gib", "4"]
        subprocess.run([sys.executable, ROOT / "Tools/data-disk.py", *profile, disk], check=True)
        boot = ["-drive", f"if=none,id=boot,format=raw,readonly=on,file={args.image}",
                "-device", "virtio-blk-pci,drive=boot,bootindex=1" + ("" if args.arm64 else ",addr=0x07")]
    elif insert:
        boot = ["-drive", f"if=none,id=cd,media=cdrom,format=raw,readonly=on,file={args.image}"]
        if args.arm64:
            boot += ["-device", "qemu-xhci,id=xhci", "-device", "usb-kbd,bus=xhci.0",
                     "-device", "virtio-scsi-pci,id=scsi", "-device", "scsi-cd,bus=scsi.0,drive=cd,bootindex=0"]
        else:
            boot += ["-device", "ide-cd,bus=ide.0,drive=cd,bootindex=0"]
    else:
        boot = []
    storage = ["-drive", f"if=none,id=storage,format={installed or 'raw'},file={disk}"]
    device = "virtio-blk-device" if args.arm64 else "virtio-blk-pci,disable-modern=on,addr=0x05"
    serial = "SwiftBSD-data" if args.system else "SwiftBSD-pkg3"
    options = "bootindex=1" if single else "serial=" + serial
    if installed:
        serial = "SwiftBSD-root" if controller == "virtio" else "IntelTestDisk"
        options = f"serial={serial},bootindex=1"
    if controller == "ahci":
        # Keep the desktop's low RAM layout. The pc machine needs
        # an explicit AHCI controller alongside its built-in IDE.
        storage += ["-device", "ich9-ahci,id=ahci,addr=0x05"]
        device = "ide-hd,bus=ahci.0"
    elif controller == "nvme":
        device = "nvme,addr=0x05"
    storage += ["-device", device + ",drive=storage," + options]
    display_mode = [] if interactive else ["-display", "none"]
    control = (["-serial", "stdio"] if args.system or interactive else
               ["-qmp", "stdio", "-serial", "pipe:" + str(work / "uart")])
    if interactive and installed:
        control = ["-serial", "mon:stdio"]
    allow = online or (interactive and not getattr(args, "offline", False))
    net = "user,id=net0" if allow else "user,id=net0,restrict=on"
    if args.arm64:
        hvf = args.accel == "hvf"
        machine = "virt,gic-version=3,acpi=off" if hvf else "virt,gic-version=2,acpi=off"
        display = [] if args.system else ["-device", "virtio-keyboard-device", "-device", "virtio-tablet-device",
                                          "-device", "ramfb"]
        return [args.qemu, "-machine", machine, "-nodefaults", "-cpu", "host" if hvf else "max",
                "-accel", args.accel, "-m", "3G" if args.system else "7G", "-smp", str(cpus),
                *display_mode, "-monitor", "none", *control, "-no-reboot",
                "-bios", args.code, "-global", "virtio-mmio.force-legacy=true",
                *boot, *storage,
                "-netdev", net, "-device", "virtio-net-device,netdev=net0",
                "-device", "virtio-rng-device", *display]
    return [args.qemu, "-machine", "pc,max-ram-below-4g=3G", "-nodefaults", "-cpu", "max,-avx,-fsgsbase",
            "-accel", "tcg", "-m", "6G", "-smp", str(cpus), *display_mode, "-monitor", "none",
            *control, "-no-reboot",
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.code}",
            "-drive", f"if=pflash,unit=1,format={args.format},snapshot=on,file={args.variables}",
            *boot, *storage,
            "-netdev", net,
            "-device", "virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0", "-device", "ramfb"]


def optical(args, disk, *, expect=b"Installation complete.", reply="install"):
    """Exercise the same firmware keyboard and removable media used in the VM."""
    work = disk.parent
    argv = command(args, work, disk, insert=True)
    log = work / "installer.log"
    argv[argv.index("-serial") + 1] = "file:" + str(log)
    start = time.monotonic()
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as guest:
        try:
            session = Session(guest, work, log)
            session.deadline = start + 50
            session.wait(b"Type INSTALL and press Enter")
            session.send("screendump", filename=str(args.image.with_suffix(".installer.ppm")))
            session.type(reply + "\r")
            session.deadline = start + 480
            session.wait(b"Press Enter to power off.")
            if expect not in session.output():
                raise RuntimeError(f"missing installer result {expect!r}")
            session.key("ret")
            if guest.wait(timeout=15):
                raise RuntimeError("installer did not shut down cleanly")
            print(f"PASS {expect.decode()} ({time.monotonic() - start:.2f} s)")
        except Exception:
            if log.exists():
                print(log.read_text(errors="replace")[-1500:], file=sys.stderr)
            raise
        finally:
            guest.kill()


def test_refusals(args, work):
    """Require a byte-for-byte unchanged target on three independent failure paths."""
    import hashlib
    import shutil
    from iso import PAYLOAD_OFFSET

    def digest(path):
        sha = hashlib.sha256()
        with path.open("rb") as src:
            for part in iter(lambda: src.read(1 << 20), b""):
                sha.update(part)
        return sha.digest()

    disk = work / "protected.raw"
    with disk.open("xb") as dest:
        dest.truncate(5 << 30)
        dest.seek(3 << 30)
        dest.write(b"keep me")
    original = digest(disk)
    optical(args, disk, expect=b"Cancelled. No changes made.", reply="")
    optical(args, disk, expect=b"Disk is not blank. No changes made.")
    if digest(disk) != original:
        raise RuntimeError("installer changed a protected disk")
    damaged = argparse.Namespace(**vars(args))
    damaged.image = work / "damaged.iso"
    shutil.copyfile(args.image, damaged.image)
    with damaged.image.open("r+b") as iso:
        iso.seek(PAYLOAD_OFFSET)
        iso.write(b"bad")
    disk = work / "unused.raw"
    with disk.open("xb") as dest:
        dest.truncate(5 << 30)
    original = digest(disk)
    optical(damaged, disk, expect=b"Disc read or checksum failed. No changes made.")
    if digest(disk) != original:
        raise RuntimeError("installer wrote to the disk using damaged media")


def verify_system(args, disk):
    """Compare both GPTs and every boot partition byte with the expected build."""
    import struct
    from iso import PAYLOAD_OFFSET
    from manifest import geometry
    size = args.image.stat().st_size - PAYLOAD_OFFSET
    with args.image.open("rb") as source, disk.open("rb") as dest:
        source.seek(PAYLOAD_OFFSET + (1 << 20) + 67)
        serial, = struct.unpack("<I", source.read(4))
        first, last = geometry(size, serial, disk.stat().st_size >> 30)
        if dest.read(len(first)) != first:
            raise RuntimeError("installed primary GPT mismatch")
        dest.seek(-len(last), 2)
        if dest.read() != last:
            raise RuntimeError("installed backup GPT mismatch")
        dest.seek(1 << 20)
        source.seek(PAYLOAD_OFFSET + (1 << 20))
        for i in range(1, (size >> 20) - 1):
            if dest.read(1 << 20) != source.read(1 << 20):
                raise RuntimeError(f"installed ESP mismatch at {i} MiB")
    print("PASS both GPTs and the unmodified boot partition")


def focus_terminal(console, work):
    # The automatic session has its own login environment. A pkg invocation
    # from the serial shell cannot verify what an Xfce user will see.
    pattern = rb'(0x[0-9a-f]+) "Terminal": \("xfce4-terminal" "Xfce4-terminal"\)'
    tree = windows(console, work, lambda tree: re.search(pattern, tree), "desktop terminal")
    window = re.search(pattern, tree).group(1)
    console.session.click(727, 685)
    wait_for_focus(console, window)


def check_terminal(console, work, token, *, install=False, online=False):
    focus_terminal(console, work)
    script = f"/tmp/boot-check-{token}"
    marker = f".boot-check-{token}"
    package = ""
    if install:
        config = "" if online else "PKG_CONFIG_FILE=/packages/pkg.conf "
        package = (f"{{ echo {token} > /root/swiftbsd-{token}.txt && "
                   f"{config}pkg install -y jq; }} > /tmp/pkg-install.log 2>&1 || "
                   f"{{ echo failed >{marker}; exit 1; }}")
    console.run(f"""cat >{script} <<'EOF'
set -Ce
test "$HOME" = /data/home
test "$PWD" = "$HOME"
test "$PKG_CONFIG_FILE" = /packages/online.conf
pkg -vv | grep -q /usr/share/keys/pkg
{package}
echo {token} >{marker}
EOF""", quiet=True)
    console.session.type("sh " + script + "\r")
    limit = 900 if online else 120 if install else 20
    console.run(f"i=0; while ! test -s /data/home/{marker} && test $i -lt {limit}; "
                f'do i=$((i+1)); sleep 1; done; test "$(cat /data/home/{marker})" = {token} '
                '|| { tail /tmp/pkg-install.log; false; }')
    print("PASS keyboard command, Xfce home and quarterly pkg configuration", flush=True)


def check_cron(console, reopen):
    console.run("/etc/rc.d/cron status", b"cron is running as pid ")
    console.run("mount | grep -q '^tmpfs on /var/cron/tabs (tmpfs' && "
                "stat -f '%u %Lp' /var/cron/tabs", b"\n0 700\n")
    console.run("test ! -e /etc/crontab && test ! -e /var/cron/tabs/root && test ! -e /tmp/cron.result")
    if reopen:
        return
    # Edit in place with the release ed(1). Let cron wake on its normal
    # minute boundary. Only the guest test shell polls once per second.
    console.run(r"printf 'a\n* * * * * /bin/echo swiftbsd-rc >/tmp/cron.result\n.\nw\nq\n' | "
                "VISUAL=/bin/ed crontab -e", b"installing new crontab")
    console.run("crontab -l", b"\n* * * * * /bin/echo swiftbsd-rc >/tmp/cron.result\n")
    console.run("i=0; while ! test -s /tmp/cron.result && test $i -lt 85; do "
                "i=$((i+1)); sleep 1; done; grep -qx swiftbsd-rc /tmp/cron.result")
    logged = console.run("grep 'CMD.*echo swiftbsd-rc' /var/log/cron", quiet=True)
    # Never accept an echoed command as evidence of daemon execution.
    record = re.search(rb"(?m)^.* swiftbsd /usr/sbin/cron\[[0-9]+\]: \(root\) "
                       rb"CMD \(/bin/echo swiftbsd-rc >/tmp/cron\.result\)$", logged)
    if not record:
        raise RuntimeError("missing user cron log record")
    print("PASS", record.group().decode("ascii"))
    console.run("crontab -fr && test ! -e /var/cron/tabs/root")


def smoke(args, disk=None, *, token=None, reopen=False, firefox=False):
    with ExitStack() as stack:
        work = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=args.image.parent)))

        def fifo(name):
            path = work / name
            os.mkfifo(path, 0o600)
            fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
            stack.callback(os.close, fd)
            return fd

        # Only the installation boot needs outbound networking.
        installed = getattr(args, "installed", None)
        online = (firefox or getattr(args, "test_online", False)) and not reopen
        argv = command(args, work, disk, online=online)
        if args.system:
            subprocess.run([sys.executable, ROOT / "Tests/boot.py", "--system", *argv], check=True)
            return
        reader, sender = fifo("uart.out"), fifo("uart.in")
        start = time.monotonic()
        guest = stack.enter_context(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        if firefox or online:
            session.deadline = start + 2400
        console = Console(session, reader, sender, start)
        try:
            if not console.until(b"login: ", timeout=240 if installed else 100):
                raise TimeoutError("firmware did not reach login")
            print(f"UEFI login after {time.monotonic() - start:.2f} s")
            for line in (b"SwiftBSD: UEFI ARM64" if args.arm64 else b"SwiftBSD: UEFI x64",
                         b"IPv4 online", b"Mounting late filesystems:"):
                if line not in console.log:
                    raise RuntimeError(f"missing boot marker {line!r}")
            native_data = installed and b"Desktop storage on native root" in console.log
            if not native_data and b"Mounted /data on virtio-blk" not in console.log:
                raise RuntimeError("Desktop storage was not mounted")
            if installed:
                source = re.search(rb"SwiftBSD: loaded FreeBSD files from (UFS2|ZFS)", console.log)
                expected = {"ufs": b"UFS2", "zfs": b"ZFS"}
                if not source or (args.fs and source[1] != expected[args.fs]):
                    raise RuntimeError("expected native UFS2/ZFS boot")
                controller = getattr(args, "controller", "virtio")
                driver, label = {"virtio": (b"vtbd", None), "ahci": (b"ada", b"AHCI SATA"),
                                 "nvme": (b"nda", b"NVMe")}[controller]
                if label:
                    marker = label + b" boot controller "
                    if marker not in console.log:
                        raise RuntimeError(f"missing {controller} driver after EFI exit")
                    print("PASS", next(line.decode() for line in console.log.splitlines() if marker in line))
                mount = (b"Mounted /dev/" + driver + b"0p2 on / (ufs," if source[1] == b"UFS2" else
                         b"Mounted zroot/ROOT/default on / (zfs,")
                if mount + b" read/write)" not in console.log:
                    raise RuntimeError("missing writable native root mount")
                print("PASS", next(line.decode() for line in console.log.splitlines() if mount in line))
            elif b"FreeBSD base mounted read-only" not in console.log:
                raise RuntimeError("missing read-only base mount")
            if args.autostart:
                # No input until the guest has started both GUI clients.
                if b"SwiftBSD desktop ready" not in console.log and not console.until(
                        b"SwiftBSD desktop ready", timeout=180):
                    raise TimeoutError("rc.local did not start the desktop")
                print(f"Guest started Xfce before serial login in {time.monotonic() - start:.2f} s")
            if args.cron and b"Starting cron." not in console.log.splitlines():
                raise RuntimeError("rc did not start cron before login")
            console.send("root")
            console.until(b"root@swiftbsd:~ # ")
            console.run("test -s /var/run/os-release && test -s /etc/motd && test -s /var/msgs/bounds")
            if disk is None:
                console.run("echo swiftbsd-ok >/data/test && sync && cat /data/test", b"\nswiftbsd-ok\n")
            elif token and reopen:
                marker = f"/data/home/.boot-check-{token}"
                console.run(f'test "$(cat {marker})" = {token}' +
                            ("" if getattr(args, "inspect_disk", False) else f" && rm {marker}"))
            if args.autostart:
                console.run("test -S /dev/log && logger -p user.notice -t swiftbsd-test rc-logging")
                console.run("for i in 1 2 3; do grep -q 'swiftbsd-test.*rc-logging' /var/log/messages "
                            "&& break; sleep 1; done; grep -q 'swiftbsd-test.*rc-logging' /var/log/messages")
            if args.cron:
                check_cron(console, reopen)
            # Test a normal login before adding launcher environment variables.
            if native_data:
                console.run('test "$(stat -f %d /)" = "$(stat -f %d /data/home)" && '
                            'test "$(stat -f %d /)" = "$(stat -f %d /usr/local)"')
            console.run("pkg -vv", b"/usr/share/keys/pkg")
            console.send("export LD_LIBRARY_PATH=/usr/local/lib")
            console.send("export PATH=/usr/local/bin:/usr/local/libexec:/bin:/usr/bin:/sbin:/usr/sbin")
            if args.autostart:
                console.send("export DISPLAY=:1")
                windows(console, work, visible, "session")
            else:
                prepare(console, persistent=True)
                start_xorg(console)
                launch(console, work)
            open_desktop_apps(console, work, running=args.autostart)
            if args.autostart:
                (work / "xfce-desktop.ppm").replace(args.image.with_suffix(".ppm"))
                if token and not reopen:
                    check_terminal(console, work, token, install=bool(installed), online=online)
                if installed:
                    if args.test_online:
                        catalogue_check(console)
                    console.run("cat /etc/hostname", b"\nswiftbsd-native\n")
                    console.run(f"cat /root/swiftbsd-{token}.txt", f"\n{token}\n".encode())
                    console.run("pkg info -e jq && pkg info -e oniguruma && pkg check -s -a")
                    console.run("echo '[21,21]' | jq -M add", b"\n42\n")
                    if getattr(args, "check_sparse", False):
                        sparse = f"/data/home/.sparse-{token}"
                        if not reopen:
                            console.run(f"printf X | dd of={sparse} bs=1 count=1 seek=34359738368 "
                                        "conv=notrunc status=none && sync")
                        console.run(f'test "$(stat -f %z {sparse})" = 34359738369 && '
                                    f'test "$(tail -c 1 {sparse})" = X')
                        if args.fs == "ufs":
                            console.run(f'blocks=$(stat -f %b {sparse}) && test "$blocks" -gt 0 && '
                                        f'test "$blocks" -lt 2048 && echo "$blocks" >{sparse}.blocks')
                    if getattr(args, "check_many_files", False):
                        console.run('d=/data/home/overflow/d131; test "$(cat $d/last)" = swiftbsd-132000 && '
                                    'test -f $d/f999 && test ! -s $d/f999 && test -f /data/home/overflow/d000/f000')
                        if not reopen:
                            console.run(f"echo {token} >$d/tmp && mv $d/tmp $d/new && ln $d/new $d/link && sync")
                        console.run(f'test "$(cat $d/link)" = {token} && test $d/link -ef $d/new && test ! -e $d/tmp')
                    if getattr(args, "check_writeback", False):
                        target = f"/data/home/.rewrite-{token}"
                        if not reopen:
                            console.run(f"f={target}; dd if=/dev/zero of=$f bs=65536 count=32 status=none && "
                                        "printf AB | dd of=$f bs=1 seek=4095 conv=notrunc status=none && "
                                        "printf A >>$f && sync")
                            console.run("set -- $(df -k / | tail -1); before=$4; test $before -gt 0")
                            console.run("dd if=/dev/zero of=$f bs=65536 count=32 conv=notrunc status=none && "
                                        "printf XY | dd of=$f bs=1 seek=2097152 conv=notrunc status=none && sync")
                            if args.fs == "zfs":
                                # Allow unrelated log entries such as session state. A
                                # wholesale rewrite would consume more than 2 MiB.
                                console.run('set -- $(df -k / | tail -1); echo "$before $4"; '
                                            'test "$4" -lt "$before" && test $((before - $4)) -lt 512')
                        console.run(f'test "$(stat -f %z {target})" = 2097154 && '
                                    f'test "$(tail -c 2 {target})" = XY')
                    if getattr(args, "check_links", False):
                        home = f"/data/home/test-{token}"
                        page = "/usr/local/share/swiftbsd/index.html"
                        if not reopen:
                            console.run(f"cat {page} >{page}.new && echo '<!-- {token} -->' >>{page}.new && "
                                        f"mv -f {page}.new {page} && sync")
                            console.run(f"mkdir {home} && echo old >{home}/value && sync")
                            console.run(f"echo {token} >{home}/new && mv -f {home}/new {home}/value && sync")
                            console.run(f"ln {home}/value {home}/second && ln -s value {home}/link && sync")
                            console.run(f"echo more >>{home}/second && chmod 640 {home}/value && sync")
                            console.run(f"(cd {home} && mkdir old && echo old >old/file && "
                                        "echo first >a && echo next >b && sync)")
                            console.run(f"(cd {home} && mv old/file moved && rmdir old && "
                                        "mv b c && mv a b && sync)")
                        console.run(f"grep -q {token} {page}")
                        console.run(f'(cd {home} && test ! -e old && test "$(cat moved)" = old && '
                                    'test "$(cat b)" = first && test "$(cat c)" = next)')
                        console.run(f'test "$(stat -f %i {home}/second)" = "$(stat -f %i {home}/value)" && '
                                    f'test "$(stat -f %l {home}/second)" = 2 && '
                                    f'test "$(readlink {home}/link)" = value && cat {home}/link',
                                    f"\n{token}\nmore\n".encode())
                        if getattr(args, "post_checkpoint", False):
                            console.run(f"echo post >>{home}/second && sync && cat {home}/value",
                                        f"\n{token}\nmore\npost\n".encode())
            if getattr(args, "check_editors", False):
                from smoke import editors, check_editors
                if reopen:
                    check_editors(console)
                else:
                    editors(console, work)
            if firefox:
                from smoke import install_firefox, verify_firefox
                from session import check_firefox
                focus_terminal(console, work)
                if reopen:
                    verify_firefox(console)
                    console.run("firefox --version", b"Mozilla Firefox ")
                    check_firefox(console, work, keyboard=True)
                    for name in ("xfce-firefox", "xfce-firefox-tab"):
                        (work / (name + ".ppm")).replace(args.image.with_suffix("." + name + ".ppm"))
                else:
                    install_firefox(console, keyboard=True)
            console.run("sync")
            if b"root cache sync failed" in console.log or b"root write failed" in console.log:
                raise RuntimeError("Kernel rejected a desktop write during sync")
            console.send("/sbin/reboot -pq")
            if not console.until(b"System halted", timeout=120):
                raise TimeoutError("Desktop did not shut down after reboot -pq")
            if guest.wait(timeout=10):
                raise RuntimeError("QEMU exited with an error")
            print("PASS UEFI package disk, FreeBSD login and Xfce")
        except Exception:
            print(console.log[-3000:].decode("utf-8", "replace"), file=sys.stderr)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arm64", action="store_true")
    parser.add_argument("--iso", action="store_true", help="install the ISO onto a single blank VM disk")
    parser.add_argument("--autostart", action="store_true")
    parser.add_argument("--cron", action="store_true", help="verify rc cron startup and the private user spool")
    parser.add_argument("--system", action="store_true", help="ARM64 headless system media")
    parser.add_argument("--online-firefox", action="store_true",
                        help="install Firefox from FreeBSD quarterly on a disposable disk and test it after reboot")
    parser.add_argument("--accel", choices=("tcg", "hvf"), default="tcg")
    parser.add_argument("--qemu", required=True)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--code", type=Path, required=True)
    parser.add_argument("--variables", type=Path)
    parser.add_argument("--format", choices=("raw", "qcow2"))
    args = parser.parse_args()
    if not args.arm64 and (args.system or not args.variables or not args.format or args.accel != "tcg"):
        parser.error("x86_64 requires TCG and firmware variables")
    if args.cron and (not args.autostart or args.online_firefox or args.system):
        parser.error("--cron requires an offline autostart desktop")
    if args.iso:
        if args.system or args.online_firefox or not args.autostart:
            parser.error("--iso requires an offline autostart desktop")
        with tempfile.TemporaryDirectory(dir=args.image.parent) as directory:
            disk = Path(directory) / "system.raw"
            with disk.open("xb") as f:
                f.truncate(5 << 30)
            test_refusals(args, disk.parent)
            optical(args, disk)
            verify_system(args, disk)
            token = secrets.token_hex(12)
            smoke(args, disk, token=token)
            smoke(args, disk, token=token, reopen=True)
            verify_system(args, disk)
    elif args.online_firefox:
        if args.system or not args.autostart:
            parser.error("--online-firefox requires an autostart desktop")
        with tempfile.TemporaryDirectory(dir=args.image.parent) as directory:
            disk = Path(directory) / "data.raw"
            subprocess.run([sys.executable, ROOT / "Tools/data-disk.py", "--desktop",
                            "--size-gib", "32", disk], check=True)
            token = secrets.token_hex(12)
            smoke(args, disk, token=token, firefox=True)
            smoke(args, disk, token=token, reopen=True, firefox=True)
    else:
        smoke(args)
