/*
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1989, 1993
 *	The Regents of the University of California.  All rights reserved.
 *
 * This code is derived from software contributed to Berkeley by
 * Adam S. Moskowitz of Menlo Consulting and Marciano Pitargue.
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

// Adapted from FreeBSD usr.bin/cut/cut.c at b88a355f2f3d.
// C locale, byte delimiters and bounded stack storage. Compact each line
// in place so that selected columns can be written in one batch.
#include "bsd.h"

#define MAXLINE 1024

static int bflag, cflag, dflag, fflag, sflag, wflag;
static char dchar;
static size_t autostart, autostop, maxval;

static void
get_list(char *list, char *positions)
{
	size_t setautostart, start, stop;
	char *p;

	/* Select 1-based positions. Ranges can repeat and overlap. */
	while ((p = strsep(&list, ", \t")) != NULL) {
		setautostart = start = stop = 0;
		if (*p == '-') {
			++p;
			setautostart = 1;
		}
		if (isdigit((unsigned char)*p)) {
			start = stop = strtoul(p, &p, 10);
			if (setautostart && start > autostart)
				autostart = start;
		}
		if (*p == '-') {
			if (isdigit((unsigned char)p[1]))
				stop = strtoul(p + 1, &p, 10);
			if (*p == '-') {
				++p;
				if (!autostop || autostop > stop)
					autostop = stop;
			}
		}
		if (*p || stop < start)
			errx(1, "[-bcf] list: illegal list value");
		if (!stop || !start)
			errx(1, "[-bcf] list: values may not include zero");
		if (stop > MAXLINE)
			errx(1, "[-bcf] list: maximum position is %d", MAXLINE);
		if (maxval < stop)
			maxval = stop;
		while (start <= stop)
			positions[start++] = 1;
	}

	if (autostop && maxval > autostop)
		maxval = autostop;
	if (maxval < autostart)
		maxval = autostart;
	if (autostart)
		memset(positions + 1, 1, autostart);
}

static int
is_delim(char ch)
{
	if (wflag)
		return (ch == ' ' || ch == '\t');
	return (ch == dchar);
}

static size_t
f_cut(char *lbuf, size_t length, const char *positions)
{
	char *p, *out = lbuf, *end = lbuf + length;
	const char *pos;
	size_t field;
	int output = 0;

	for (p = lbuf; p < end; ++p) {
		if (is_delim(*p))
			break;
	}
	if (p == end)
		return (sflag ? 0 : length);
	if (end[-1] == '\n')
		--end;

	pos = positions + 1;
	for (field = maxval, p = lbuf; field; --field, ++pos) {
		if (*pos && output++)
			*out++ = dchar;
		while (p < end && !is_delim(*p)) {
			if (*pos)
				*out++ = *p;
			++p;
		}
		if (p == end)
			break;
		++p;
		if (wflag)
			while (p < end && is_delim(*p))
				++p;
	}
	if (field == 0 && autostop) {
		if (output)
			*out++ = dchar;
		while (p < end)
			*out++ = *p++;
	}
	*out++ = '\n';
	return ((size_t)(out - lbuf));
}

static size_t
b_cut(char *lbuf, size_t length, const char *positions)
{
	char *out = lbuf;
	size_t col;

	for (col = 0; col < length; ++col) {
		if (lbuf[col] == '\n')
			break;
		if (col < maxval ? positions[col + 1] : autostop)
			*out++ = lbuf[col];
	}
	*out++ = '\n';
	return ((size_t)(out - lbuf));
}

static int
process(FILE *fp, const char *fname, const char *positions)
{
	char line[MAXLINE + 1];
	int len;

	while ((len = readline(fp, line, sizeof(line))) > 0) {
		size_t n = fflag ? f_cut(line, len, positions) :
		    b_cut(line, len, positions);
		if (n && write(STDOUT_FILENO, line, n) != (ssize_t)n)
			err(1, "stdout");
	}
	if (len < 0) {
		warn("%s", fname);
		return (1);
	}
	return (0);
}

int
cut_main(int argc, char *argv[])
{
	FILE *fp;
	int ch, rval;
	char positions[MAXLINE + 1] = {0};

	dchar = '\t';
	while ((ch = getopt(argc, argv, "b:c:d:f:sw")) != -1)
		switch (ch) {
		case 'b':
			get_list(optarg, positions);
			bflag = 1;
			break;
		case 'c':
			get_list(optarg, positions);
			cflag = 1;
			break;
		case 'd':
			if (strlen(optarg) != 1)
				errx(1, "bad delimiter");
			dchar = *optarg;
			dflag = 1;
			break;
		case 'f':
			get_list(optarg, positions);
			fflag = 1;
			break;
		case 's':
			sflag = 1;
			break;
		case 'w':
			wflag = 1;
			break;
		default:
			goto usage;
		}
	argv += optind;

	if (fflag) {
		if (bflag || cflag || (wflag && dflag))
			goto usage;
	} else if (bflag + cflag != 1 || dflag || sflag || wflag)
		goto usage;

	rval = 0;
	if (*argv)
		for (; *argv; ++argv) {
			if (strcmp(*argv, "-") == 0)
				rval |= process(stdin, "stdin", positions);
			else {
				if (!(fp = fopen(*argv, "r"))) {
					warn("%s", *argv);
					rval = 1;
					continue;
				}
				rval |= process(fp, *argv, positions);
				(void)fclose(fp);
			}
		}
	else
		rval = process(stdin, "stdin", positions);
	return (rval);
usage:
	fprintf(stderr, "%s\n%s\n%s\n",
	    "usage: cut -b list [file ...]",
	    "       cut -c list [file ...]",
	    "       cut -f list [-s] [-w | -d delim] [file ...]");
	return (1);
}
