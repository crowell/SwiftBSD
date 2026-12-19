# FreeBSD driver source checks

These optional checks compile parts of FreeBSD's Intel drivers with a small
freestanding C adapter. The regular kernel build needs neither source tree.
A positive PCI match identifies a candidate. No driver attaches and no
physical device, firmware or PCI BAR is touched by the checks.

Run from the repository root with the project's Clang, LLD, a host C compiler,
Python 3.9+, both QEMU system emulators and EDK2.

```sh
make -f Tools/drivers/drivers.mk fetch-driver-sources
make -f Tools/drivers/drivers.mk check-drivers
```

Only the fetch target needs network access. It downloads the selected files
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
reply decoding, and DRM's DisplayPort link status and per-lane adjustment
helpers. The caller supplies the packet exchange. The public entry point
only reads six link-status bytes from DPCD address 0x202. It accepts one,
two or four lanes and reports AUX DEFER as `-EAGAIN`. The link flags describe
8b/10b training. No modeset, GPU submission, link training sequence or
physical AUX controller is implemented here.

[The importer](../Tools/drivers/sources.py) preserves original lines,
licenses, and source locations for each selected declaration, function or
table. It never rewrites either checkout. The selected translation unit
uses source-level field adapters, with PCI profile names as metadata.
It cannot load a FreeBSD kernel module or supply the full LinuxKPI ABI.
The [callback header](SwiftBSDDrivers.h) exposes values and opaque integer
tokens, keeping bus lifetimes and ownership with the caller. Errors use
negative FreeBSD errno values. [Tests](../Tests/driver_contract.c) use
scripted responses, including malformed and failed transactions.

To update an upstream revision, review the matching files and module options,
update the pinned commit, SHA256 and inclusive line ranges together, then
rerun both checks. A mismatched file stops the build before compilation.
