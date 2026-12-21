# Check Nordic UART on macOS

The optional [Bluetooth test](../Tests/xiao_ble.swift) uses Apple's
CoreBluetooth framework and a XIAO already running [SwiftBSD-M](SwiftBSD-M.md)
with the factory S140 7.3.0 SoftDevice. No extra hardware or packages
are needed. QEMU uses a simulated SoftDevice for driver tests. The radio test requires a board.

Stop any loaded userspace job before the test. S140 and the application
syscall handler share the supervisor call mechanism. Once the test leaves
BLE off, user programs can run again.

From the repo root on a Mac, run `make swiftbsd-m-ble-test`. This only
builds the test executable. Running it requires Bluetooth access. If macOS
asks, allow the terminal or test program to use Bluetooth.

Keep only one SwiftBSD-M board advertising during the test. The Mac looks
for the Nordic UART Service UUID and the advertised name `SwiftBSD-M`.
This is an open, unpaired link. Use test data only. The Bluetooth endpoint
exchanges messages with the USB shell and cannot execute shell commands.

## Automatic test over USB-C

Connect the board with a data cable and close any terminal using its
serial port. Start with the board's BLE radio off. Find the board with
`ls /dev/cu.usbmodem*`, then substitute the actual device in this command.

```sh
.build/swiftbsd-m/xiao_ble --port /dev/cu.usbmodem2101
```

The program clears the pending input line, checks `uname -a` and
`ble status`, then runs `ble on` over USB. It connects wirelessly,
subscribes to TX notifications and writes `ping` to RX. It checks that
`ble recv` returns `ble: ping` on USB, runs `ble send pong` and verifies
the exact `pong` notification over Bluetooth. Success prints
`SwiftBSD-M Bluetooth UART passed`.

The test attempts `ble off` on completion, failure or Ctrl-C if it
started the radio and the USB shell still responds. If a USB command
times out, the test prints the partial response and stops sending commands.
Press reset once to start again with BLE off.

## Trace a startup problem

For more detail, use the same test with `--trace` after the port name.
It sends `ble on trace` and prints startup checkpoints as the board reaches
them. The radio starts only after the firmware recognizes S140 7.3.0 and
checks the bootloader interrupt route. Each checkpoint describes the last
known state or the operation about to start. The radio is only tested
once the Mac connects and receives the reply.

## Manual test

Keep the USB shell open and run the program in another terminal.

```sh
.build/swiftbsd-m/xiao_ble
```

1. In the shell, run `ble on`. Expect `ble: advertising, queued 0, dropped 0`.
2. Wait for the test program to print `Bluetooth ping acknowledged`.
3. Run `ble recv` in the shell. Check that it prints `ble: ping`.
4. Run `ble send pong`. Check for `ble: sent` and the test program's
   success message.
5. Run `ble off` in the shell when finished. Manual mode leaves this to you.

Both modes allow 90 seconds for the exchange. If discovery times out,
check Bluetooth permission, confirm `ble status` shows advertising and
disconnect other centrals before retrying.
