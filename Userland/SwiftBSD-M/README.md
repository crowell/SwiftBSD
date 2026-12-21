# Write a SwiftBSD-M program

The programs in this directory compile independently of the kernel. Each
program exports a C entry point called `user_main` and returns an exit
status. Save this example as `demo.swift` in the repository root.

```swift
@_cdecl("user_main")
func main() -> Int32 {
    OS.write(OS.stdout, "Hello from PID ")
    OS.writeLine(OS.stdout, OS.getpid())
    return 0
}
```

From the repository root, build the ELF, then upload it to a board already
running the [SwiftBSD-M firmware](../../Docs/SwiftBSD-M.md). Close any
serial terminal before uploading. Use the actual port on your machine.

```sh
make swiftbsd-m-user M_USER=demo.swift
python3 Tools/xiao_upload.py /dev/cu.usbmodem101 .build/swiftbsd-m/user/app.elf /bin/demo
```

Reopen the serial terminal and enter `run /bin/demo`. The upload replaces
the named file in RAM. Reset clears `/bin` and `/tmp`. Changing the program
requires rebuilding and uploading just the ELF.

## Examples

`make swiftbsd-m-userspace` places the following programs in
`.build/swiftbsd-m/user/`.

| Source | Behavior |
| --- | --- |
| [hello.swift](hello.swift) | Prints its PID, writes and reads `/tmp/hello.txt` and reads `/proc/uptime`. |
| [ticker.swift](ticker.swift) | Updates `/tmp/ticks` about every 100 ms. Run it with `run /bin/ticker &` after uploading, then use `jobs` and `kill PID`. |
| [probe.swift](probe.swift) | Checks syscall errors, descriptor handling, uptime, yielding and sleep. |
| [httpd.swift](httpd.swift) | Serves the [device dashboard](../../Docs/SwiftBSD-M-web.md). Use `web start` for its built-in copy, which has access to the network calls. |
| [fault.swift](fault.swift) | Deliberately stores to its own read-only segment to test process fault handling in QEMU. |

## API and executable layout

[OS.swift](OS.swift) provides allocation-free calls. Files use small signed
descriptors. `OS.open(path, mode)` accepts `.read` by default, `.write` to
create or truncate, and `.append` to create or extend. Use `OS.close(fd)`
when done. `OS.read(fd, into: &buffer)` takes a mutable byte span and
`OS.write(fd, bytes)` accepts a byte span or static string. Both return
a signed byte count. Zero on a regular file read means EOF. File operations
return negative [error codes](../../Arch/armv7em/mabi.h) on failure.
Paths are up to 63 bytes and individual transfers are up to 256 bytes.

`OS.stdout` and `OS.stderr` address the serial console. `OS.getpid()`
returns the current task's PID. `OS.sleep(ms)` and `OS.uptime()` use
milliseconds. `OS.yield()` gives up the current time slice. Return from
`user_main` or call `OS.exit(status)` to finish.

The [linker script](user.ld) produces an ARM EABI5 Thumb executable with
two load segments at fixed SRAM addresses. The kernel maps 32 KiB for
read-only code and constants, 16 KiB for writable data and a separate stack.
The 24 KiB upload limit includes ELF headers and file-backed data. Zero-fill
space consumes RAM only. [Startup](runtime.c) checks initialized data and
zero-fill on each launch. The syscall stub issues `svc #1` with the operation
in r0 and arguments in r1–r3. The signed return value arrives in r0.
The programs link statically and use Embedded Swift with `-no-allocations`.

## Process model

Use `make swiftbsd-m-demo` to try the three normal programs in QEMU.
Use `make check-swiftbsd-m` to run the fault test as well. Only the
QEMU test formats its simulated flash. The USB test uses RAM.

The shell loads one executable at a time. A running program can share
the CPU with built-in jobs. Stop it with Ctrl-C in the foreground or
`kill PID` in the background. Use `last` to see its exit or fault status.
The loader accepts the statically linked ELF32 files produced by this
target. It does not resolve shared libraries, apply relocations or run
desktop FreeBSD binaries. Keep BLE off while running a program.

[The kernel](../../Arch/armv7em/process.c) checks user buffers and blocks
the caller during file and console operations. The privileged shell task
completes each request and wakes the program. Descriptors 3–7 are available
for files and close automatically when the program stops. Console output
is available on descriptors 1 and 2. The shell owns console input.
See the [VFS path table](../../Docs/SwiftBSD-M.md#files-and-devices).
