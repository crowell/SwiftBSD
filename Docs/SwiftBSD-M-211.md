# 2.11BSD on the XIAO nRF52840 and Sense

Run the original 2.11BSD Bourne shell over USB while a native Embedded
Swift program serves the dashboard. The nRF52840 runs the SwiftBSD-M
kernel. Its PDP-11 interpreter executes a selection of 2.11BSD user
programs and translates their system calls to the microcontroller's VFS,
console and scheduler.

## Start in QEMU

Use the [normal toolchain](SwiftBSD-M.md#test-in-qemu-first) and run
these commands from the SwiftBSD root.

```sh
make -j4 check-swiftbsd-m-211
make swiftbsd-m-211-web
```

The first command runs host and QEMU tests and builds the XIAO UF2.
The second starts an interactive Cortex-M4 with a local Ethernet port.
For serial alone, use `make swiftbsd-m-211-qemu`. To build the board
image alone, use `make swiftbsd-m-211`. The optional targets fetch
[14 checksum-pinned 2.11BSD programs](SwiftBSD-M-211-sources.md) into
`.build/swiftbsd-m-211/bsd211/`. To reuse a prepared cache offline, add
`M_211_OFFLINE=1 M_211_CACHE=/path/to/cache`. Ordinary SwiftBSD-M targets
require no historical downloads.

At the native prompt try the following session, then open
[the QEMU dashboard](http://127.0.0.1:8080/). On hardware use
[the USB dashboard](http://192.168.7.2/).

```text
swiftbsd-m# web start
swiftbsd-m# bsd list
swiftbsd-m# bsd -c echo one two three | grep two | wc -w
       3
swiftbsd-m# bsd stats
swiftbsd-m# bsd
bsd# ls -l /bin
bsd# for x in red green blue; do echo $x; done > /tmp/colors
bsd# grep green /tmp/colors
green
bsd# cat /proc/uptime
```

Press **Ctrl-D** on an empty line to return to `swiftbsd-m#`. The
historical interactive shell handles `exit` by returning to `bsd#` via
[`exitsh`](https://www.retro11.de/ouxr/211bsd/usr/src/bin/sh/error.c.html).
**Ctrl-C** cancels the whole guest session. QEMU exits with **Ctrl-A**,
then **X**. Reopening the USB console also ends the guest session.
The native shell can read `cat /tmp/colors` until reset. Native and guest
programs share the same RAM files.

Use `bsd echo hello` for a single command with space-separated arguments.
Use `bsd -c COMMAND` for shell expansion, quoting, pipelines or
redirection. The native input limit is 96 characters for the full line.
In the guest shell, input lines can contain up to 159 characters. Guest
jobs live only for the session. Use `wait` before the parent shell exits.

## Install on either XIAO

Follow the [USB-C bootloader steps](SwiftBSD-M.md#install-with-a-usb-c-data-cable)
with the **2.11BSD build path** below. Save the current application first.
Flashing replaces the application and clears RAM files. It leaves the
bootloader, S140 and external filesystem in place.

```sh
cp -X .build/swiftbsd-m-211/swiftbsd-m.uf2 /Volumes/XIAO-SENSE/
```

After the heartbeat resumes, close any serial terminal and substitute
your USB serial port in the following check.

```sh
python3 -B Tests/bsd211_m.py --port /dev/cu.usbmodem101
```

The test runs shell pipelines and checks signals, descriptors and VFS
access using temporary RAM files. It opens an interactive guest shell and
checks the HTTP dashboard while the shell is live. It leaves the server
running. Use `web stop` to stop it. The microphone must be off. The
hardware test never formats flash.

Only add `--sense` if the board has the physical sensor package. This
option starts the IMU and checks readings in the native and guest shells
and over HTTP. Use `imu off` to turn it off again. Compare Seeed's
[standard board](https://files.seeedstudio.com/wiki/XIAO-BLE/XIAO_nRF52840_front_pinout.png)
and [Sense board](https://files.seeedstudio.com/wiki/XIAO-BLE/XIAO_nRF52840_Sense_front_pinout.png)
diagrams. The bootloader drive may say `XIAO-SENSE` on either variant.
On a standard board leave both sensors off and skip the sensor controls.

The previously installed firmware can be restored by copying
its saved UF2 after another double reset.

## Read the Sense sensors

Both devices start powered down. Only the native serial shell can enable
them. Opening a device or the dashboard never powers it up. On QEMU the
hardware is unavailable. The host tests exercise the IMU register model
and FFT with synthetic data.

```text
swiftbsd-m# imu on
swiftbsd-m# imu read
swiftbsd-m# bsd cat /dev/imu0
swiftbsd-m# bsd -c cat /dev/accel0 | wc -w
       3
swiftbsd-m# web start
```

The dashboard estimates pitch and roll from gravity, so linear
acceleration affects the display. The gyroscope readings are angular
rates. The display does not estimate compass heading. The sensor uses
the board's internal I²C bus, independently of the header bus.

Use `imu info` for the last initialization result. The driver checks both
SA0 addresses and accepts LSM6DS3TR-C (ID `0x6a`) or LSM6DS3 (ID `0x69`)
before writing sensor registers. It tries the TWIM1 controller first.
If the identity read fails it clears a stuck bus and retries with open-drain
GPIO on the same wires. Bus bits 0, 1 and 2 show initial SDA, SCL and
power levels. Bit 7 indicates GPIO recovery and bit 4 indicates a GPIO
address acknowledgement. Stage 2 means the identity transfer failed,
3 indicates an unrecognized identity, 4–6 are configuration writes, 7
waits for data, 8 means ready and 9 indicates a failed sample. In the
ready state the status byte comes from the sensor. On a TWIM failure it
shows ERRORSRC plus timeout (bit 7) and TX/RX count errors (bits 6/5).

| Native command | File | Fields per line |
| --- | --- | --- |
| `imu read` | `/dev/imu0` | Three acceleration values followed by three angular rates |
| `cat /dev/accel0` | `/dev/accel0` | X, Y, Z in mg |
| `cat /dev/gyro0` | `/dev/gyro0` | X, Y, Z in millidegrees per second |
| `mic read` | `/dev/audio0` | Peak Hz, RMS dBFS and 16 band levels in dBFS |

To use the microphone, explicitly type `mic on`. While enabled, each
read or dashboard status request triggers a short 16 kHz burst. The
driver discards startup samples, computes a 128-point windowed FFT,
then clears the DMA buffers. The peak resolution is 125 Hz and the 16
bands span 500 Hz each. Levels are relative to digital full scale.
Only summary values are exposed on the console, VFS and dashboard.
Use `mic off` to power it down. A sensor read error also powers down the
affected device. Check either state with `imu status` or `mic status`.

The HTTP `/api/status` response adds `imu` and `audio` arrays in the same
order as the device records. Disabled or unavailable sensors return
`null`. Anyone with access to the USB network can read enabled sensors.
The optional `node Tests/dashboard_m.js` check exercises the page against
simulated responses without accessing hardware.

## Run scripts from flash

On an [already formatted volume](SwiftBSD-M-storage.md), run a trusted
script manually with `bsd sh /flash/rc`. To opt into startup execution,
install a file called `/flash/swiftbsd.rc` whose first line is exactly
`: SwiftBSD-M startup` with Unix line endings. The following example
creates a RAM file on each boot.

```sh
: SwiftBSD-M startup
echo hello from 2.11BSD > /tmp/boot
```

Save those two lines as `swiftbsd.rc` on the host, check that an existing
file of the same name can be replaced, then use
`python3 Tools/xiao_upload.py /dev/cu.usbmodem101 swiftbsd.rc /flash/swiftbsd.rc`.
After reset, check `cat /tmp/boot`. Remove the startup script with
`rm swiftbsd.rc` at the native prompt. Startup skips missing, unmarked,
unreadable and oversized files. The limit is 2,048 bytes and the session
has a five-second timeout. The normal boot path never formats storage.
The automated reboot test uses a disposable emulated flash volume in QEMU.

## Interpreter and limits

- The [Embedded Swift CPU](../Arch/armv7em/PDP11.swift) interprets
  split-I/D PDP-11 instructions. Each archived `0411` executable keeps its
  text in read-only firmware flash. Each process sees a separate 64 KiB
  data space. [Software address translation](../Arch/armv7em/guest_mem.c)
  allocates 256-byte pages on first write and uses copy-on-write on fork.
  The 144 pages share 24 KiB of upload staging RAM and a dedicated 12 KiB
  pool. There is no swap. The reported peak excludes kernel structures,
  native task stacks and the RAM filesystem.
- [Guest scheduling](../Arch/armv7em/guest.c) rotates up to six processes
  in 256-instruction quanta. Pipes, terminal reads and child waits allow
  other guests to run. The session supports three pipes, 20 descriptors per
  process and 20 shared open objects. Guest PIDs are separate from native
  task IDs. `bsd stats` reports the last session. Add `-x` immediately
  after `bsd` to trace system calls.
- The original programs can use files in `/tmp`, device and process
  snapshots, ROM programs under `/bin`, and named files under `/flash`.
  Directory listings are synthesized. Guest file writes are restricted to
  RAM and supported devices. A native upload or independent native ELF
  job must finish before a guest session. The bundled web daemon can
  continue running.
- This implementation covers the system calls and instruction subset
  used by the bundled programs. FP11 support is limited to integer
  operations used for long arithmetic. Full job control, arbitrary
  executables, alternate signal stacks and a PDP-11 kernel are outside
  this target. Programs run with shared access to local devices and files.
  Use trusted scripts and programs.
