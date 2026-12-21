# SwiftBSD-M web server

The XIAO serves a dashboard over the same USB-C cable as the serial shell.
Everything runs on the board. The browser displays live process counters,
uptime, Ethernet traffic, RAM filenames and sizes, and the last 30 seconds
of D0 analog samples. The red LED has Off, On and Blink controls.

## Try it in QEMU

From the repository root, use a QEMU build with user-mode networking.

```sh
make check-swiftbsd-m
make swiftbsd-m-web
```

At the guest prompt, type `web start`. Open [the QEMU dashboard](http://127.0.0.1:8080/)
in the browser on the host. QEMU forwards only the loopback port to TCP/80.
To change the host port, run `make swiftbsd-m-web M_HTTP_PORT=8081` and
use that port in the URL. The QEMU dashboard graphs network frames per
second because the simulated board has no ADC. Try these shell commands
with the page open.

```text
web status
count 250 &
write /tmp/note hello
ps
```

Look for the new process in the table and select `/tmp` under RAM files.
Stop the counter with `kill PID` using the PID printed by the shell.
Use `web stop` to release the userspace slot. Exit QEMU with **Ctrl-A**,
then **X**.

## Connect the XIAO

1. Install the [SwiftBSD-M UF2](SwiftBSD-M.md#install-with-a-usb-c-data-cable).
   The Mac should see a serial port and a new Ethernet interface. Keep
   IPv4 set to DHCP. The XIAO offers the attached host `192.168.7.1/24`
   with no default gateway or DNS server. The board is `192.168.7.2`.
2. Open the serial port, for example `screen /dev/cu.usbmodem101 115200`.
   Enter `web start` with BLE off and no other userspace job running.
3. Open [the XIAO dashboard](http://192.168.7.2/). The shell stays
   available. Closing the terminal leaves the web server running.
   A reset returns the board to the default state with the server off.

The D0 display shows raw 12-bit counts. An unconnected pin can fluctuate.
If D0 is configured for output the server skips sampling and reports
`-1`. The LED illustration reflects the selected mode. Select **Blink**
to restore the heartbeat.

For an automated test, close the terminal and the dashboard tab first.
Use the actual serial device name.

```sh
python3 -B Tests/web_m.py --port /dev/cu.usbmodem101
```

The test starts the server, compares the complete page to the HTML source,
checks the JSON and temporarily cycles the red LED. It restores the previous
LED mode and leaves the server running. It does not format or write the
external flash. Run `web stop` before the standalone program or BLE tests.

## Troubleshooting

- A UF2 copy can report an I/O error if the bootloader disconnects as
  the copy finishes. Check for the new Ethernet interface, the serial
  prompt and a response to `web status` before trying another copy.
- `web status` prints the PID, Ethernet counters and, on hardware, an
  `ecm` bit mask. Bit 0 means USB configured, bit 1 means the Ethernet
  data interface is active, and bit 2 means a packet filter was set.
  A value of 7 means all three. Some hosts skip the filter request.
- If the browser cannot load the page, confirm the USB network interface
  is active with the expected IPv4 address. Check for another interface
  or VPN already using the same subnet. Try the literal HTTP address
  with `curl --noproxy '*' http://192.168.7.2/api/status`.
  Increasing `syn` and `requests` counters show whether TCP and HTTP reached
  the board. Check `last` if the process has exited unexpectedly.

## How it works

The [USB driver](../Arch/armv7em/usb.c) exposes CDC-ACM serial and CDC-ECM
Ethernet. QEMU uses the [LAN9118 driver](../Arch/armv7em/lan9118.c).
Both feed the same [small IPv4 stack](../Arch/armv7em/net.c). It handles
ARP, DHCP, ICMP echo and passive TCP connections on port 80. Eight
connection slots accommodate speculative browser connections. Two shared
1,536-byte buffers hold active requests and responses. The server accepts
one header per connection, at most 1,535 bytes, and closes after its reply.
There is no routing, IP fragmentation, TLS or general-purpose socket API.

The [Swift server](../Userland/SwiftBSD-M/httpd.swift) and its
[HTML, CSS and JavaScript](../Userland/SwiftBSD-M/dashboard.html) compile
into one standalone Embedded Swift ELF bundled in firmware flash.
`web start` sends that image through the same loader and MPU setup as other
programs. Only the bundled server receives the three additional system calls
for waiting for requests, writing response chunks and taking a snapshot.
The kernel checks user buffers, services Ethernet on the shell thread and
blocks the caller during backpressure. The LED control uses the VFS.

| Method | Path | Action |
| --- | --- | --- |
| GET | `/` | Return the self-contained dashboard. |
| GET | `/api/status` | Read uptime in milliseconds, LED mode (0 off, 1 on, 2 blink), D0, RX and TX frame counters, tasks, RAM file metadata and optional [Sense measurements](SwiftBSD-M-211.md#read-the-sense-sensors). |
| POST | `/api/led/on`, `/api/led/off`, `/api/led/blink` | Set the red LED. Requires an empty body and the header `X-SwiftBSD: 1`. |

Use a trusted direct USB link. The HTTP interface is unauthenticated.
It does not expose a command prompt, file contents, uploads, program
execution or arbitrary pin writes. Do not bridge the interface to a LAN.
