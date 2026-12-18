"""Boot a read-only EFI system disk and start FreeBSD Xorg and Xfce."""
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
from smoke import Console, Session, start_xorg
from session import prepare, launch, open_desktop_apps, visible, wait_for_focus, windows


def command(args, work, disk=None, *, interactive=False, online=False):
    disk = disk or work / "data.raw"
    if any("," in str(path) for path in (args.image, args.code, args.variables, work, disk)):
        raise ValueError("QEMU drive paths cannot contain commas")
    profile = [] if args.system else ["--desktop", "--size-gib", "4"]
    subprocess.run([sys.executable, ROOT / "Tools/data-disk.py", *profile, disk], check=True)
    display_mode = [] if interactive else ["-display", "none"]
    control = (["-serial", "stdio"] if args.system or interactive else
               ["-qmp", "stdio", "-serial", "pipe:" + str(work / "uart")])
    net = "user,id=net0" if interactive or online else "user,id=net0,restrict=on"
    if args.arm64:
        hvf = args.accel == "hvf"
        machine = "virt,gic-version=3,acpi=off" if hvf else "virt,gic-version=2,acpi=off"
        serial = "SwiftBSD-data" if args.system else "SwiftBSD-pkg3"
        display = [] if args.system else ["-device", "virtio-keyboard-device", "-device", "virtio-tablet-device",
                                          "-device", "ramfb"]
        return [args.qemu, "-machine", machine, "-nodefaults", "-cpu", "host" if hvf else "max",
                "-accel", args.accel, "-m", "3G" if args.system else "7G", "-smp", "1",
                *display_mode, "-monitor", "none", *control, "-no-reboot",
                "-bios", args.code, "-global", "virtio-mmio.force-legacy=true",
                "-drive", f"if=none,id=boot,format=raw,readonly=on,file={args.image}",
                "-device", "virtio-blk-pci,drive=boot,bootindex=1",
                "-drive", f"if=none,id=storage,format=raw,file={disk}",
                "-device", f"virtio-blk-device,drive=storage,serial={serial}",
                "-netdev", net, "-device", "virtio-net-device,netdev=net0",
                "-device", "virtio-rng-device", *display]
    return [args.qemu, "-machine", "pc,max-ram-below-4g=3G", "-nodefaults", "-cpu", "max,-avx,-fsgsbase",
            "-accel", "tcg", "-m", "6G", "-smp", "1", *display_mode, "-monitor", "none",
            *control, "-no-reboot",
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.code}",
            "-drive", f"if=pflash,unit=1,format={args.format},snapshot=on,file={args.variables}",
            "-drive", f"if=none,id=boot,format=raw,readonly=on,file={args.image}",
            "-device", "virtio-blk-pci,drive=boot,bootindex=1,addr=0x07",
            "-drive", f"if=none,id=storage,format=raw,file={disk}",
            "-device", "virtio-blk-pci,disable-modern=on,addr=0x05,drive=storage,serial=SwiftBSD-pkg3",
            "-netdev", net,
            "-device", "virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0", "-device", "ramfb"]


def focus_terminal(console, work):
    # The automatic session has its own login environment. A pkg invocation
    # from the serial shell cannot verify what an Xfce user will see.
    pattern = rb'(0x[0-9a-f]+) "Terminal": \("xfce4-terminal" "Xfce4-terminal"\)'
    tree = windows(console, work, lambda tree: re.search(pattern, tree), "desktop terminal")
    window = re.search(pattern, tree).group(1)
    console.session.click(727, 685)
    wait_for_focus(console, window)


def check_terminal(console, work, token):
    focus_terminal(console, work)
    script = f"/tmp/boot-check-{token}"
    marker = f".boot-check-{token}"
    console.run(f"""cat >{script} <<'EOF'
set -Ce
test "$HOME" = /data/home
test "$PWD" = "$HOME"
test "$PKG_CONFIG_FILE" = /packages/online.conf
pkg -vv | grep -q /usr/share/keys/pkg
echo {token} >{marker}
EOF""", quiet=True)
    console.session.type("sh " + script + "\r")
    console.run(f"i=0; while ! test -s /data/home/{marker} && test $i -lt 20; "
                f'do i=$((i+1)); sleep 1; done; test "$(cat /data/home/{marker})" = {token}')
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
        argv = command(args, work, disk, online=firefox and not reopen)
        if args.system:
            subprocess.run([sys.executable, ROOT / "Tests/boot.py", "--system", *argv], check=True)
            return
        reader, sender = fifo("uart.out"), fifo("uart.in")
        start = time.monotonic()
        guest = stack.enter_context(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(guest.kill)
        session = Session(guest, work, work / "console.log")
        if firefox:
            session.deadline = start + 2400
        console = Console(session, reader, sender, start)
        try:
            if not console.until(b"login: ", timeout=100):
                raise TimeoutError("firmware did not reach login")
            print(f"UEFI login after {time.monotonic() - start:.2f} s")
            for line in (b"SwiftBSD: UEFI ARM64" if args.arm64 else b"SwiftBSD: UEFI x64", b"FreeBSD base mounted read-only",
                         b"Mounted /data on virtio-blk", b"IPv4 online", b"Mounting late filesystems:"):
                if line not in console.log:
                    raise RuntimeError(f"missing boot marker {line!r}")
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
                console.run(f'test "$(cat {marker})" = {token} && rm {marker}')
            if args.autostart:
                console.run("test -S /dev/log && logger -p user.notice -t swiftbsd-test rc-logging")
                console.run("for i in 1 2 3; do grep -q 'swiftbsd-test.*rc-logging' /var/log/messages "
                            "&& break; sleep 1; done; grep -q 'swiftbsd-test.*rc-logging' /var/log/messages")
            if args.cron:
                check_cron(console, reopen)
            # Test a normal login before adding launcher environment variables.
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
                    check_terminal(console, work, token)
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
            console.send("/sbin/reboot -pq")
            console.until(b"System halted")
            if guest.wait(timeout=10):
                raise RuntimeError("QEMU exited with an error")
            print("PASS UEFI package disk, FreeBSD login and Xfce")
        except Exception:
            print(console.log[-3000:].decode("utf-8", "replace"), file=sys.stderr)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arm64", action="store_true")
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
    if args.online_firefox:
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
