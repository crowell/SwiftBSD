"""Test the native /rescue image and Swift dashboard on QEMU or USB."""
import argparse
import http.client
import json
import re
from pathlib import Path
import secrets
import time

from user_m import exchange, guest_prompt, match, upload
from xiao_upload import PROMPT, serial_console
from web_m import BOARD, DASHBOARD, qemu

APPLETS = b"[ basename cat cp cut dirname echo expr false grep head hexdump ls printf pwd rev rm sed sh sort tail test tr true uniq wc".split()


def status(command, stages, code):
    result = command(b"native stats")
    # A queued Ctrl-C can cancel a task before it reaches its first SVC.
    calls = rb"\d+" if code == 130 else rb"[1-9]\d*"
    match(rb"ARM Thumb-2 stages %d pid [1-9]\d* exit %d calls %s time \d+ ms" %
          (stages, code, calls), result)
    return result.decode()


def check_programs(command, size):
    match(re.escape(b"\r\n".join(APPLETS)), command(b"rescue --list"))
    match(re.escape(b"\r\n".join(sorted(APPLETS + [b"rescue"]))), command(b"rescue ls /rescue"))
    match(b"rescue", command(b"ls / | grep -x rescue"))
    match(b"/", command(b"/rescue/pwd"))
    match(b"/", command(b"run /rescue/pwd"))
    match(b"bin  dev  flash  proc  rescue  tmp", command(b"ls /"))
    match(b"rescue: cannot open output", command(b"echo nope > /rescue/cat"))
    match(b"temp", command(b"basename /tmp/temp.txt .txt"))
    match(b"/tmp", command(b"dirname /tmp/temp.txt"))
    for name, result in [(b"true", 0), (b"false", 1), (b"grep -q text /dev/null", 1)]:
        match(b"", command(name))
        status(command, 1, result)
    match(b"oops: no such rescue utility", command(b"rescue oops"))
    status(command, 1, 127)
    match(rb"\s*3", command(b"echo one two three | grep two | wc -w"))
    print("echo | grep | wc passed,", status(command, 3, 0), flush=True)
    match(b"ateB", command(b'echo "alpha:Beta" | cut -d: -f2 | rev'))
    match(rb"\s*1\t\s*1\tfoo", command(b"echo foo | cat -n | cat -n"))
    match(rb"\s*%d" % size, command(b"cat /rescue/rescue | wc -c"))
    print(f"cat /rescue/rescue | wc -c returned {size},", status(command, 2, 0), flush=True)
    match(rb"\s*%d" % size, command(b"/rescue/wc -c < /rescue/echo"))
    print(f"One {size}-byte ARM ELF, both dispatch modes and private state passed", flush=True)
    # Exceed both ring buffers and close the infinite input early.
    match(rb"\s*18948", command(b"cat /dev/zero | head -c 18948 | wc -c"))
    print("18,948 bytes through two pipes,", status(command, 3, 0), flush=True)

    path = b"/tmp/n" + secrets.token_hex(4).encode()
    other = path + b"b"
    match(b"", command(b"echo 'a | b' > " + path))
    try:
        match(b"", command(b'echo "a | b" >> ' + path))
        match(b"", command(b"cp " + path + b" " + other))
        match(rb"\s*2 a \| b", command(b"uniq -c < " + other))
        match(rb"a \| b", command(b"head -n 1 " + path))
        match(path[5:], command(b"rescue ls /tmp | grep -x " + path[5:]))
        match(b"rescue: unknown utility", command(b"echo x | missing > " + path))
        match(b"rescue: syntax error", command(b"echo x || cat"))
        match(b"rescue: command limit", command(b"echo x | cat | cat | cat"))
        match(rb"\s*2", command(b"wc -l < " + path))
    finally:
        match(b"", command(b"rescue rm -f " + path + b" " + other))
    match(b"rescue: cannot open input", command(b"wc < " + path))
    print("Base utilities, RAM redirection, copy, unlink and error handling passed", flush=True)


def request(host, port, path):
    deadline = time.monotonic() + (30 if host == BOARD else 8)
    while True:
        conn = http.client.HTTPConnection(host, port, timeout=5)
        try:
            conn.request("GET", path)
            response = conn.getresponse()
            if response.status != 200:
                raise RuntimeError(f"HTTP {path} failed with {response.status}")
            return response.read(32769)
        except (OSError, http.client.HTTPException):
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.3)
        finally:
            conn.close()


def interactive(command, fd, host, port):
    command(b"web start")
    line = b"rescue cat | grep blue | wc -l"
    match(b"", guest_prompt(fd, line + b"\r", line + b"\r\n"))
    try:
        if request(host, port, "/") != DASHBOARD.read_bytes():
            raise RuntimeError("dashboard does not match this build")
        tasks = json.loads(request(host, port, "/api/status"))["tasks"]
        pids = {t["pid"] for t in tasks if t["name"] == "rescue"}
        if len(pids) != 3 or not any(t["name"] == "httpd" for t in tasks):
            raise RuntimeError(f"expected three rescue PIDs and httpd, got {tasks}")
    except Exception:
        guest_prompt(fd, b"\x03", PROMPT)
        raise
    match(rb"blue\r\nred\r\nblue\r\n\s*2\r\n",
          guest_prompt(fd, b"blue\rred\rblue\r\x04", PROMPT))
    status(command, 3, 0)
    match(rb"cat \| wc\r\n\^C\r\n", guest_prompt(fd, b"cat | wc\r\x03", PROMPT))
    status(command, 2, 130)
    match(b"recovered", command(b"rescue echo recovered"))
    tasks = json.loads(request(host, port, "/api/status"))["tasks"]
    if any(t["name"] == "rescue" for t in tasks):
        raise RuntimeError(f"rescue process still active: {tasks}")
    print("Three native PIDs alongside Swift httpd, Ctrl-D, Ctrl-C and cleanup passed", flush=True)


SHELL = b"rescue$ "


def shell(command, fd, host, port):
    """Run unchanged over USB CDC and QEMU. Write only unique RAM files."""
    def ask(text, expected=b"", prompt=SHELL):
        answer = guest_prompt(fd, text+b"\r", prompt)
        echo = text+b"\r\n"
        if not answer.startswith(echo):
            raise RuntimeError(f"missing shell echo: {answer!r}")
        output = answer[len(echo):]
        match(expected, output[:-2] if output.endswith(b"\r\n") else output)

    match(b"42", command(b"sh -c 'expr 6 \\* 7'"))
    match(b"safe", command(b"rescue sh -c 'false && echo bad || echo safe'"))
    match(b"", command(b"sh -c 'exit 37'"))
    status(command, 1, 37)
    match(b"sh: syntax error", command(b"sh -c 'echo bad; echo oops || ;'"))
    status(command, 1, 2)
    ask(b"/rescue/sh")
    ask(b"cd /tmp")
    ask(b"pwd", b"/tmp")
    ask(b"n=$(expr 40 + 2); echo \"$n\"", b"42")
    ask(b"false; echo $?", b"1")
    ask(b"v='a | b'; echo \"$v\"", rb"a \| b")
    ask(b"if [ \"$n\" -eq 42 ]; then", prompt=b"> ")
    ask(b"for c in red blue; do echo $c; done", prompt=b"> ")
    ask(b"else echo no; fi", b"red\r\nblue")
    ask(b"x=0; while test $x -lt 3; do x=$(expr $x + 1); done; echo $x", b"3")
    ask(b"until [ $x = 4 ]; do x=4; done; echo $x", b"4")
    ask(b"printf 'Zulu\\nalpha\\nAlpha\\n' | tr A-Z a-z | sort -u", b"alpha\r\nzulu")
    ask(b"printf 'A\\000BC\\n' | hexdump -C", rb"00000000  41 00 42 43 0a +\|A.BC.\|\r\n00000005")
    ask(b"printf '31\\n12\\n23\\n' | sort -n | tail -n 2", b"23\r\n31")
    ask(b"printf 'up\\ndown\\n' | sed -n '2s/^/go /p'", b"go down")
    ask(b"printf 'xyyzz' | tr -s yz", b"xyz")
    ask(b"echo $(printf 'red\\nblue\\n' | grep blue)", b"blue")
    print("Interactive sh, variables, loops, conditionals, substitution and eight new utilities passed", flush=True)

    path = b"s" + secrets.token_hex(4).encode()
    name = path+b".sh"
    ask(b"echo 'n=9; echo $1 $n; cd /' > "+name)
    ask(b"echo "+path+b"*", name)
    ask(b"test -f "+name+b" && echo found", b"found")
    ask(b"cp "+name+b" ./"+name, rb"cp: .*identical.*")
    ask(b"sh "+name+b" ok", b"ok 9")
    ask(b"echo $PWD $n", b"/tmp 42")
    ask(b". ./"+name+b" sourced", b"sourced 9")
    ask(b"echo $PWD $n", b"/ 9")
    ask(b"cd -", b"/tmp")
    ask(b"rm "+name)
    match(b"", guest_prompt(fd, b"read input\r", b"read input\r\n"))
    match(b"reply\r\n", guest_prompt(fd, b"reply\r", SHELL))
    ask(b"echo $input", b"reply")
    ask(b"echo recall", b"recall")
    match(b"echo recall\r\nrecall\r\n", guest_prompt(fd, b"\x1b[A\r", SHELL))
    ask(b"nosuchcmd", b"nosuchcmd: not found")
    ask(b"echo $?", b"127")
    print("Script arguments, sourcing, relative paths, globbing and history passed", flush=True)

    # Four protected rescue PIDs plus httpd fill all available task slots.
    cmd = b"cat | tr a-z A-Z | grep BLUE"
    match(b"", guest_prompt(fd, cmd+b"\r",cmd+b"\r\n"))
    try:
        deadline = time.monotonic()+5
        while True:
            tasks = json.loads(request(host, port, "/api/status"))["tasks"]
            if len({t["pid"] for t in tasks if t["name"] == "rescue"}) == 4:
                break
            if time.monotonic() >= deadline:
                raise RuntimeError(f"expected sh plus a pipeline, got {tasks}")
            time.sleep(0.05)
    finally:
        match(rb"\^C\r\n", guest_prompt(fd,b"\x03",SHELL))
    ask(b"echo $? $n",b"130 9")
    match(rb"\r\n", guest_prompt(fd,b"\x04",PROMPT))
    status(command,1,0)
    command(b"rescue echo recovered")
    print("Three children alongside sh and Swift httpd, Ctrl-C recovery and Ctrl-D passed", flush=True)


def simulation(link, host, port):
    def command(line, expected=None):
        reply = exchange(link.fileno(), line)
        if expected is not None and reply != expected:
            raise RuntimeError(f"{line!r} returned {reply!r}, expected {expected!r}")
        return reply

    check_programs(command, size)
    interactive(command, link.fileno(), host, port)
    shell(command, link.fileno(), host, port)
    # The built-in-only loop must poll for cancellation even without children.
    match(b"sh\r\n", guest_prompt(link.fileno(), b"sh\r", SHELL))
    loop = b"while :; do :; done"
    match(b"", guest_prompt(link.fileno(), loop+b"\r", loop+b"\r\n"))
    time.sleep(0.05)
    match(rb"\^C\r\n", guest_prompt(link.fileno(), b"\x03", SHELL))
    match(rb"echo \$\?\r\n130\r\n", guest_prompt(link.fileno(), b"echo $?\r", SHELL))
    match(b"exit\r\n", guest_prompt(link.fileno(), b"exit\r", PROMPT))
    command(b"web stop")
    # Only format disposable QEMU NOR. Exercise read-only mounting and aliases.
    command(b"fs format CONFIRM", b"fs: formatted")
    upload(command, "/flash/note", b"QEMU flash\n")
    upload(command, "/flash/script", b'#!/rescue/sh\nfor x in red blue; do echo $x; done\n')
    command(b"reboot")
    command(b"rescue ls /flash", b"note\r\nscript")
    command(b"sh /flash/script", b"red\r\nblue")
    command(b"cat /flash/note | rev", b"hsalf UMEQ")
    command(b"echo changed > /flash/note", b"rescue: cannot open output")
    command(b"rescue cat /flash/note", b"QEMU flash")
    print("Native utilities read emulated flash after reboot")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path, default=Path(".build/swiftbsd-m-native/bsd/rescue.elf"))
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--port", help="USB serial port (leaves web running)")
    mode.add_argument("--qemu", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    size = args.image.stat().st_size
    if args.port:
        with serial_console(args.port) as (command, fd):
            check_programs(command, size)
            interactive(command, fd, BOARD, 80)
            shell(command, fd, BOARD, 80)
        print(f"SwiftBSD-M USB native rescue passed. Open http://{BOARD}/")
    else:
        qemu(args.qemu, simulation)
