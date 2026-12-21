/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1991, 1993
 *	The Regents of the University of California.  All rights reserved.
 *
 * This code is derived from software contributed to Berkeley by
 * Edward Sze-Tyan Wang.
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
 * SwiftBSD-M adaptation of FreeBSD usr.bin/tail/{tail,forward,read}.c,
 * b88a355f2f3d. Use the non-seekable stream path for every descriptor.
 * A single fixed ring holds either bytes or lines. No mmap, kqueue,
 * follow, reverse display, or offset scaling suffixes.
 */
#include "bsd.h"

#define WINDOW 4096

enum STYLE { FBYTES, FLINES, RBYTES, RLINES };

/*
 * Read into a wrap-around buffer. Retain the byte immediately preceding
 * the buffer too, so a line exactly WINDOW bytes long can be distinguished
 * from the end of a longer line.
 */
static int
suffix(FILE *fp, const char *fn, enum STYLE style, unsigned long off)
{
	unsigned char sp[WINDOW], *ep = sp + WINDOW, *p = sp;
	bool wrap = false;
	int ch, before = EOF;
	size_t len;

	while ((ch = getc(fp)) != EOF) {
		if (wrap)
			before = *p;
		*p = ch;
		if (++p == ep) {
			wrap = true;
			p = sp;
		}
	}
	if (ferror(fp)) {
		warn("%s", fn);
		return (1);
	}

	len = wrap ? WINDOW : (size_t)(p - sp);
	if (style == RBYTES) {
		if (off > len && before != EOF)
			goto toolong;
		if (off < len)
			len = off;
	} else {
		/* A final newline belongs to the last line. */
		unsigned char *t = p;
		size_t i;
		for (i = 0; i < len; i++) {
			if (t == sp)
				t = ep;
			if (*--t == '\n' && i && !--off)
				break;
		}
		if (off && before != EOF && !(off == 1 && before == '\n'))
			goto toolong;
		len = i;
	}
	/* p is the next write position. Start len bytes before it. */
	if (len > (size_t)(p - sp))
		p = ep - (len - (p - sp));
	else
		p -= len;
	while (len--) {
		if (putchar(*p++) == EOF)
			err(1, "stdout");
		if (p == ep)
			p = sp;
	}
	return (0);

toolong:
	warnx("%s: requested suffix exceeds %d bytes", fn, WINDOW);
	return (1);
}

static int
forward(FILE *fp, const char *fn, enum STYLE style, unsigned long off)
{
	int ch;

	switch (style) {
	case FBYTES:
		while (off--)
			if (getc(fp) == EOF)
				break;
		break;
	case FLINES:
		while (off && (ch = getc(fp)) != EOF)
			if (ch == '\n')
				off--;
		break;
	case RBYTES:
	case RLINES:
		if (off)
			return (suffix(fp, fn, style, off));
		/* Drain the stream even for -n 0 and -c 0. */
		while (getc(fp) != EOF)
			;
		break;
	}
	while ((ch = getc(fp)) != EOF)
		if (putchar(ch) == EOF)
			err(1, "stdout");
	if (ferror(fp)) {
		warn("%s", fn);
		return (1);
	}
	return (0);
}

/* -n10 is the same as -n-10. -n+1 starts with the first line. */
static unsigned long
offset(const char *arg, bool bytes, enum STYLE *style)
{
	const char *s = arg;
	char *end;
	unsigned long off;

	if (*s == '+' || *s == '-')
		s++;
	errno = 0;
	off = strtoul(s, &end, 10);
	if (!isdigit(*s) || *end || errno == ERANGE || off > UINT_MAX)
		errx(1, "illegal offset -- %s", arg);
	if (*arg == '+') {
		*style = bytes ? FBYTES : FLINES;
		if (off != 0)
			off--;
	} else
		*style = bytes ? RBYTES : RLINES;
	return (off);
}

int
tail_main(int argc, char **argv)
{
	enum STYLE style = RLINES;
	unsigned long off = 10;
	bool first = true, qflag = false, vflag = false;
	int ch, rval = 0;

	/* Historical -10 and +10 forms. */
	if (argc > 1 && (argv[1][0] == '-' || argv[1][0] == '+') &&
	    isdigit(argv[1][1])) {
		off = offset(argv[1], false, &style);
		optind++;
	}
	while ((ch = getopt(argc, argv, "c:n:qv")) != -1)
		switch (ch) {
		case 'c':
		case 'n':
			off = offset(optarg, ch == 'c', &style);
			break;
		case 'q':
			qflag = true;
			vflag = false;
			break;
		case 'v':
			vflag = true;
			qflag = false;
			break;
		default:
			errx(1, "usage: tail [-qv] [-c [+|-]N | -n [+|-]N] [file ...]");
		}
	argc -= optind;
	argv += optind;
	do {
		const char *fn = argc ? *argv : "-";
		FILE *fp = strcmp(fn, "-") ? fopen(fn, "r") : stdin;
		if (fp == NULL) {
			warn("%s", fn);
			rval = 1;
			continue;
		}
		if (vflag || (argc > 1 && !qflag)) {
			if (printf("%s==> %s <==\n", first ? "" : "\n",
			    fp == stdin ? "standard input" : fn) < 0)
				err(1, "stdout");
			first = false;
		}
		rval |= forward(fp, fn, style, off);
		if (fp != stdin && fclose(fp)) {
			warn("%s", fn);
			rval = 1;
		}
	} while (argc && *++argv);
	if (fflush(stdout))
		err(1, "stdout");
	return (rval);
}
