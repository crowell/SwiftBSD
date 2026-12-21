# Native FreeBSD utilities on Cortex-M4

The optional `swiftbsd-m-native` build puts 16 commands in one ARM ELF
called `/rescue/rescue`. The Swift shell starts each utility as an
unprivileged process. These commands run directly on the CPU. The
[2.11BSD build](SwiftBSD-M-211.md) remains available separately for the
original PDP-11 binaries and the Bourne shell.

## Try it in QEMU

Use the [SwiftBSD-M toolchain](SwiftBSD-M.md) from the repository root.
The first command runs the host and Cortex-M4 tests and builds a XIAO
UF2. The second opens the interactive shell with Ethernet forwarding.

```sh
make -j4 check-swiftbsd-m-native
make swiftbsd-m-native-web
```

At the `swiftbsd-m#` prompt, try these commands one line at a time.

```sh
rescue --list
ls /rescue
rescue wc -c /rescue/rescue
/rescue/echo hello from Cortex-M4
echo one two three | grep two | wc -w
native stats
echo 'color:blue' > /tmp/colors
echo 'color:blue' >> /tmp/colors
cut -d: -f2 < /tmp/colors | uniq -c
cp /tmp/colors /tmp/copy
rescue rm /tmp/copy /tmp/colors
web start
cat | grep blue | wc -l
```

While the last pipeline waits for input, open the
[QEMU dashboard](http://127.0.0.1:8080/). Look for three different
`rescue` PIDs alongside `httpd`. Type `blue`, `red` and `blue` on separate
lines. Press Ctrl-D on an empty line. The result should be `2`. Ctrl-C
cancels a foreground pipeline. Ctrl-A then X closes QEMU.

`native stats` reports the stage count, last PID, exit status, SVC count
and elapsed milliseconds of the most recent native command. Time includes
waiting for input. Try `cat /dev/zero | head -c 18948 | wc -c` to exercise
two bounded pipes and an early reader exit.

## Install on the XIAO

Both the standard and Sense boards use the same image. Follow the
[USB-C and bootloader checks](SwiftBSD-M.md) first. Back up the current
application, close the serial terminal and double-tap reset. Copy the
UF2 once the drive mounts. This replaces the application and clears RAM
files. External flash is preserved.

```sh
make swiftbsd-m-native
cp -X .build/swiftbsd-m-native/swiftbsd-m.uf2 /Volumes/XIAO-SENSE/
```

Once the heartbeat resumes, substitute the board's current serial port.

```sh
python3 -B Tests/native_m.py --port /dev/cu.usbmodem101
screen /dev/cu.usbmodem101 115200
```

The test uses temporary RAM files, checks console input and all 16
utilities, and leaves the [USB dashboard](http://192.168.7.2/) running.
It does not format the board or start any sensors. Only the test running
against a newly launched QEMU instance formats emulated flash.

## Commands and limits

`rescue wc`, `/rescue/wc`, `run /rescue/wc` and `wc` all select the same
entry point. The dispatcher uses the final component of `argv[0]` or the
first argument to `rescue`. The original shell keeps its plain `echo`,
`ls`, `rm` and `cat PATH` forms, including bare filenames on flash.
Use `rescue NAME` to select the native utility unambiguously. A pipeline
or redirection beginning with a utility name selects native execution.

| Commands | Scope |
| --- | --- |
| `cat`, `echo`, `head`, `wc` | Stream bytes, lines or words. Use `head -c` for a byte limit. |
| `grep`, `cut`, `rev`, `uniq` | Byte-oriented filters with a 1,024-byte line limit including newline. `grep` matches literal strings. |
| `basename`, `dirname`, `pwd` | Path manipulation with a fixed working directory of `/`. |
| `ls`, `cp`, `rm` | One-column listings, single-file copies and nonrecursive removal. Use absolute paths and `/tmp` for writable files. |
| `true`, `false` | Return status 0 or 1. |

The parser supports single and double quotes, backslash escapes, up to
three stages, input on the first stage (`<`) and output on the last
(`>` or `>>`). Each command line is at most 96 bytes. Each stage has up
to 16 arguments including its name. There is no globbing, variable
expansion, backgrounding of pipelines or POSIX shell scripting. This
target uses the SwiftBSD-M ABI. It cannot load stock FreeBSD executables.

## Implementation

The [sources](../Userland/SwiftBSD-M/bsd/) include 15 adapted FreeBSD
utilities, a one-column `ls` written for SwiftBSD-M and a freestanding
C library. The [notices](../Userland/SwiftBSD-M/bsd/NOTICES) identify
the upstream revision and source paths. Include the generated
`rescue.NOTICES` alongside any redistributed native firmware or ELF.
Building this target requires no FreeBSD source checkout or binary downloads.

The build links one Thumb-2 ELF at flash address `0x40000` and checks its
load segments before embedding it. The VFS exposes the same read-only
file under each name. Clang's `-frwpi` uses R9 for the writable data base.
PendSV preserves R9 and remaps the MPU for each stage. Each stage has
4 KiB of private writable data and an 8 KiB stack region with its lowest
1 KiB disabled. The shell lends the 24 KiB upload buffer to the stacks
until the pipeline finishes. Each pipe holds 512 bytes. Blocked readers
and writers resume as data or space becomes available.

Finish any upload and stop other loaded user jobs before starting a
pipeline. The built-in Swift HTTP server can run concurrently. Bluetooth
must be off for SVC dispatch on the XIAO. The normal `swiftbsd-m` build
continues to omit both optional userlands.
