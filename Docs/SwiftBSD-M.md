# SwiftBSD-M on the Seeed XIAO nRF52840

SwiftBSD-M boots a small Embedded Swift shell over USB-C. The firmware
also mirrors output to the physical UART. PendSV switches between
independent stacks on a 1 ms tick. Up to five background jobs run alongside
the shell, red LED heartbeat and idle task. Tasks are built-in functions
in one privileged address space. This target has no process isolation,
FreeBSD program loader or POSIX shell.

## Test in QEMU first

The build uses GNU Make, Python 3, a host C compiler, Swift 6.4.3 with the
Embedded Swift `armv7em-none-none-eabi` module, Clang, LLD and llvm-objcopy.
On macOS with Command Line Tools, run from the SwiftBSD root.

```sh
brew install qemu                     # if qemu-system-arm is missing
sh Tools/bootstrap-swift-macos.sh     # if .tools/swift is missing
make check-swiftbsd-m
make swiftbsd-m-qemu
```

The check boots QEMU's MPS2-AN386 Cortex-M4, starts two jobs that never
yield, measures progress under contention, fills the task table and tests
job termination. It also checks line editing, overflow recovery, GPIO,
flash persistence through a guest reset and S140 calls against a mock
supervisor. Host tests cover USB setup, NOR power loss, peripheral commands,
BLE queues and UF2 packaging. The final step builds the XIAO firmware.
Exit an interactive QEMU session with **Ctrl-A**, then **X**. Nordic USB,
BLE radio, physical flash and electrical signals need separate board tests.

## Install with a USB-C data cable

1. Run `make swiftbsd-m` to build the board image alone, or use the one
   from the checks. Save any existing application or data you want to keep.
   Loading this UF2 replaces the current application.
2. Connect the original XIAO nRF52840 and press reset twice quickly.
   The drive can appear as `XIAO-SENSE` on either XIAO variant. Save a copy
   of `CURRENT.UF2` before flashing. In `INFO_UF2.TXT`, confirm the model and
   **SoftDevice S140 7.x**. If the version differs or is unknown, stop
   and check the application offset before copying anything.
3. Copy **only** `.build/swiftbsd-m/swiftbsd-m.uf2` to the drive. Leave
   the board connected. The drive should disappear and the red user LED
   should begin blinking once per second. The charge LED is separate.
4. Find the new USB serial device. On macOS run `ls /dev/cu.usbmodem*`
   and use the new path with `screen`. On Linux look for `/dev/ttyACM*`.
   For example, if the new device is `/dev/cu.usbmodem1101`, run
   `screen /dev/cu.usbmodem1101 115200`. Press Return if needed.
   Exit screen with **Ctrl-A**, then **K**, then **Y**.

For an automated check, close the terminal first and run
`python3 Tests/xiao_m.py /dev/cu.usbmodem1101` with the actual port name.
It checks the board name and clock, runs and kills a CPU-bound job,
reads D2 and the D0 ADC, checks BLE status, probes the JEDEC ID and reads
the filesystem status. Leave one job slot free. It never formats external
flash, activates the radio or drives the header pins.

A new USB terminal should see the banner and prompt below. The physical
UART is optional. Use D6 (P1.11) to a 3.3 V adapter's RX, D7 (P1.12) to
its TX, and common ground at 115200 8N1, with no flow control. Both
interfaces share one input line, so use one terminal at a time.

```text
SwiftBSD-M armv7em Cortex-M4 XIAO nRF52840
Type help for commands.
swiftbsd-m# uname -a
SwiftBSD-M armv7em Cortex-M4 XIAO nRF52840
swiftbsd-m# echo hello
hello
swiftbsd-m# led off
off
swiftbsd-m# led on
on
swiftbsd-m# led blink
blink on
```

Confirm that the red LED changes, run `uptime` twice and check that the
millisecond count advances. It wraps after about 49.7 days. Use `help` for
the command list. Backspace and Delete edit the line. Ctrl-C and Ctrl-U
cancel it. Lines over 96 bytes are discarded. `reboot` resets the MCU
and disconnects USB. Reopen the serial port when it returns.

If there is no port, check for a data-capable cable, try a direct USB port
and look for the red heartbeat. Double-tap reset to re-enter the UF2
bootloader and restore a known-good application.

## Run background jobs

Start with an empty job table. The first user job after reset has PID 3.
Use the PID printed by the shell if you have already run other jobs.

```text
swiftbsd-m# spin &
[3] spin
swiftbsd-m# blink 250 &
[4] blink
swiftbsd-m# count 100 &
[5] count
swiftbsd-m# sleep 3000 &
[6] sleep
swiftbsd-m# jobs
```

`ps` includes the three system tasks. `jobs` lists only background jobs.
RUNS counts dispatches. WORK counts loop iterations, counter updates or
LED changes. `spin` consumes otherwise idle CPU time, `blink` toggles the
blue LED every 250 ms in this example, and `count` increments a counter.
The red heartbeat is independent. `sleep` exits after the interval. Without
`&`, `sleep` delays the prompt while servicing USB and BLE. Durations are
1–86,400,000 ms. End the example with `kill 3`, `kill 4` and `kill 5`.
The shell refuses to kill a system task. Reset clears all jobs.

## Use the board

- [Flash storage](SwiftBSD-M-storage.md) provides a flat, 64-file volume.
  `fs id` probes the external chip. Expect `flash: JEDEC 856015` on a
  supported board. `fs status` checks the volume without writing. Formatting
  discards existing data on the external flash. The UF2 backup covers
  internal firmware only.
- [Header pins](SwiftBSD-M-pins.md) covers GPIO, ADC, I²C and SPI transactions.
  D6 and D7 remain reserved for the physical UART. Try `gpio read D2` and
  `adc D0` with the pins unconnected.
- [Bluetooth test](SwiftBSD-M-ble-test.md) covers the optional macOS central
  and USB automation. The board boots with BLE off. `ble on` advertises
  `SwiftBSD-M` using Nordic UART Service on the factory S140 **7.3.0**
  SoftDevice. Other versions are rejected by the driver. This is an open
  GATT data channel for a single central, with no pairing or IP stack.
  Anyone nearby can connect while advertising, so use non-sensitive test
  data. BLE messages never enter the shell input parser.

For a manual BLE test, subscribe to notifications on NUS TX and write
`ping` to RX with a BLE client. The UUIDs are
`6E40000x-B5A3-F393-E0A9-E50E24DCCA9E`, with 1 for the service, 2 for RX
and 3 for TX. Check `ble status`, read `ble recv` and send `ble send pong`.
Each packet holds up to 20 bytes. RX queues eight messages and counts
excess drops. Disconnect clears the queue and resumes advertising.
Use `ble off` to stop it.

## Port details

- [Reset and interrupts](../Arch/armv7em/start.c) install the vector table,
  initialize RAM, enable a 1 ms clock and buffer UART input. QEMU uses
  SysTick. On nRF52 the CPU clock stops in WFI, so TIMER1 wakes the CPU
  to poll USB and dispatch the heartbeat even when the UART is idle.
- [Tasks.swift](../Arch/armv7em/Tasks.swift) uses SwiftBSD's
  [ReadyQueues](../Kernel/ReadyQueues.swift) to prioritize the heartbeat
  and console, then rotate runnable jobs. [PendSV](../Arch/armv7em/switch.S)
  saves R4–R11 on the outgoing PSP and returns through the incoming stack.
  The port uses soft-float with basic exception frames. There is a 24 KiB
  console stack, seven 3 KiB stacks, a stack guard per task, and at least
  16 KiB available for MSP. The [shell](../Arch/armv7em/Shell.swift) uses
  [Console](../Kernel/Console.swift) under strict memory safety and
  `-no-allocations`.
- The [linker script](../Arch/armv7em/kernel.ld) reserves the low 32 KiB of
  SRAM, including bootloader scratch space. The initial stack pointer is
  `0x20040000`. The [UF2 packer](../Tools/uf2.py) targets family `0xADA52840`
  and the interval `[0x27000, 0xea000)`, using the upper bound exported by
  the factory 0.6.2 bootloader. The image excludes the SoftDevice,
  reserved application data and bootloader. The [BLE driver](../Arch/armv7em/s140.c)
  checks the SoftDevice metadata before calling S140. UART and TIMER1 use
  priority 6, PendSV uses 7 and application locks mask only those levels.
- [USB](../Arch/armv7em/usb.c) uses the XIAO application identity
  `2886:8044`, a CDC-ACM function and serialized EasyDMA transfers. The
  implementation handles nRF52840 anomalies 171, 187 and 199. Opening the
  port with DTR or sending the first data packet presents a fresh prompt.

See the [Seeed board pinout](https://wiki.seeedstudio.com/XIAO_BLE/),
[Adafruit UF2 layout](https://github.com/adafruit/Adafruit_nRF52_Bootloader#making-your-own-uf2),
[Nordic USBD specification](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/usbd.html)
and [Nordic errata](https://docs.nordicsemi.com/r/bundle/errata_nrf52840_rev3/).
