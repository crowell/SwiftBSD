/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1987, 1992, 1993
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

// Adapted from FreeBSD usr.bin/rev/rev.c at b88a355f2f3d.
// Use the C locale, a bounded line buffer and a single bulk write per line.
#include "bsd.h"

int
rev_main(int argc, char *argv[])
{
	const char *filename;
	char line[1025], *p, *t, tmp;
	FILE *fp;
	int len, rval;

	if (getopt(argc, argv, "") != -1) {
		fprintf(stderr, "usage: rev [file ...]\n");
		return (1);
	}
	argv += optind;

	rval = 0;
	do {
		fp = stdin;
		filename = "stdin";
		if (*argv) {
			filename = *argv++;
			if (strcmp(filename, "-") != 0 &&
			    (fp = fopen(filename, "r")) == NULL) {
				warn("%s", filename);
				rval = 1;
				continue;
			}
		}
		while ((len = readline(fp, line, sizeof(line))) > 0) {
			if (line[len - 1] == '\n')
				--len;
			for (p = line, t = line + len; t - p > 1; ++p) {
				--t;
				tmp = *p;
				*p = *t;
				*t = tmp;
			}
			line[len++] = '\n';
			if (write(STDOUT_FILENO, line, len) != len)
				err(1, "stdout");
		}
		if (len < 0) {
			warn("%s", filename);
			rval = 1;
		}
		if (fp != stdin)
			(void)fclose(fp);
	} while (*argv);
	return (rval);
}
