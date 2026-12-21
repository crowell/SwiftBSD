/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1991, 1993, 1994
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
 * FreeBSD bin/cp/utils.c at b88a355f2f3d. The regular file copy loop
 * uses a stack buffer sized to the VFS transfer limit. This entry point
 * accepts one source and one explicit destination, without FTS, metadata
 * copying or link handling. Resolve aliases before truncating the target.
 */
#include "bsd.h"

static ssize_t
copy_fallback(int from_fd, int to_fd)
{
	char buf[M_IO_MAX];
	ssize_t rcount, wresid, wcount;
	char *bufp;

	rcount = read(from_fd, buf, sizeof(buf));
	if (rcount <= 0)
		return (rcount);
	for (bufp = buf, wresid = rcount; wresid > 0;
	    bufp += wcount, wresid -= wcount) {
		wcount = write(to_fd, bufp, wresid);
		if (wcount < 0)
			return (-1);
		if (wcount == 0) {
			errno = EIO;
			return (-1);
		}
	}
	return (rcount);
}

static int
file_path(const char *path, char *abs)
{
	const char *leaf;
	int rc;

	if ((rc = m_absolute(path, abs)) < 0) {
		errno = -rc;
		warn("%s", path);
		return (1);
	}
	/* Never let lexical normalization turn a directory operand into
	 * a regular file that could be truncated. */
	leaf = strrchr(path, '/');
	leaf = leaf ? leaf + 1 : path;
	if (!*leaf || !strcmp(leaf, ".") || !strcmp(leaf, "..")) {
		warnx("%s: expected a file name", path);
		return (1);
	}
	return (0);
}

static int
copy_file(const char *from, const char *to)
{
	char src[PATH_MAX], dst[PATH_MAX];
	ssize_t wcount;
	int from_fd, rval, to_fd;

	if (file_path(from, src) || file_path(to, dst))
		return (1);
	if ((from_fd = open(src, O_RDONLY)) < 0) {
		warn("%s", from);
		return (1);
	}
	rval = 0;
	if (strcmp(src, dst) == 0) {
		warnx("%s and %s are identical (not copied).", to, from);
		rval = 1;
		goto done;
	}
	to_fd = open(dst, O_WRONLY | O_TRUNC | O_CREAT, 0666);
	if (to_fd == -1) {
		warn("%s", to);
		rval = 1;
		goto done;
	}

	do {
		wcount = copy_fallback(from_fd, to_fd);
	} while (wcount > 0);
	if (wcount < 0) {
		warn("%s -> %s", from, to);
		rval = 1;
	}
	if (close(to_fd)) {
		warn("%s", to);
		rval = 1;
	}

done:
	(void)close(from_fd);
	return (rval);
}

int
cp_main(int argc, char **argv)
{
	int ch, vflag, rval;

	vflag = 0;
	while ((ch = getopt(argc, argv, "v")) != -1) {
		if (ch != 'v')
			goto usage;
		vflag = 1;
	}
	argc -= optind;
	argv += optind;
	if (argc != 2)
		goto usage;
	rval = copy_file(argv[0], argv[1]);
	if (vflag && !rval && printf("%s -> %s\n", argv[0], argv[1]) < 0)
		err(1, "stdout");
	return (rval);

usage:
	(void)fprintf(stderr, "usage: cp [-v] source_file target_file\n");
	return (1);
}
