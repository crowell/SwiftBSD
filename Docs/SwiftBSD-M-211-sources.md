# SwiftBSD-M optional 2.11BSD binaries

The [packaging tool](../Tools/bsd211.py) reads 14 unmodified PDP-11
`a.out` executables from the [Retro11 archive of 2.11BSD patch level
431](https://www.retro11.de/ouxr/211bsd/). The archive provides the
[release notes](https://www.retro11.de/ouxr/211bsd/README) and
[corresponding source tree](https://www.retro11.de/ouxr/211bsd/usr/src/).

| Archive location | Files |
| --- | --- |
| [/bin](https://www.retro11.de/ouxr/211bsd/bin/) | `echo`, `cat`, `grep`, `ls`, `sh`, `sed`, `expr`, `test`, `pwd`, `ed`, `rm`, `cp`, `kill` |
| [/usr/ucb](https://www.retro11.de/ouxr/211bsd/usr/ucb/) | `wc` |

## Reproduce the ROM table

From the repository root, run this command to download missing files to
the build cache and generate a C translation unit.

```sh
python3 Tools/bsd211.py --dir .build/swiftbsd-m-211/bsd211 \
    --output .build/swiftbsd-m-211/rom211.c
```

The tool uses Python 3.9 or later and the standard library. It checks each
complete file against a pinned SHA-256 digest before caching it and
verifies existing files on every invocation. The resulting read-only
arrays contain 128,418 bytes in total, including the original headers.
The host tool never runs the guest programs.

To build without network access, place the 14 files directly under the
specified directory using their base names, including `wc`. Add
`--offline` to the command above. Missing files in offline mode or
a digest mismatch in either mode stop generation. If a local file is
damaged, remove that file and rerun the online command. A digest mismatch
on a fresh download warrants checking the upstream version.

## Attribution and redistribution

The optional programs are third-party works. For example, the upstream
sources of [cat](https://www.retro11.de/ouxr/211bsd/usr/src/bin/cat.c)
and [wc](https://www.retro11.de/ouxr/211bsd/usr/src/ucb/wc.c) carry 1980
copyright notices from the Regents of the University of California and
refer to the Berkeley software License Agreement for redistribution
terms. See the individual programs and [library sources](https://www.retro11.de/ouxr/211bsd/usr/src/lib/)
for their notices.

Keep the downloaded files, generated C and firmware containing the
programs in the ignored build directory. Before redistributing any of
those artifacts, review the applicable upstream terms and retain the
required notices. The repository distributes the fetch script and
checksums separately from the historical binaries.
