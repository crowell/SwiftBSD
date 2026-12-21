/*
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1980, 1987, 1992, 1993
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
 * SwiftBSD-M port of FreeBSD usr.bin/head/head.c at b88a355f2f3d.
 * Use buffered VFS streams instead of getline and Casper. Accept positive
 * decimal counts and the short options. No suffixes or long options.
 */
#include "bsd.h"

/*
 * head - give the first few lines of a stream or of each of a set of files
 *
 * Bill Joy UCB August 24, 1977
 */

static int head(FILE *, int, int, const char *);
static int parse_count(const char *, const char *);
static void usage(void);

int
head_main(int argc, char *argv[])
{
	FILE *fp;
	int bytecnt, linecnt;
	int ch, first, eval;
	int qflag = 0;
	int vflag = 0;

	linecnt = -1;
	eval = 0;
	bytecnt = -1;

	/* Accept the traditional -NUMBER syntax before modern options. */
	while (argc > 1 && argv[1][0] == '-' && isdigit(argv[1][1])) {
		linecnt = parse_count(argv[1] + 1, "line");
		argv++;
		argc--;
	}
	while ((ch = getopt(argc, argv, "n:c:qv")) != -1) {
		switch(ch) {
		case 'c':
			bytecnt = parse_count(optarg, "byte");
			break;
		case 'n':
			linecnt = parse_count(optarg, "line");
			break;
		case 'q':
			qflag = 1;
			vflag = 0;
			break;
		case 'v':
			qflag = 0;
			vflag = 1;
			break;
		case '?':
		default:
			usage();
			/* NOTREACHED */
		}
	}
	argc -= optind;
	argv += optind;

	if (linecnt != -1 && bytecnt != -1)
		errx(1, "can't combine line and byte counts");
	if (linecnt == -1)
		linecnt = 10;
	if (*argv != NULL) {
		for (first = 1; *argv != NULL; ++argv) {
			if ((fp = fopen(*argv, "r")) == NULL) {
				warn("%s", *argv);
				eval = 1;
				continue;
			}
			if (vflag || (qflag == 0 && argc > 1)) {
				(void)printf("%s==> %s <==\n",
				    first ? "" : "\n", *argv);
				first = 0;
			}
			eval |= head(fp, linecnt, bytecnt, *argv);
			(void)fclose(fp);
		}
	} else
		eval = head(stdin, linecnt, bytecnt, "stdin");

	if (fflush(stdout))
		err(1, "stdout");
	return (eval);
}

static int
parse_count(const char *arg, const char *kind)
{
	char *end;
	long count;

	errno = 0;
	count = strtol(arg, &end, 10);
	if (errno == ERANGE || *end || count <= 0 || count > INT_MAX)
		errx(1, "illegal %s count -- %s", kind, arg);
	return ((int)count);
}

/* Buffered stdio keeps long lines bounded and preserves embedded NULs. */
static int
head(FILE *fp, int linecnt, int bytecnt, const char *name)
{
	int ch;

	while (linecnt && bytecnt && (ch = getc(fp)) != EOF) {
		if (putchar(ch) == EOF)
			err(1, "stdout");
		if (bytecnt != -1)
			bytecnt--;
		else if (ch == '\n')
			linecnt--;
	}
	if (ferror(fp)) {
		warn("%s", name);
		return (1);
	}
	return (0);
}

static void
usage(void)
{

	(void)fprintf(stderr, "usage: head [-qv] [-n lines | -c bytes] [file ...]\n");
	exit(1);
}
