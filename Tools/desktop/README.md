# Stock FreeBSD Xorg and Xfce probes

These tools run FreeBSD 15 binaries under the Swift kernel in QEMU. The graphical test starts Xorg with the FreeBSD `scfb` driver, connects `xdpyinfo`, sets a background with `xsetroot` and verifies both eyes of `xeyes` in a real 1024×768 framebuffer capture. The Xfce checks currently reach the `xfconf-query` and `xfconfd` command lines. A complete Xfce session remains unfinished.

## Run from the project root

Use the project's Swift toolchain, Python 3.9+, curl, OpenSSL, zstd and QEMU with ramfb and QMP. The commands below assume the normal project setup. Each `verify` target obtains the corresponding pinned FreeBSD 15.2-RELEASE base archive. Skip it if the archive is already cached.

```sh
make verify .build/x11.elf
python3 Tools/desktop/stage.py arm64 --image
python3 Tools/desktop/smoke.py arm64 --x11

make -f Arch/x86_64/Makefile verify .build/x86_64/X11.img
python3 Tools/desktop/stage.py x86_64 --image
python3 Tools/desktop/smoke.py x86_64 --x11
```

The test injects pointer motion, a left click and the A key through QEMU. It checks that `xev` reports each action and both pupils move. Look for `xeyes.ppm` and `moved.ppm` in `.build/xfce/aarch64/` or `.build/xfce/amd64/`. The test then closes Xorg and powers off.

Use `--hold` to keep the guest open in QEMU's local display until you press Enter in the terminal. The bundled UTM framework has no Cocoa window, so use its VNC backend when needed.

```sh
python3 Tools/desktop/smoke.py arm64 --hold
python3 Tools/desktop/smoke.py x86_64 --hold --vnc 1
```

The second command opens unauthenticated VNC on `127.0.0.1` port 5901, accessible to other users on the same host. QEMU has no network device. X clients use the Unix socket for display `:1`, with TCP explicitly disabled. The single-server guest uses `-nolock`, writes its log and input configuration to `/tmp` and uses `-dumbSched` for single-threaded input.

The stock `mouse` driver reads FreeBSD SysMouse packets from `/dev/sysmouse`. The stock `kbd` driver receives raw scan codes from the virtual console. Its termios setup still reports an unsupported ioctl. The current seat supports a left button and a US keyboard. There is no window manager in this test.

Without `--x11` or `--hold`, the test runs just the version commands in the ordinary single-user kernel built by `make .build/base.elf` or `make -f Arch/x86_64/Makefile .build/x86_64/Full.img`. This profile has no network device. Both profiles accept `--qemu PATH`, `--kernel PATH` and `--diagnose`. Diagnostics print the actual output and status of `xfce4-session`, `xfwm4` and `xfce4-panel` separately from the required checks. On the X11 builds, all three programs reach GLib but fail to create a Pango fontconfig thread. The session also warns about a missing D-Bus machine ID.

## Package provenance and repeatability

`stage.py` without `--image` fetches only the signed quarterly catalogue and records a plan. With `--image` it downloads the probe packages, verifies the release archive again and writes a separate `probe.img` under `.build/xfce/<abi>/`. The regular base images remain untouched. No package scripts run. Package members are copied directly into the guest image without a host installation or extracted package tree.

The tool accepts a single [FreeBSD release key fingerprint](https://cgit.freebsd.org/src/tree/share/keys/pkg/trusted/pkg.freebsd.org.2013102301?h=releng/15.2), checks the RSA signature over the catalogue's hex SHA-256 per [FreeBSD's bootstrap verifier](https://cgit.freebsd.org/src/tree/usr.sbin/pkg/rsa.c?h=releng/15.2), and requires exact sizes and [pkg BLAKE2 checksums](https://github.com/freebsd/pkg/blob/master/libpkg/pkg_checksum.c) from the signed index. A signing key or package format change requires review. Signatures authenticate content without guaranteeing freshness. Quarterly repositories change, and old package URLs may disappear.

Keep the entire cache including `packagesite.pkg`, `selection.json` and the verified packages to replay a build. Every run rechecks the signature and compares the selection with the original lock. Use `--offline` to forbid downloads and `--catalog-sha256` to require a particular signed `packagesite.yaml`. A different snapshot needs a fresh cache directory. For a cache from the earlier 109-package probe, keep the signed catalogue and packages, rename `selection.json` to `no-input-selection.json` and stage again. The additional packages are `xf86-input-keyboard`, `xf86-input-mouse` and `xev`. They must be cached for offline use.

```sh
python3 Tools/desktop/test_stage.py -v
python3 Tools/desktop/stage.py arm64 --offline --image \
    --catalog-sha256 cf4169747790fe2846bcfdbd151a9635aec76c5632743bc168998480c1f486f6
python3 Tools/desktop/stage.py x86_64 --offline --image \
    --catalog-sha256 1254cebeff25e636ff2bc838c5ac0841344b08f07b13b9f85a8ba6462616a21e
```

The two tested catalogues contained 282 packages in the transitive dependency graph for `xfce`, `xorg-server`, `xf86-video-scfb` and `xinit`. Their estimated unpacked sizes were 3546 MiB on arm64 and 3614 MiB on x86_64. The current image must fit under 1 GiB including FreeBSD base. The probe follows declared shared-library dependencies for a smaller set of roots and stages selected executables, libraries, XKB data and configuration from 112 packages per architecture. Downloads were 71.7 and 76.4 MiB respectively, plus the catalogues. Fonts, themes, services and other runtime data needed for a [complete FreeBSD Xfce installation](https://docs.freebsd.org/en/books/handbook/desktop/) are outside this subset.
