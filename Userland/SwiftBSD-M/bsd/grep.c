/*	$NetBSD: grep.c,v 1.6 2011/04/18 03:48:23 joerg Exp $	*/
/*	$OpenBSD: grep.c,v 1.42 2010/07/02 22:18:03 tedu Exp $	*/

/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 1999 James Howard and Dag-Erling Smørgrav
 * Copyright (C) 2008-2009 Gabor Kovesdan <gabor@FreeBSD.org>
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

/*	$NetBSD: util.c,v 1.9 2011/02/27 17:33:37 joerg Exp $	*/
/*	$OpenBSD: util.c,v 1.39 2010/07/02 22:18:03 tedu Exp $	*/

/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (c) 1999 James Howard and Dag-Erling Smørgrav
 * Copyright (C) 2008-2010 Gabor Kovesdan <gabor@FreeBSD.org>
 * Copyright (C) 2017 Kyle Evans <kevans@FreeBSD.org>
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
 * OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 * HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
 * OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */

// Adapted from FreeBSD usr.bin/grep/{grep,util}.c at b88a355f2f3d.
// Retain per-file selection, counts and exit status. A bounded byte matcher
// handles one literal pattern. No regular expression engine is linked.
#include "bsd.h"

static bool cflag, hflag, Hflag, iflag, lflag, nflag, qflag, sflag, vflag, xflag;
static bool file_err;
static const char *pattern;
static size_t patlen;

static bool
procline(const char *s, size_t len)
{
	size_t i, j;

	if (patlen > len || (xflag && patlen != len))
		return (false);
	for (i = 0; i <= len - patlen; ++i) {
		for (j = 0; j < patlen; ++j) {
			int a = (unsigned char)s[i + j];
			int b = (unsigned char)pattern[j];
			if (iflag ? tolower(a) != tolower(b) : a != b)
				break;
		}
		if (j == patlen)
			return (true);
	}
	return (false);
}

static bool
procfile(const char *fn)
{
	FILE *f;
	char line[1025];
	unsigned lines = 0, line_no = 0;
	int len = 0;

	if (strcmp(fn, "-") == 0) {
		fn = "(standard input)";
		f = stdin;
	} else
		f = fopen(fn, "r");
	if (f == NULL) {
		file_err = true;
		if (!sflag)
			warn("%s", fn);
		return (false);
	}

	while (lines == 0 || !(lflag || qflag)) {
		len = readline(f, line, sizeof(line));
		if (len <= 0)
			break;
		if (line[len - 1] == '\n')
			--len;
		++line_no;
		if (procline(line, (size_t)len) == vflag)
			continue;
		++lines;
		if (cflag || qflag || lflag)
			continue;
		if (!hflag)
			printf("%s:", fn);
		if (nflag)
			printf("%u:", line_no);
		line[len++] = '\n';
		if (write(STDOUT_FILENO, line, len) != len)
			err(2, "stdout");
	}
	if (len < 0) {
		file_err = true;
		if (!sflag)
			warn("%s", fn);
	}
	if (f != stdin)
		(void)fclose(f);

	if (cflag && !qflag) {
		if (!hflag)
			printf("%s:", fn);
		printf("%u\n", lines);
	}
	if (lflag && !qflag && lines != 0)
		printf("%s\n", fn);
	return (lines != 0);
}

int
grep_main(int argc, char *argv[])
{
	bool matched;
	int c;

	while ((c = getopt(argc, argv, "FcHhilnqsvx")) != -1)
		switch (c) {
		case 'F':
			break;
		case 'c':
			cflag = true;
			lflag = false;
			break;
		case 'H':
			Hflag = true;
			hflag = false;
			break;
		case 'h':
			hflag = true;
			Hflag = false;
			break;
		case 'i':
			iflag = true;
			break;
		case 'l':
			lflag = true;
			cflag = false;
			break;
		case 'n':
			nflag = true;
			break;
		case 'q':
			qflag = true;
			break;
		case 's':
			sflag = true;
			break;
		case 'v':
			vflag = true;
			break;
		case 'x':
			xflag = true;
			break;
		default:
			goto usage;
		}
	argc -= optind;
	argv += optind;
	if (argc == 0)
		goto usage;
	pattern = *argv++;
	patlen = strlen(pattern);
	--argc;

	if ((argc == 0 || argc == 1) && !Hflag)
		hflag = true;
	if (argc == 0)
		matched = procfile("-");
	else
		for (matched = false; argc--; ++argv) {
			if (procfile(*argv)) {
				matched = true;
				if (qflag)
					break;
			}
		}
	if (fflush(stdout) != 0)
		err(2, "stdout");
	return (matched ? (file_err && !qflag ? 2 : 0) : (file_err ? 2 : 1));
usage:
	fprintf(stderr, "usage: grep [-FcHhilnqsvx] literal [file ...]\n");
	return (2);
}
