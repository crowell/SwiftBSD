# SwiftBSD-M external pins

Use the [USB-C shell](SwiftBSD-M.md) on the original XIAO nRF52840 or
nRF52840 Sense. The commands use the labels on the board. They leave the
header pins alone until requested, except D6 and D7, which belong to the
UART. The onboard LEDs, sensors and flash have separate pins.

| Pin | nRF52840 pad | Other function in the shell |
| --- | --- | --- |
| D0 | P0.02 | AIN0 |
| D1 | P0.03 | AIN1 |
| D2 | P0.28 | AIN4 |
| D3 | P0.29 | AIN5 |
| D4 | P0.04 | AIN2, I²C SDA |
| D5 | P0.05 | AIN3, I²C SCL |
| D6 | P1.11 | Reserved for UART TX |
| D7 | P1.12 | Reserved for UART RX |
| D8 | P1.13 | SPI clock |
| D9 | P1.14 | SPI MISO |
| D10 | P1.15 | SPI MOSI |

Use 3.3 V logic with a common ground. Keep inputs between ground and the
board's 3.3 V rail. Never drive a pin connected to another output.
Disconnect power before changing wiring.

## GPIO

Try this on an unused D2 with nothing attached. The two reads should
return `1` and `0`. Mode changes and writes return `ok`.

```text
gpio mode D2 out
gpio write D2 1
gpio read D2
gpio write D2 0
gpio read D2
gpio mode D2 off
```

`out` starts low. `in`, `up`, and `down` select a digital input with
no pull resistor, a pull-up, or a pull-down. `off` releases the pad and
disconnects the digital input buffer. A read of an off pin briefly enables
that buffer. On hardware an unconnected input can read either value.
QEMU simulates each output by reading back the last value written, reads
`up` as high and other inputs as low.

## ADC and buses

`adc`, `i2c` and `spi` use real peripherals on the XIAO. In QEMU a valid
request reports `unavailable in QEMU`. A pin configured as `out` returns
`pin busy` on all three interfaces. Release the pin first with
`gpio mode Dn off`. Each transaction restores the previous input modes.

- `adc D0` reads one single-ended 12-bit sample from D0 through D5.
  The result is a decimal count. The nominal conversion is
  `count × 3600 / 4096` millivolts. The ADC uses the internal reference
  and a gain of 1/6. Small negative readings clamp to zero. This is an
  uncalibrated measurement.
- `i2c read 0x44 2` reads two bytes. `i2c reg 0x44 0x01 2` writes one
  register selector, issues a repeated start and reads two bytes.
  `i2c write 0x44 0x01 0x02` transmits two bytes. Substitute the correct
  address and commands from your device's data sheet. Use an unshifted
  seven-bit address from 0x08 through 0x77. Connect suitable external
  pull-ups to 3.3 V on D4 and D5. TWIM0 runs at 100 kHz.
- `spi xfer D3 0x9f 0 0 0` sends four bytes and prints all four received
  bytes. SPI2 uses D8 through D10 at 1 MHz, mode 0, MSB first. The first
  argument chooses an active-low chip select on D0 through D5. Use an
  external pull-up to hold the device deselected between transfers.
  A chip select configured as `down` also returns `pin busy`.
  For a loopback check with **no slave attached**, connect D10 to D9,
  leave D3 free and run `spi xfer D3 0xaa 0x55`. Expect `aa 55`.

Use decimal or `0x` hexadecimal input. Each transfer accepts 1 to 16 bytes.
Received bytes print as two lowercase hexadecimal digits separated by
spaces. A successful I²C write prints `ok`. A missing acknowledgement
prints `i2c nack`. Transactions have bounded waits. Check the wiring and
device state before retrying a failed write, as some bytes may have arrived.

## References

See [Seeed's board pinout](https://wiki.seeedstudio.com/XIAO_BLE/) and
Nordic's [GPIO](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/gpio.html),
[TWIM](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/twim.html),
[SPI](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/spi.html) and
[SAADC](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/saadc.html)
descriptions.
