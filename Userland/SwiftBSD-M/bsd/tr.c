/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1988, 1993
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
 * Copyright (c) 1991, 1993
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

/* SwiftBSD-M port of FreeBSD usr.bin/tr/{tr,str}.c at b88a355f2f3d.
 * Use ordered byte sets and a single streaming loop in place of allocated
 * wide-character maps. Both complement options use byte order here.
 */
#include "bsd.h"

#define NBYTE 256

static _Noreturn void
usage(void)
{
	errx(1, "usage: tr [-Ccdsu] string1 [string2]");
}

/* Read one value, including str.c's octal and backslash escapes. */
static int
value(const char **sp)
{
	const char *s = *sp;
	int ch = (unsigned char)*s++, cnt, val;

	if (ch == '\\') {
		for (cnt = val = 0; cnt < 3; cnt++) {
			ch = (unsigned char)*s;
			if (ch < '0' || ch > '7')
				break;
			val = val * 8 + ch - '0';
			s++;
		}
		if (cnt) {
			if (val >= NBYTE)
				errx(1, "octal value out of range");
			ch = val;
		} else {
			if (*s)
				s++;
			switch (ch) {
			case 'a': ch = '\a'; break;
			case 'b': ch = '\b'; break;
			case 'f': ch = '\f'; break;
			case 'n': ch = '\n'; break;
			case 'r': ch = '\r'; break;
			case 't': ch = '\t'; break;
			case 'v': ch = '\v'; break;
			case '\0': ch = '\\'; break;
			}
		}
	}
	*sp = s;
	return (ch);
}

/* Expand ASCII classes using the same parser as ordinary ranges. */
static const char *
class_ranges(const char **sp)
{
	const char *name = *sp + 2;
	const char *end = strstr(name, ":]");
	if (end == NULL)
		errx(1, "unterminated class");
	*sp = end + 2;
#define CLASS(s) (end - name == sizeof(s) - 1 && !strncmp(name, s, sizeof(s) - 1))
	if (CLASS("alnum")) return "0-9A-Za-z";
	if (CLASS("alpha")) return "A-Za-z";
	if (CLASS("blank")) return "\t ";
	if (CLASS("cntrl")) return "\\000-\\037\\177";
	if (CLASS("digit")) return "0-9";
	if (CLASS("graph")) return "!-~";
	if (CLASS("lower")) return "a-z";
	if (CLASS("print")) return " -~";
	if (CLASS("punct")) return "!-/:-@[-\x60{-~";
	if (CLASS("space")) return "\t-\r ";
	if (CLASS("upper")) return "A-Z";
	if (CLASS("xdigit")) return "0-9A-Fa-f";
#undef CLASS
	errx(1, "unknown class");
}

static int
expand(const char *s, unsigned char *set)
{
	const char *resume = NULL;
	int first, last, n = 0;

	while (*s) {
		if (s[0] == '[' && s[1] == ':') {
			const char *ranges = class_ranges(&s);
			resume = s;
			s = ranges;
		}
		first = last = value(&s);
		if (s[0] == '-' && s[1]) {
			s++;
			last = value(&s);
			if (last < first)
				errx(1, "reversed range");
		}
		do {
			if (n == NBYTE)
				errx(1, "set exceeds 256 bytes");
			set[n++] = first++;
		} while (first <= last);
		if (!*s && resume) {
			s = resume;
			resume = NULL;
		}
	}
	return (n);
}

int
tr_main(int argc, char **argv)
{
	unsigned char s1[NBYTE], s2[NBYTE], map[NBYTE];
	bool delete[NBYTE] = {0}, squeeze[NBYTE] = {0};
	int ch, lastch, i, n1, n2;
	int cflag = 0, dflag = 0, sflag = 0;

	while ((ch = getopt(argc, argv, "Ccdsu")) != -1)
		switch (ch) {
		case 'C':
		case 'c':
			cflag = 1;
			break;
		case 'd':
			dflag = 1;
			break;
		case 's':
			sflag = 1;
			break;
		case 'u':
			setbuf(stdout, NULL);
			break;
		default:
			usage();
		}
	argc -= optind;
	argv += optind;
	if (argc < 1 || argc > 2 || (dflag && argc != 1 + sflag) ||
	    (!dflag && !sflag && argc != 2))
		usage();

	n1 = expand(argv[0], s1);
	if (cflag) {
		/* Borrow map as a membership table before initializing it. */
		memset(map, 0, sizeof(map));
		for (i = 0; i < n1; i++)
			map[s1[i]] = 1;
		for (i = n1 = 0; i < NBYTE; i++)
			if (!map[i])
				s1[n1++] = i;
	}
	for (i = 0; i < NBYTE; i++)
		map[i] = i;
	if (argc == 2) {
		n2 = expand(argv[1], s2);
		if (!dflag) {
			if (!n2)
				errx(1, "empty string2");
			/* BSD squeezes the whole second set in complement mode. */
			if (!cflag && n2 > n1)
				n2 = n1;
			/* If string2 runs out, repeat its last character. */
			for (i = 0; i < n1; i++)
				map[s1[i]] = s2[i < n2 ? i : n2 - 1];
		}
		if (sflag)
			for (i = 0; i < n2; i++)
				squeeze[s2[i]] = true;
	}
	if (dflag || argc == 1)
		for (i = 0; i < n1; i++)
			(dflag ? delete : squeeze)[s1[i]] = true;

	for (lastch = EOF; (ch = getchar()) != EOF;) {
		if (delete[ch])
			continue;
		ch = map[ch];
		if (lastch != ch || !squeeze[ch]) {
			lastch = ch;
			if (putchar(ch) == EOF)
				err(1, "stdout");
		}
	}
	if (ferror(stdin))
		err(1, "stdin");
	if (fflush(stdout))
		err(1, "stdout");
	return (0);
}
