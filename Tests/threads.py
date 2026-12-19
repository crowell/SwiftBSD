"""Cross-link and run FreeBSD libc probes on a disposable FreeBSD image."""
import hashlib
import os
from pathlib import Path
import runpy
import select
import subprocess
import sys
import tarfile
import tempfile
import time


# Fixed guest program names, source files and serial success markers.
FFCLOCK = (("ffclock", "Tests/abi/ffclock.c"),)
NOSIGNAL = (("nosignal", "Tests/nosignal.c"),)
SCTP = (("sctp", "Tests/sctp.c"),)
BIBA = (("biba", "Tests/biba.c"),)
NLM = (("nlm", "Tests/nlm.c"),)
RCTL = (("rctl", "Tests/rctl.c"),)
PROCESSES = (("processes", "Tests/processes.c"),)
THREADS = (("pthread", "Tests/threads.c"),)
SMP = (("smp", "Tests/smp.c"),) + THREADS
IPC = (("rights", "Tests/rights.c"), ("pty", "Tests/pty.c"), ("socketat", "Tests/socketat.c"),
       ("socketpaths", "Tests/socketpaths.c"))
ABI = tuple((p.stem, str(p)) for p in sorted(Path(__file__).with_name("abi").glob("*.c")))


def build(clang, archive, image, probes=THREADS):
    base = runpy.run_path("Tools/pack-base.py")
    if image.suffix != ".img" or image.resolve() == archive.resolve():
        raise SystemExit("Expected a separate test image")
    site = base["site_files"](Path("Config"), archive, image)
    with archive.open("rb") as source, tempfile.TemporaryDirectory(dir=image.parent) as work:
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
        machine = base["ARCHIVES"].get(digest.hexdigest())
        if machine not in (62, 183):
            raise SystemExit("Expected a pinned FreeBSD base.txz")
        cpu = "aarch64" if machine == 183 else "x86_64"
        root = Path(work).resolve()
        # Extract only from the authenticated archive, never the host SDK.
        source.seek(0)
        subprocess.run(["tar", "-xJf", "-", "-C", root, "./usr/include", "./usr/lib",
                        "./lib", "./libexec"], stdin=source, check=True)
        for name, path in probes:
            links = ["-pthread"] if name in ("pthread", "smp", "thrself", "hot", "altstack", "exterr", "sigwait", "rctl") else []
            if name == "sysarch" and machine == 62: links = ["-pthread"]
            if name == "mqueue": links = ["-lrt"]
            # fexecve this same probe after chroot without an ELF interpreter.
            mode = ["-static", "-Wl,-s"] if name == "chroot" else ["-fPIE", "-pie"]
            subprocess.run([clang, f"--target={cpu}-unknown-freebsd15.2", f"--sysroot={root}",
                            "-fuse-ld=lld", *links, *mode, "-Wall", "-Werror",
                            path, "-o", root / (name + "-probe")], check=True)
        source.seek(0)
        with (root / "test.img").open("wb") as output:
            output.write(bytes(base["HEADER"].size))
            nodes = base["payloads"](source, output)
            base["add_site"](nodes, output, site)
            if probes is IPC:
                # Keep scheduled maintenance and atrun out of this disposable
                # fixture. Only the local test jobs may run. The release
                # archive and all installed desktop images remain untouched.
                for path in list(nodes):
                    if path == b"/etc/crontab" or path.startswith((b"/etc/cron.d/", b"/usr/local/etc/cron.d/")):
                        del nodes[path]
            for name, _ in probes:
                program = root / (name + "-probe")
                member = tarfile.TarInfo("./usr/bin/" + program.name)
                member.mode = 0o755
                path = base["absolute"](member.name)
                if path in nodes:
                    raise SystemExit("Test binary would replace a release file")
                data = program.read_bytes()
                output.write(bytes(-output.tell() % 4096))
                nodes[path] = base["Node"](member, output.tell(), len(data))
                output.write(data)
            base["finish"](machine, nodes, output)
        (root / "test.img").replace(image)


LINK_TARGETS = ("/usr/libexec/ypxfr", "/usr/sbin/nfsdumpstate", "/usr/sbin/rpc.yppasswdd",
                "/usr/sbin/rpc.ypupdated", "/usr/sbin/yp_mkdb", "/usr/sbin/yppush")


def verify_links(output):
    # Delimit each trace so a previous program's libc cannot satisfy it.
    data = output.replace(b"\r", b"")
    for path in LINK_TARGETS:
        _, start, data = data.partition(f"LD_TRACE_LOADED_OBJECTS=1 {path} -?\n".encode())
        trace, end, data = data.partition(f"\nlinked-{path}=0\n".encode())
        if not start or not end or b"=> not found" in trace or not any(
                line.strip().startswith(b"libc.so.7 => /lib/libc.so.7 (0x") for line in trace.splitlines()):
            raise SystemExit(f"Missing or incomplete runtime linker trace for {path}")


def run(argv, probes=THREADS, *, workers=0, timeout=180):
    commands = [""]  # Accept /bin/sh at the single-user prompt.
    expected = [b"System halted"]
    extra = f" --threads{workers}" if workers else " enabled" if probes is FFCLOCK else ""
    if probes is SMP:
        cpus = min(4, int(argv[argv.index("-smp") + 1]))
        expected.append(f"smp available={cpus}".encode())
        expected.extend(f"smp file dispatch cpu={cpu} counters=1".encode() for cpu in range(cpus))
        expected.append(b"smp file dispatch passed")
        expected.append(b"smp pipe roundtrip passed")
        expected.append(b"smp shared offset passed")
        expected.append(f"smp pipe dispatch cpu={cpus-1} counters=1 passed".encode())
        if cpus > 1:
            expected.append(b"SMP parallel user threads")
            expected.append(b"SMP independent file dispatch")
            # TCG can execute vCPUs sequentially. Require real overlap on HVF.
            if "hvf" in argv:
                expected.append(b"SMP concurrent mutable file I/O")
    if probes is FFCLOCK:
        expected.append(b"ffclock calibration and shared estimate passed")
    for name, _ in probes:
        commands.extend([f"/usr/bin/{name}-probe{extra}", f"echo {name}-status=$?"])
        marker = f"pthread{workers}" if workers else name
        expected.extend([f"{marker} probe passed".encode(), f"{name}-status=0".encode()])
    if probes is IPC:
        # Run the release rc scripts and Casper's full descriptor transfer.
        # This profile has no NIC and stores /var/log on guest tmpfs.
        commands.extend(["/etc/rc.d/newsyslog onestart", "echo newsyslog-status=$?",
                         "flags=-ss /etc/rc.d/syslogd onestart", "echo syslogd-status=$?",
                         "test -L /dev/log && test -S /dev/log", "echo dev-log-status=$?",
                         "/usr/bin/logger -p user.notice -t swift-ipc local-datagram-check",
                         "for i in 1 2 3 4 5; do grep -q 'swift-ipc.*local-datagram-check' /var/log/messages && break; sleep 1; done",
                         "grep -q 'swift-ipc.*local-datagram-check' /var/log/messages", "echo log-read-status=$?",
                         "if test ! -e /etc/crontab && /sbin/mount -t tmpfs -o mode=0700 tmpfs /var/cron/tabs; then",
                         "printf '%s\\n' '@reboot /bin/echo ipc-run >/tmp/cron.result' "
                         "'@1 /bin/echo ipc-tick >/tmp/cron.tick' | /usr/bin/crontab -",
                         "echo crontab-status=$?",
                         "/etc/rc.d/cron onestart", "echo cron-status=$?",
                         # SIGCHLD interrupts the daemon's initial nanosleep.
                         # Verify it resumes and executes the interval entry.
                         "for i in 1 2 3 4 5; do test -s /tmp/cron.tick && "
                         "grep -q 'CMD.*ipc-tick' /var/log/cron && break; sleep 1; done",
                         "grep -qx ipc-tick /tmp/cron.tick && grep 'CMD.*ipc-tick' /var/log/cron",
                         "echo cron-periodic=$?",
                         "grep -qx ipc-run /tmp/cron.result && grep 'CMD.*ipc-run' /var/log/cron",
                         "echo cron-job=$?", "/etc/rc.d/cron onestop", "echo cron-stop=$?",
                         "/usr/bin/crontab -fr && /sbin/umount /var/cron/tabs", "echo cron-cleanup=$?", "fi",
                         "/etc/rc.d/syslogd onestop", "echo syslogd-stop=$?"])
        expected.extend([b"newsyslog-status=0", b"syslogd-status=0", b"dev-log-status=0",
                         b"log-read-status=0", b"syslogd-stop=0", b"crontab-status=0", b"cron-status=0",
                         b"cron-job=0", b"cron-periodic=0", b"cron-stop=0", b"cron-cleanup=0"])
    # Exercise real PT_INTERP placement for the six largest release ELF
    # layouts. Trace library resolution without starting any RPC services.
    if probes is ABI:
        # The portable probe permits CPUs without BTI. QEMU's AArch64
        # max CPU must enforce it even before rtld sees HWCAP2_BTI.
        if any(a.startswith("virt,") for a in argv) and any(
                a == "-cpu" and b == "max" for a, b in zip(argv, argv[1:])):
            expected.append(b"guarded branch enforcement 1, SVE vector bytes 0")
        commands.extend(["/sbin/kldstat -v", "echo kldstat-status=$?",
                         "/sbin/kldstat -m swiftbsd/pty", "echo modstat-status=$?"])
        expected.extend([b"kldstat-status=0", b"modstat-status=0"])
        commands.extend(["/sbin/swapon /dev/md1", "echo swapon-status=$?",
                         "/usr/sbin/swapinfo -k", "echo swapinfo-status=$?",
                         "/sbin/swapoff /dev/md1", "echo swapoff-status=$?"])
        expected.extend([b"swapon-status=0", b"swapinfo-status=0", b"swapoff-status=0"])
        commands.extend(["/usr/bin/nfsstat -z", "echo nfsstat-status=$?"])
        expected.extend([b"nfsstat-status=0", b"Rpc Counts:", b"Server Info:"])
        for path in LINK_TARGETS:
            commands.extend([f"LD_TRACE_LOADED_OBJECTS=1 {path} -?", f"echo linked-{path}=$?"])
            expected.append(f"linked-{path}=0".encode())
    if probes is BIBA:
        # Independent stock tools exercise process inheritance across
        # exec and shared label state between different callers.
        commands.extend(["/usr/sbin/setpmac biba/10 /usr/sbin/getpmac -l biba",
                         "echo biba-exec=$?", "echo test >/tmp/graded",
                         "/usr/sbin/setfmac biba/15:2+1 /tmp/graded",
                         "echo biba-file=$?", "/usr/sbin/getfmac -l biba /tmp/graded"])
        expected.extend([b"biba/10(low-high)", b"biba-exec=0", b"biba-file=0",
                         b"/tmp/graded: biba/15:1+2"])
    if probes is RCTL:
        # Target the shell to check rules set and read by separate rctl(8)
        # processes, including inheritance by subsequently forked commands.
        commands.extend(["/usr/bin/rctl -a process:$$:nthr:deny=2",
                         "echo rctl-add=$?", "/usr/bin/rctl -l process:$$",
                         "echo rctl-list=$?", "/usr/bin/rctl -u process:$$",
                         "echo rctl-usage=$?", "/usr/bin/rctl -r process:$$",
                         "echo rctl-remove=$?"])
        expected.extend([b"rctl-add=0", b"rctl-list=0", b"rctl-usage=0",
                         b"nthr=1", b"rctl-remove=0"])
    commands.append("/sbin/reboot -pq")
    script = ("\n".join(commands) + "\n").encode("ascii")
    output = bytearray()
    sent = login = False
    deadline = time.monotonic() + timeout
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as guest:
        try:
            while time.monotonic() < deadline:
                if not select.select([guest.stdout], [], [], 1)[0]:
                    continue
                block = os.read(guest.stdout.fileno(), 4096)
                if not block:
                    break
                sys.stdout.buffer.write(block)
                sys.stdout.buffer.flush()
                output.extend(block)
                if len(output) > 1 << 20 or b"FAIL " in output:
                    raise SystemExit("Guest reported failure or exceeded output limit")
                if not login and b"login: " in output:
                    guest.stdin.write(b"root\r")
                    guest.stdin.flush()
                    login = True
                if not sent and (b"RETURN for /bin/sh:" in output or
                                 (login and b"root@swiftbsd:~ # " in output)):
                    guest.stdin.write(script)
                    guest.stdin.flush()
                    sent = True
            else:
                raise SystemExit("Timed out running guest probes")
            code = guest.wait(timeout=2)
        finally:
            if guest.poll() is None:
                guest.kill()
    lines = output.splitlines()
    missing = [marker.decode() for marker in expected if marker not in lines]
    if probes is SMP:
        for kind in ("mutable", "rings"):
            prefix = f"smp {kind} workers={cpus} rounds=128 elapsed-us=".encode()
            times = [line[len(prefix):] for line in lines if line.startswith(prefix)]
            if len(times) != 1 or not times[0].isdigit() or int(times[0]) == 0:
                missing.append(f"valid {kind} timing")
    if probes is RCTL and not any(line.startswith(b"process:") and
                                  line.endswith(b":nthr:deny=2") for line in lines):
        raise SystemExit("Missing thread limit in rctl output")
    if probes is ABI:
        listing = output.replace(b"\r", b"").partition(b"/sbin/kldstat -v\n")[2]
        verbose, _, rest = listing.partition(b"\nkldstat-status=0\n")
        module = rest.partition(b"/sbin/kldstat -m swiftbsd/pty\n")[2].partition(b"\nmodstat-status=0\n")[0]
        if (b"Contains modules:" not in verbose or b"swiftbsd/pty" not in verbose or
                not any(line.split() == [b"1", b"1", b"swiftbsd/pty"] for line in module.splitlines())):
            raise SystemExit("Missing kernel or built-in driver in kldstat output")
        if not any(line.split() == [b"/dev/md1", b"14336", b"0", b"14336", b"0%"] for line in lines):
            raise SystemExit("swapinfo did not report the empty memory disk")
        verify_links(output)
    if code or not sent or missing:
        raise SystemExit(f"Guest checks failed (QEMU status {code}, missing {missing})")
    return bytes(output)


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    workers = {"run-threads80": 80, "run-threads256": 256}.get(command, 0)
    action, _, suite = ("run" if workers else command).partition("-")
    probes = {"": THREADS, "smp": SMP, "processes": PROCESSES, "ipc": IPC, "abi": ABI, "rctl": RCTL, "biba": BIBA, "nlm": NLM,
              "ffclock": FFCLOCK, "sctp": SCTP, "nosignal": NOSIGNAL}.get(suite)
    if not probes or any(not name.isascii() or not name.isalnum() for name, _ in probes):
        raise SystemExit("Expected a known nonempty suite with alphanumeric probe names")
    if len(sys.argv) == 5 and action == "build":
        build(sys.argv[2], Path(sys.argv[3]), Path(sys.argv[4]), probes)
    elif len(sys.argv) >= 3 and action == "run":
        run(sys.argv[2:], probes, workers=workers)
    else:
        raise SystemExit("usage: threads.py build[-smp|-processes|-ipc|-abi|-biba|-rctl|-sctp|-nosignal|-nlm] CLANG BASE.txz TEST.img | run[-smp|-processes|-ipc|-abi|-biba|-rctl|-ffclock|-sctp|-nosignal|-nlm|-threads80|-threads256] QEMU [flags...]")
