# Native shell and FreeBSD utilities on Cortex-M4

The optional `swiftbsd-m-native` build includes a Bourne-style shell
and 24 utilities. The command `[` is an alias for `test`. One Thumb-2 ELF
in flash supplies all 26 names under `/rescue`. Each runs directly on the
CPU as an unprivileged process.

SwiftBSD-M implements its own `sh` against the microcontroller's system
calls. It supports a subset of Bourne shell syntax. For the original
PDP-11 binaries including the historical Bourne shell, see the
[2.11BSD target](SwiftBSD-M-211.md).

## Enter the shell

From the `swiftbsd-m#` prompt, start the dashboard if desired, then type
`sh`. The commands `/rescue/sh` and `rescue sh` also open the shell.

```sh
web start
sh
```

At `rescue$`, try the following commands. Enter them one line at a time.
The files in `/tmp` are in RAM and disappear on reset.

```sh
help
rescue --list
cd /tmp
printf '31\n12\n23\n' > numbers
sort -n numbers | tail -n 2 | sed 's/^/item /'
answer=$(expr 6 \* 7)
if [ "$answer" -eq 42 ]; then echo "answer = $answer"; fi
for c in red blue; do echo "$c" | tr a-z A-Z; done
head -c 16 /rescue/sh | hexdump -C
rm numbers
```

Use Up and Down or Ctrl-P and Ctrl-N to recall the last four short
commands. Backspace deletes a character and Ctrl-U clears the line.
The continuation prompt `> ` means the shell needs more input. Ctrl-C
cancels a foreground command or loop. Type `exit` or press Ctrl-D on
an empty line to return to `swiftbsd-m#` for board commands such as
`web status`, `led`, `ble` and `native stats`.

## Run a script

From `rescue$`, save a script and pass it a positional argument.

```sh
cd /tmp
echo 'for i in one two; do echo "$1 $i"; done' > demo.sh
sh demo.sh hello
rm demo.sh
```

At the interactive prompt, `sh file [args]` runs with fresh variables
and restores the caller's directory. Use `. file` to keep changes to
variables and the working directory. These forms must appear on their
own command line. The shell reuses its parser and input buffers for
this purpose. Scripts cannot recursively start more shells.

At the Swift console, `sh -c 'echo hello | wc -w'`, `sh /tmp/demo.sh`
and `sh < /tmp/demo.sh` work directly if the input file exists. Use
`sh /flash/name` to read a previously installed script from a mounted
[flash volume](SwiftBSD-M-storage.md). The shell only writes ordinary
files under `/tmp`.

## Try it in QEMU

Use the [SwiftBSD-M toolchain](SwiftBSD-M.md) from the repository root.
The first command runs the host and Cortex-M4 tests and builds a XIAO
UF2. The second opens the interactive console with Ethernet forwarding.

```sh
make -j4 check-swiftbsd-m-native
make swiftbsd-m-native-web
```

Type `web start`, then `sh`, then `cat | grep blue | wc -l`. While the
pipeline waits, open the [QEMU dashboard](http://127.0.0.1:8080/).
The four `rescue` PIDs belong to the shell and its three children.
Type `blue`, `red` and `blue` on separate lines. Press Ctrl-D on an
empty line. The result should be `2`. Ctrl-A then X closes QEMU.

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

The test uses uniquely named RAM files and leaves the
[USB dashboard](http://192.168.7.2/) running. It does not format the
board or start sensors. The QEMU test also installs a script on its
disposable emulated flash volume and runs it after a simulated reboot.

## Commands and limits

At `swiftbsd-m#`, `rescue wc`, `/rescue/wc`, `run /rescue/wc` and `wc`
select the same entry point. The Swift console retains its plain
`echo`, `ls`, `rm` and `cat PATH` forms. Inside `sh` those names always
select the native utilities. A command run directly from the Swift
console has a 96-byte input limit. Its `native stats` reports the last
invocation's stage count, final PID, exit code, syscall count and elapsed
milliseconds. For an interactive shell this includes waiting for input.

| Commands | Scope |
| --- | --- |
| `cat`, `echo`, `head`, `wc` | Stream bytes, lines and words. Use `head -c` to limit bytes. |
| `grep`, `cut`, `rev`, `uniq` | Byte-oriented filters with a 1,024-byte line limit including newline. `grep` matches literal strings. |
| `sed` | `-n`, `-e`, addresses and ranges, `p d q = s`, anchors, dot, brackets and star. Up to 12 commands and 1,024-byte lines. No capture groups or backreferences. |
| `sort`, `tail` | `sort -bfnrsu` with up to 256 records and 3,072 data bytes. `tail -n` and `-c` retain at most 4,096 bytes from the end. `+N` streams from the start. |
| `tr`, `printf`, `hexdump` | Byte sets, ASCII classes, escapes, string and integer formatting, binary dumps including `-C`, `-s` and `-n`. |
| `expr`, `test`, `[` | Checked 32-bit arithmetic, comparison, Boolean and file tests. Quote or escape `*` in `expr`. No regex operator, file ownership or time predicates. |
| `basename`, `dirname`, `pwd`, `ls`, `cp`, `rm` | Relative paths, lexical `.` and `..`, one-column listings, single-file copies and nonrecursive removal. |
| `true`, `false` | Return status 0 or 1. |

The shell supports single and double quotes, escapes, assignments,
`$name`, `${name}`, `$?`, `$$`, `$#`, `$0` through `$9`, one level of
`$(pipeline)`, and filename expansion in the final component. Use
`;`, `&&`, `||`, `!`, `if/elif/else`, `for … in`, `while` and `until`.
Use `<` on the first stage and `>` or `>>` on the last. Built-ins include
`cd`, `read name`, `set` to list variables, `unset`, `:`, `help` and `exit`.
Built-ins that change shell state run as standalone commands.

Limits include three pipeline stages, 16 arguments per stage including
the name, 512 bytes of packed argument strings per pipeline, 255 bytes
of substitution output, 1,024 bytes of variable storage, four levels of
compound statements and 2,048 bytes per script. The terminal queues
512 bytes and remembers commands of up to 160 bytes. The shell does
not provide POSIX job control, functions, here-documents, arithmetic
expansion, or stock FreeBSD binary compatibility.

## Implementation

The [sources](../Userland/SwiftBSD-M/bsd/) include 23 adapted FreeBSD
utilities, an original shell and one-column `ls`, and a freestanding C
library. The [notices](../Userland/SwiftBSD-M/bsd/NOTICES) identify the
upstream revision and source paths. Include the generated
`rescue.NOTICES` alongside redistributed native firmware or ELF files.
Building this target requires no FreeBSD checkout or binary downloads.

The linker places one Thumb-2 ELF at `0x40000`. Its segments are checked
before embedding it in the firmware. The VFS exposes the ELF under each
name. Clang's `-frwpi` uses R9 as the writable data base. PendSV preserves
R9 and remaps the MPU for each process. Each gets 4 KiB of private data.
The shell gets a 16 KiB stack region and its three children borrow the
24 KiB upload buffer as three 8 KiB stack regions. The lowest eighth of
each stack region is disabled as a guard. The native build reserves an
8 KiB exception stack just above the upload buffer.

The shell expands the command line in userspace. A synchronous
`M_SYS_RUN` request passes packed arguments and redirection paths
to the kernel, which validates the request and starts all pipeline
stages. The shell blocks until they finish. Each pipe holds 512 bytes.
Blocked readers and writers resume when data or space becomes available.

Finish any upload and stop other loaded user jobs before starting a
shell. The Swift HTTP server can run concurrently. Together with three
pipeline stages and the shell, it occupies all five job slots. Bluetooth
must be off for SVC dispatch on the XIAO. The ordinary `swiftbsd-m`
build continues to omit both optional userlands.
