/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1980, 1987, 1991, 1993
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
 * SwiftBSD-M port of FreeBSD usr.bin/wc/wc.c at b88a355f2f3d.
 * Use the C locale, 32-bit counts and 256-byte reads from the VFS.
 * No multibyte mode (-m), Capsicum, libxo, fstat shortcut or SIGINFO.
 */
#include "bsd.h"

static const char *stdin_filename = "stdin";

static unsigned tlinect, twordct, tcharct, tlongline;
static bool doline, doword, dochar, dolongline;

static void	show_cnt(const char *file, unsigned linect, unsigned wordct,
		    unsigned charct, unsigned llct);
static int	cnt(const char *);
static void	usage(void);

int
wc_main(int argc, char *argv[])
{
	int ch, errors, total;

	while ((ch = getopt(argc, argv, "clwL")) != -1)
		switch((char)ch) {
		case 'l':
			doline = true;
			break;
		case 'w':
			doword = true;
			break;
		case 'c':
			dochar = true;
			break;
		case 'L':
			dolongline = true;
			break;
		case '?':
		default:
			usage();
		}
	argv += optind;
	argc -= optind;

	/* Wc's flags are on by default. */
	if (!(doline || doword || dochar || dolongline))
		doline = doword = dochar = true;

	errors = 0;
	total = 0;
	if (argc == 0) {
		if (cnt(NULL) != 0)
			++errors;
	} else {
		while (argc--) {
			if (cnt(*argv++) != 0)
				++errors;
			++total;
		}
	}

	if (total > 1) {
		show_cnt("total", tlinect, twordct, tcharct, tlongline);
	}

	if (fflush(stdout))
		err(1, "stdout");
	return (errors != 0);
}

static void
show_cnt(const char *file, unsigned linect, unsigned wordct,
    unsigned charct, unsigned llct)
{

	if (doline)
		printf(" %7u", linect);
	if (doword)
		printf(" %7u", wordct);
	if (dochar)
		printf(" %7u", charct);
	if (dolongline)
		printf(" %7u", llct);
	if (file != stdin_filename)
		printf(" %s", file);
	putchar('\n');
}

static int
cnt(const char *file)
{
	char buf[M_IO_MAX];
	const char *p;
	unsigned linect, wordct, charct, llct, tmpll;
	ssize_t len;
	int fd;
	unsigned char wch;
	bool gotsp;

	linect = wordct = charct = llct = tmpll = 0;
	if (file == NULL) {
		fd = STDIN_FILENO;
		file = stdin_filename;
	} else if ((fd = open(file, O_RDONLY)) < 0) {
		warn("%s: open", file);
		return (1);
	}
	/* The byte-only path works on pipes and pseudo-files too. */
	if (doword)
		goto word;
	while ((len = read(fd, buf, sizeof(buf))) != 0) {
		if (len < 0) {
			warn("%s: read", file);
			if (fd != STDIN_FILENO)
				(void)close(fd);
			return (1);
		}
		charct += len;
		if (doline || dolongline) {
			for (p = buf; len > 0; --len, ++p) {
				if (*p == '\n') {
					if (tmpll > llct)
						llct = tmpll;
					tmpll = 0;
					++linect;
				} else {
					tmpll++;
				}
			}
		}
	}
	if (doline)
		tlinect += linect;
	if (dochar)
		tcharct += charct;
	if (dolongline && llct > tlongline)
		tlongline = llct;
	show_cnt(file, linect, wordct, charct, llct);
	if (fd != STDIN_FILENO)
		(void)close(fd);
	return (0);

	/* Do it the hard way... */
word:	gotsp = true;
	while ((len = read(fd, buf, sizeof(buf))) != 0) {
		if (len < 0) {
			warn("%s: read", file);
			if (fd != STDIN_FILENO)
				(void)close(fd);
			return (1);
		}
		p = buf;
		while (len > 0) {
			wch = (unsigned char)*p;
			charct++;
			if (wch != '\n')
				tmpll++;
			--len;
			++p;
			if (wch == '\n') {
				if (tmpll > llct)
					llct = tmpll;
				tmpll = 0;
				++linect;
			}
			if (isspace(wch)) {
				gotsp = true;
			} else if (gotsp) {
				gotsp = false;
				++wordct;
			}
		}
	}
	if (doline)
		tlinect += linect;
	if (doword)
		twordct += wordct;
	if (dochar)
		tcharct += charct;
	if (dolongline && llct > tlongline)
		tlongline = llct;
	show_cnt(file, linect, wordct, charct, llct);
	if (fd != STDIN_FILENO)
		(void)close(fd);
	return (0);
}

static void
usage(void)
{
	fprintf(stderr, "usage: wc [-cLlw] [file ...]\n");
	exit(1);
}
