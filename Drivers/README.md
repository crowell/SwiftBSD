# FreeBSD driver source checks

These optional checks compile parts of FreeBSD's Intel drivers with a small
freestanding C adapter. The regular kernel build needs neither source tree.
A positive PCI match identifies a candidate. No driver attaches and no
physical device is accessed by these C tests.

Run from the repository root with the project's Clang, LLD, a host C compiler,
Python 3.9+, both QEMU system emulators and EDK2.

```sh
make -f Tools/drivers/drivers.mk fetch-driver-sources
make -f Tools/drivers/drivers.mk check-drivers
```

Only the fetch targets need network access. It downloads the selected files
into `.build/drivers/sources` and verifies the SHA256 digests in
[the manifest](../Tools/drivers/sources.json). For offline builds with local
checkouts, run the checks with `FREEBSD_SRC=/path/to/freebsd-src` and
`DRM_KMOD=/path/to/drm-kmod`. Both paths name repository roots. Set
`QEMU_FIRMWARE` if the raw EDK2 code and variable images are outside QEMU's
standard share directory.

* `check-drivers-c` compiles the host object and the freestanding amd64 and
  arm64 ELF objects, then runs the host contract test.
* `check-drivers-qemu` compiles the same C and tests for x64 and AArch64 EFI.
  Each QEMU instance uses TCG, a disposable FAT directory and no network.
  It must report a passing result over the serial console and power off.

## Source boundaries

[FreeBSD source b88a355f2f3d](https://github.com/freebsd/freebsd-src/tree/b88a355f2f3deff6bcc9275ced4d7268ea4718eb)
provides LinuxKPI's `pci_match_id`, the iwlwifi PCI table and module build
switches, the CSR definitions and iwlwifi's register read, write, split write
and masked polling routines. The adapter limits polling to one second,
requires aligned in-range accesses and propagates callback errors, including
a failed first word of a split write. It cannot undo a completed bus write.
Each tracepoint and symbol-export macro in this selection is disabled.

[FreeBSD drm-kmod 5012c9fb3e2f](https://github.com/freebsd/drm-kmod/tree/5012c9fb3e2f693f9036a6c0b75c3602b21e9e63)
provides the ordered i915 PCI table, AUX byte packing, message encoding and
reply decoding, and DRM's DisplayPort capability, link status and per-lane
adjustment helpers. The caller powers the sink, serializes bus requests and
supplies each packet exchange. The adapter makes one attempt per native
DPCD read, reports AUX DEFER as `-EAGAIN` and propagates transport errors.

* `sbd_i915_receiver_caps` reads the 15-byte DPCD block at 0x000. If bit 7
  of register 0x00e advertises an extension, upstream
  [`drm_dp_read_dpcd_caps`](https://github.com/freebsd/drm-kmod/blob/5012c9fb3e2f693f9036a6c0b75c3602b21e9e63/drivers/gpu/drm/display/drm_dp_helper.c#L1042-L1115)
  reads 0x2200 and prefers the extension unless its revision is lower.
  Results report the revision, lane count, maximum 8b/10b link rate in
  kHz, enhanced framing, fast training, TPS3, TPS4 and branch flags.
  Standard rates from RBR through HBR3 are supported. eDP rate tables
  and DP 2.x UHBR require other registers and are outside this adapter.
* `sbd_i915_link_status` reads six bytes at 0x202 and decodes lane
  status and training requests for one, two or four lanes.

These checks use scripted AUX transactions. They do not implement a
physical AUX controller, modesetting, GPU submission or a link training
sequence.

[The importer](../Tools/drivers/sources.py) preserves original lines,
licenses, and source locations for each selected declaration, function or
table, including selected branches of the firmware parser. It never rewrites
either checkout. The selected translation unit
uses source-level field adapters, with PCI profile names as metadata.
It cannot load a FreeBSD kernel module or supply the full LinuxKPI ABI.
The [callback header](SwiftBSDDrivers.h) exposes values and opaque integer
tokens, keeping bus lifetimes and ownership with the caller. Errors use
negative FreeBSD errno values. [Tests](../Tests/driver_contract.c) use
scripted responses, including malformed and failed transactions.

To update an upstream revision, review the matching files and module options,
update the pinned commit, SHA256 and inclusive line ranges together, then
rerun both checks. A mismatched file stops the build before compilation.

## Intel AX200 firmware inspection

The ordinary checks exercise a synthetic TLV image on the host and both EFI
architectures. They cover misaligned input, padded records, unknown types,
capacity limits, malformed lengths, invalid paging and incompatible versions.
To repeat those tests with real metadata, prepare the pinned sources as above
and run the additional opt-in check.

```sh
make fetch-driver-firmware
make check-driver-firmware
```

The optional [fixture helper](../Tests/driver_firmware.py) downloads
[iwlwifi-cc-a0-77.ucode from linux-firmware 20250109](https://gitlab.com/kernel-firmware/linux-firmware/-/blob/20250109/iwlwifi-cc-a0-77.ucode)
to `.build/drivers/`. For an offline run place the exact file there instead.
The helper verifies 1,367,504 bytes and SHA256
`945babfcd3cc55ab453445ad1ae6ab15808c567d7ec265ac595eae6936ada003`
before generating read-only test data. The optional test executables under
`.build/drivers/ax200/` contain the Intel bytes. Keep them local. The kernel
and driver objects never include this data.

[`sbd_iwl_firmware`](iwl_firmware.inc) borrows a little-endian TLV image
during a single call. The importer takes the header checks, record walk,
selected dispatch cases and section, capability and API helpers from
[FreeBSD's iwl-drv.c](https://github.com/freebsd/freebsd-src/blob/b88a355f2f3deff6bcc9275ced4d7268ea4718eb/sys/contrib/dev/iwlwifi/iwl-drv.c).
The API bounds come from `cfg/22000.c` and currently select 77. The adapter
limits input to 4 MiB, 4096 records and 64 runtime records, uses fixed
storage, and checks lengths before consuming each section offset. It skips
CPU and paging separator records in payload totals.

For the pinned image the parser reports build `0x0b4c06ad`, two CPUs, 67
scan channels, 585,728 paging bytes, 48 payload sections and 1,349,748
runtime bytes. It counts 116 unhandled records in `ignored_tlvs`. Parsing
covers only selected MVM runtime metadata. Debug, initialization and wake
images are among the omitted cases. A successful result cannot establish
device compatibility, image authenticity or completeness. The code does
not load or execute firmware, set up DMA or communicate with an adapter.

## Swift integration

From the repository root, `make check-drivers` also builds a host Swift
test and two bootable SwiftBSD kernels. The same checks run through
[DriverBus](../Kernel/DriverBus.swift) before the FreeBSD shell on both
architectures. The Swift layer owns eight attachment slots with generation
checks, separates register and AUX transports, and restricts AX200 metadata
inspection to the matching function. These tests supply synthetic register
and AUX responses. On amd64 a separate QEMU fixture enumerates three
unrelated Intel Ethernet functions across a PCI bridge. It checks BAR
addresses and verifies that none of the devices match either driver.

After `make fetch-driver-sources`, `make intel-efi` builds an opt-in amd64
login image at `.build/uefi/NativeLoginIntel/EFI/BOOT/BOOTX64.EFI`. It includes
the read-only PCI scan and the upstream ID tables. The scan prints
`PCI candidate i915` or `PCI candidate iwlwifi` for a match. Normal images
omit the scan. Physical Intel hardware, GPU acceleration, and wireless
association remain unverified.

## PCI resources

The [amd64 scanner](../Kernel/IntelPCI.swift) reads the command register and
six BAR words on Intel display and network endpoints. It restores the CF8
selector and never writes configuration data, probes sizes or reads MMIO.
Each `PCI BAR` line identifies the function, BAR slot, address space, base,
prefetch flag if set and decode state. A 64-bit BAR uses two words and
produces one line. A zero word can mean an unused slot or an unassigned
32-bit BAR. Only BAR0 is reported when zero.

`assigned` means the base is nonzero and the matching memory or port
decode bit is enabled. `disabled` preserves the assigned base for
diagnostics. `malformed` covers reserved encodings, failed reads and a
64-bit BAR missing its upper word. If the device disappears or its command
register changes during inspection, the scanner discards the snapshot.

The shared Swift decoder accepts only complete type-0 BAR arrays.
`registerRange(size:limit:)` checks a separately supplied power-of-two
aperture size, natural alignment and exclusive address limit. It rejects
ports, prefetchable memory and inactive resources. A successful check gives
no mapping or ownership. A platform driver must still validate the resource
against the machine's memory map before attaching. The scan leaves the
framebuffer, network driver and bus mastering settings unchanged.
