/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1989, 1993
 *	The Regents of the University of California.  All rights reserved.
 *
 * This code is derived from software contributed to Berkeley by
 * Case Larsen.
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

// Adapted from FreeBSD usr.bin/uniq/uniq.c at b88a355f2f3d.
// Keep the adjacent-run algorithm and first spelling in each run. Bound
// input storage and use C-locale bytes, short options and 32-bit counts.
#include "bsd.h"

static bool cflag, dflag, uflag, iflag;
static unsigned numchars, numfields, repeats;

static unsigned
number(const char *s)
{
	char *end;
	long n;

	errno = 0;
	n = strtol(s, &end, 10);
	if (s == end || *end != '\0' || errno || n < 0)
		errx(1, "invalid skip count: %s", s);
	return ((unsigned)n);
}

static bool
blank(char c)
{
	return (c == ' ' || c == '\t');
}

static const char *
skip(const char *str)
{
	unsigned nchars, nfields;

	for (nfields = 0; *str != '\0' && nfields++ != numfields; ) {
		while (blank(*str))
			str++;
		while (*str != '\0' && !blank(*str))
			str++;
	}
	for (nchars = numchars; nchars-- && *str != '\0'; ++str)
		;
	return (str);
}

static int
inlcmp(const char *s1, const char *s2)
{
	int c1, c2;

	s1 = skip(s1);
	s2 = skip(s2);
	do {
		c1 = (unsigned char)*s1++;
		c2 = (unsigned char)*s2++;
		/* The last line may not end with a newline. */
		if (c1 == '\n')
			c1 = '\0';
		if (c2 == '\n')
			c2 = '\0';
		if (iflag) {
			c1 = tolower(c1);
			c2 = tolower(c2);
		}
	} while (c1 == c2 && c1 != '\0');
	return (c1 - c2);
}

static void
show(FILE *ofp, const char *str)
{
	if (cflag && fprintf(ofp, "%4u ", repeats + 1) < 0)
		err(1, "output");
	if (fputs(str, ofp) == EOF)
		err(1, "output");
}

int
uniq_main(int argc, char *argv[])
{
	FILE *ifp, *ofp;
	int ch, n;
	char b1[1025], b2[1025], *prevline = b1, *thisline = b2, *p;
	const char *ifn, *ofn;

	while ((ch = getopt(argc, argv, "cdif:s:u")) != -1)
		switch (ch) {
		case 'c':
			cflag = true;
			break;
		case 'd':
			dflag = true;
			break;
		case 'i':
			iflag = true;
			break;
		case 'f':
			numfields = number(optarg);
			break;
		case 's':
			numchars = number(optarg);
			break;
		case 'u':
			uflag = true;
			break;
		default:
			goto usage;
		}

	argc -= optind;
	argv += optind;
	if (argc > 2 || (dflag && uflag))
		goto usage;

	ifp = stdin;
	ifn = "stdin";
	ofp = stdout;
	ofn = "stdout";
	if (argc > 0 && strcmp(argv[0], "-") != 0) {
		ifn = argv[0];
		if ((ifp = fopen(ifn, "r")) == NULL)
			err(1, "%s", ifn);
	}
	if (argc > 1) {
		ofn = argv[1];
		if (ifp != stdin && strcmp(ifn, ofn) == 0)
			errx(1, "input and output must differ");
		if ((ofp = fopen(ofn, "w")) == NULL)
			err(1, "%s", ofn);
	}

	n = readline(ifp, prevline, sizeof(b1));
	if (n <= 0)
		goto out;
	if (memchr(prevline, '\0', (size_t)n))
		errx(1, "%s: NUL in text", ifn);
	if (!cflag && !dflag && !uflag)
		show(ofp, prevline);
	while ((n = readline(ifp, thisline, sizeof(b2))) > 0) {
		if (memchr(thisline, '\0', (size_t)n))
			errx(1, "%s: NUL in text", ifn);
		if (inlcmp(thisline, prevline)) {
			if (!cflag && !dflag && !uflag)
				show(ofp, thisline);
			else if ((!dflag || (cflag && repeats > 0)) &&
			    (!uflag || repeats == 0))
				show(ofp, prevline);
			p = prevline;
			prevline = thisline;
			thisline = p;
			repeats = 0;
		} else {
			if (dflag && !cflag && repeats == 0)
				show(ofp, prevline);
			if (repeats == UINT_MAX - 1)
				errx(1, "run too long");
			++repeats;
		}
	}
	if (n == 0 && (cflag || dflag || uflag) &&
	    (!dflag || (cflag && repeats > 0)) &&
	    (!uflag || repeats == 0))
		show(ofp, prevline);

out:
	if (n < 0)
		err(1, "%s", ifn);
	if (ifp != stdin)
		(void)fclose(ifp);
	if ((ofp == stdout ? fflush(ofp) : fclose(ofp)) != 0)
		err(1, "%s", ofn);
	return (0);
usage:
	fprintf(stderr, "usage: uniq [-cdiu] [-f fields] [-s chars] "
	    "[input [output]]\n");
	return (1);
}
