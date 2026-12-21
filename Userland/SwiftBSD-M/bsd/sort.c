/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright (C) 2009 Gabor Kovesdan <gabor@FreeBSD.org>
 * Copyright (C) 2012 Oleg Moskalenko <mom040267@gmail.com>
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

/*
 * SwiftBSD-M adaptation of FreeBSD usr.bin/sort/{sort,coll}.c, b88a355f2f3d.
 * Use single-key C-locale comparisons. Keep the decimal comparison in
 * read_number and numcoll_impl, with slices of the input for digit strings.
 * Replace wide strings, temporary files and parallel sorting with a bounded
 * stable insertion sort of line offsets. No heap or writable global data.
 */
#include "bsd.h"

#define MAX_LINES 256
#define MAX_BYTES 3072		/* Excludes record separators. */

struct line {
	uint16_t start, length;
};

struct sort_list {
	unsigned char data[MAX_BYTES];
	struct line lines[MAX_LINES];
	size_t count, used;
	bool bflag, fflag, nflag, rflag, sflag, uflag;
};

struct string {
	const unsigned char *p, *end;
};

static void
skip_blanks(struct string *s)
{
	while (s->p < s->end && (*s->p == ' ' || *s->p == '\t'))
		s->p++;
}

static int
str_compare(struct string a, struct string b, bool fold)
{
	while (a.p < a.end && b.p < b.end) {
		int c1 = *a.p++, c2 = *b.p++;
		if (fold) {
			c1 = toupper(c1);
			c2 = toupper(c2);
		}
		if (c1 != c2)
			return (c1 - c2);
	}
	return ((a.p < a.end) - (b.p < b.end));
}

struct number {
	int sign;
	struct string main, frac;
};

static struct number
read_number(struct string s)
{
	struct number n;

	skip_blanks(&s);
	n.sign = 1;
	if (s.p < s.end && *s.p == '-') {
		n.sign = -1;
		s.p++;
	}
	while (s.p < s.end && *s.p == '0')
		s.p++;
	n.main.p = s.p;
	while (s.p < s.end && isdigit(*s.p))
		s.p++;
	n.main.end = s.p;

	n.frac.p = n.frac.end = s.p;
	if (s.p < s.end && *s.p == '.') {
		n.frac.p = ++s.p;
		while (s.p < s.end && isdigit(*s.p))
			s.p++;
		while (s.p > n.frac.p && s.p[-1] == '0')
			s.p--;
		n.frac.end = s.p;
	}
	if (n.main.p == n.main.end && n.frac.p == n.frac.end)
		n.sign = 0;
	return (n);
}

static int
numcoll_impl(struct string a, struct string b)
{
	struct number x = read_number(a), y = read_number(b);
	int main1 = x.main.end - x.main.p, main2 = y.main.end - y.main.p;
	int cmp_res;

	if (x.sign != y.sign)
		return (x.sign - y.sign);
	/* With leading zeros removed, a longer integer part is larger. */
	if (main1 != main2)
		cmp_res = main1 - main2;
	else
		cmp_res = str_compare(x.main, y.main, false);
	if (!cmp_res)
		cmp_res = str_compare(x.frac, y.frac, false);
	return (x.sign < 0 ? -cmp_res : cmp_res);
}

static int
compare(const struct sort_list *list, struct line a, struct line b)
{
	const unsigned char *data = list->data;
	struct string s1 = { data + a.start, data + a.start + a.length };
	struct string s2 = { data + b.start, data + b.start + b.length };
	int cmp;

	if (list->nflag)
		cmp = numcoll_impl(s1, s2);
	else {
		struct string k1 = s1, k2 = s2;
		if (list->bflag) {
			skip_blanks(&k1);
			skip_blanks(&k2);
		}
		cmp = str_compare(k1, k2, list->fflag);
	}
	/* Break ties by the original line unless equal keys must stay equal. */
	if (!cmp && !list->sflag && !list->uflag &&
	    (list->bflag || list->fflag || list->nflag))
		cmp = str_compare(s1, s2, false);
	return (list->rflag ? -cmp : cmp);
}

static void
add_line(struct sort_list *list, size_t start)
{
	struct line item = { start, list->used - start };
	size_t lo = 0, hi = list->count;

	/* Insert after equal keys. For -u, keep only the first occurrence. */
	while (lo < hi) {
		size_t mid = (lo + hi) / 2;
		int cmp = compare(list, item, list->lines[mid]);
		if (!cmp && list->uflag) {
			list->used = start;
			return;
		}
		if (cmp < 0)
			hi = mid;
		else
			lo = mid + 1;
	}
	if (list->count == MAX_LINES)
		errx(1, "input exceeds %d lines", MAX_LINES);
	memmove(list->lines + lo + 1, list->lines + lo,
	    (list->count - lo) * sizeof(item));
	list->lines[lo] = item;
	list->count++;
}

static void
read_file(struct sort_list *list, const char *name)
{
	FILE *fp;
	size_t start = list->used;
	int ch;

	fp = strcmp(name, "-") ? fopen(name, "r") : stdin;
	if (!fp)
		err(1, "%s", name);
	while ((ch = getc(fp)) != EOF) {
		if (ch == '\n') {
			add_line(list, start);
			start = list->used;
		} else {
			if (list->used == MAX_BYTES)
				errx(1, "input exceeds %d data bytes", MAX_BYTES);
			list->data[list->used++] = ch;
		}
	}
	if (ferror(fp))
		err(1, "%s", name);
	if (list->used != start)
		add_line(list, start);
	if (fp != stdin && fclose(fp))
		err(1, "%s", name);
}

int
sort_main(int argc, char **argv)
{
	struct sort_list list;
	int ch;

	list.count = list.used = 0;
	list.bflag = list.fflag = list.nflag = false;
	list.rflag = list.sflag = list.uflag = false;
	while ((ch = getopt(argc, argv, "bfnrsu")) != -1)
		switch (ch) {
		case 'b': list.bflag = true; break;
		case 'f': list.fflag = true; break;
		case 'n': list.nflag = true; break;
		case 'r': list.rflag = true; break;
		case 's': list.sflag = true; break;
		case 'u': list.uflag = true; break;
		default:
			errx(1, "usage: sort [-bfnrsu] [file ...]");
		}
	if (optind == argc)
		read_file(&list, "-");
	for (int i = optind; i < argc; i++)
		read_file(&list, argv[i]);

	for (size_t i = 0; i < list.count; i++) {
		struct line line = list.lines[i];
		for (size_t j = 0; j < line.length; j++)
			if (putchar(list.data[line.start + j]) == EOF)
				err(1, "stdout");
		if (putchar('\n') == EOF)
			err(1, "stdout");
	}
	if (fflush(stdout))
		err(1, "stdout");
	return (0);
}
