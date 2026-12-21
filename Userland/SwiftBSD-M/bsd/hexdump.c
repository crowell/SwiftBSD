/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1990, 1993
 *	The Regents of the University of California.  All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 * 3. Neither the name of the University nor the names of its contributors
 *    may be used to endorse or promote products derived from this software
 *    without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE REGENTS AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1989, 1993
 *	The Regents of the University of California.  All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 * 3. Neither the name of the University nor the names of its contributors
 *    may be used to endorse or promote products derived from this software
 *    without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE REGENTS AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

/*
 * SwiftBSD-M adaptation of FreeBSD usr.bin/hexdump/{hexsyntax,display}.c
 * at b88a355f2f3d. Use fixed formats instead of parsing format programs.
 * All files contribute to one stream of 16-byte rows, including pipes
 * and devices that return short reads or do not support seeking.
 */
#include "bsd.h"

enum { ROW = 16 };
struct dump {
	unsigned address, skip, length, used;
	unsigned char row[ROW], prev[ROW];
	bool canonical, wide, verbose, haveprev, duplicate;
};

static void
hex(unsigned n, unsigned width)
{
	while (width)
		putchar("0123456789abcdef"[(n >> (4 * --width)) & 15]);
}

static void
address(const struct dump *d)
{
	hex(d->address, d->canonical || d->address >= 0x10000000 ? 8 : 7);
}

static void
display(struct dump *d)
{
	const unsigned char *p = d->row;

	if (!d->verbose && d->used == ROW && d->haveprev &&
	    !memcmp(p, d->prev, ROW)) {
		if (!d->duplicate)
			puts("*");
		d->duplicate = true;
	} else {
		address(d);
		if (d->canonical) {
			for (unsigned i = 0; i < ROW; ++i) {
				if (i == 0 || i == ROW / 2)
					putchar(' ');
				putchar(' ');
				if (i < d->used)
					hex(p[i], 2);
				else
					fputs("  ", stdout);
			}
			fputs("  |", stdout);
			for (unsigned i = 0; i < d->used; ++i)
				putchar(isprint(p[i]) ? p[i] : '.');
			putchar('|');
		} else {
			for (unsigned i = 0; i < ROW; i += 2) {
				fputs(d->wide ? "    " : " ", stdout);
				if (i < d->used)
					hex(p[i] | (i + 1 < d->used ?
					    (unsigned)p[i + 1] << 8 : 0), 4);
				else
					fputs("    ", stdout);
			}
		}
		putchar('\n');
		d->duplicate = false;
		memcpy(d->prev, p, d->used);
		d->haveprev = true;
	}
	if (ferror(stdout))
		err(1, "stdout");
	d->address += d->used;
	d->used = 0;
}

static int
consume(struct dump *d, int fd, const char *name)
{
	unsigned char block[M_IO_MAX];

	while (d->length) {
		unsigned want = d->skip ? d->skip : d->length;
		if (want > sizeof(block))
			want = sizeof(block);
		ssize_t n = read(fd, block, want);
		if (n < 0) {
			warn("%s", name);
			return (1);
		}
		if (!n)
			break;
		if ((unsigned)n > UINT_MAX - d->address - d->used)
			errx(1, "input too large");
		if (d->skip) {
			d->address += n;
			d->skip -= n;
			continue;
		}
		d->length -= n;
		for (int i = 0; i < n; ++i) {
			d->row[d->used++] = block[i];
			if (d->used == ROW)
				display(d);
		}
	}
	return (0);
}

static unsigned
count(const char *arg, bool skip)
{
	char *end;
	unsigned scale = 1;
	unsigned long value;

	errno = 0;
	value = strtoul(arg, &end, skip ? 0 : 10);
	if (skip && end != arg && *end && !end[1]) {
		switch (*end) {
		case 'b': scale = 512; break;
		case 'k': scale = 1024; break;
		case 'm': scale = 1048576; break;
		default: goto bad;
		}
		++end;
	}
	if (errno || end == arg || *end || strchr(arg, '-') ||
	    value > UINT_MAX / scale)
		goto bad;
	return ((unsigned)value * scale);
bad:
	errx(1, "%s: bad %s value", arg, skip ? "skip" : "length");
}

int
hexdump_main(int argc, char **argv)
{
	struct dump d = { .length = UINT_MAX };
	int ch, rval = 0;

	while ((ch = getopt(argc, argv, "Cn:s:vx")) != -1)
		switch (ch) {
		case 'C': d.canonical = true; break;
		case 'x': d.wide = true; break;
		case 'v': d.verbose = true; break;
		case 's': d.skip = count(optarg, true); break;
		case 'n': d.length = count(optarg, false); break;
		default: goto usage;
		}
	if (d.wide && d.canonical)
		goto usage;

	if (optind == argc)
		rval = consume(&d, STDIN_FILENO, "stdin");
	for (int i = optind; i < argc && d.length; ++i) {
		int fd = !strcmp(argv[i], "-") ? STDIN_FILENO :
		    open(argv[i], O_RDONLY);
		if (fd == -1) {
			warn("%s", argv[i]);
			rval = 1;
			continue;
		}
		rval |= consume(&d, fd, argv[i]);
		if (fd != STDIN_FILENO && close(fd) < 0) {
			warn("%s", argv[i]);
			rval = 1;
		}
	}
	if (d.used)
		display(&d);
	if (d.address) {
		address(&d);
		putchar('\n');
	}
	if (fflush(stdout))
		err(1, "stdout");
	return (rval);
usage:
	fprintf(stderr, "usage: hexdump [-C | -x] [-v] [-n length] [-s skip] [file ...]\n");
	return (1);
}
