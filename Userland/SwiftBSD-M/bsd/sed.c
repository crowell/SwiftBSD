/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright (c) 1992 Diomidis Spinellis.
 * Copyright (c) 1992, 1993, 1994
 *	The Regents of the University of California.  All rights reserved.
 *
 * This code is derived from software contributed to Berkeley by
 * Diomidis Spinellis of Imperial College, University of London.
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

/* Adapted from FreeBSD usr.bin/sed/process.c at b88a355f2f3d.
 * Keep the edit cycle, address ranges and substitution semantics. SwiftBSD-M
 * supplies its own bounded script parser and byte matcher in place of regex(3).
 */
#include "bsd.h"

#define MAXLINE 1024
#define MAXCMD 12
#define MAXATOM 96
#define MAXSET 8

struct atom {
	unsigned char c, set;
	bool any, star;
};

struct expr {
	unsigned char start, count;
	bool bol, eol;
};

struct addr {
	unsigned line;
	struct expr re;
};

struct command {
	struct addr a1, a2;
	struct expr re;
	const char *replacement, *end;
	char code;
	bool nonsel, inrange, global, print;
};

struct program {
	struct command cmd[MAXCMD];
	struct atom atoms[MAXATOM];
	unsigned char sets[MAXSET][32];
	int ncmd, natom, nset;
	bool nflag, lookahead;
	struct expr *previous;
};

struct line {
	char text[MAXLINE + 1];
	bool newline;
};

static _Noreturn void
syntax(void)
{
	errx(1, "invalid or unsupported script");
}

static const char *
blank(const char *s)
{
	while (*s == ' ' || *s == '\t')
		s++;
	return (s);
}

static unsigned char
escaped(char ch)
{
	switch (ch) {
	case 'n': return ('\n');
	case 't': return ('\t');
	case 'r': return ('\r');
	case '\0': syntax();
	default: return (ch);
	}
}

static const char *
bracket(struct program *p, const char *s, struct atom *a)
{
	unsigned char *set;
	int lo, hi;
	bool negate = *s == '^';

	if (p->nset == MAXSET)
		errx(1, "too many bracket expressions");
	set = p->sets[p->nset++];
	a->set = p->nset;
	if (negate)
		s++;
	do {
		if (!*s || (s[0] == '[' && s[1] == ':'))
			syntax();
		lo = hi = (unsigned char)*s++;
		if (s[0] == '-' && s[1] != ']' && s[1]) {
			hi = (unsigned char)s[1];
			s += 2;
			if (hi < lo)
				syntax();
		}
		for (; lo <= hi; lo++)
			set[lo / 8] |= 1u << (lo % 8);
	} while (*s != ']');
	if (negate)
		for (int i = 0; i < 32; i++)
			set[i] = ~set[i];
	return (s + 1);
}

static const char *
pattern(struct program *p, const char *s, struct expr *re)
{
	char delim = *s++;

	if (!delim || delim == '\\' || delim == '\n')
		syntax();
	re->start = p->natom + 1;
	if (*s == '^' && *s != delim) {
		re->bol = true;
		s++;
	}
	while (*s != delim) {
		if (!*s)
			syntax();
		if (*s == '$' && s[1] == delim) {
			re->eol = true;
			s++;
			break;
		}
		if (p->natom == MAXATOM)
			errx(1, "pattern too long");
		struct atom *a = &p->atoms[p->natom++];
		re->count++;
		a->c = *s++;
		if (a->c == '[')
			s = bracket(p, s, a);
		else if (a->c == '.')
			a->any = true;
		else if (a->c == '\\') {
			if (*s != delim && (isdigit((unsigned char)*s) ||
			    strchr("(){}", *s)))
				syntax();
			a->c = escaped(*s++);
		}
		if (*s == '*' && *s != delim) {
			a->star = true;
			s++;
		}
	}
	return (s + 1);
}

static const char *
address(struct program *p, const char *s, struct addr *a)
{
	if (*s == '/')
		return (pattern(p, s, &a->re));
	if (*s == '$') {
		p->lookahead = true;
		a->line = UINT_MAX;
		return (s + 1);
	}
	if (isdigit((unsigned char)*s)) {
		char *end;
		unsigned long n = strtoul(s, &end, 10);
		if (!n || n >= UINT_MAX)
			syntax();
		a->line = n;
		return (end);
	}
	return (s);
}

static void
compile(struct program *p, const char *s)
{
	for (;;) {
		s = blank(s);
		if (!*s || *s == '#')
			return;
		if (*s == ';' || *s == '\n') {
			s++;
			continue;
		}
		if (p->ncmd == MAXCMD)
			errx(1, "too many commands");
		struct command *cp = &p->cmd[p->ncmd++];
		const char *begin = s;
		s = address(p, s, &cp->a1);
		if (s != begin && *blank(s) == ',') {
			begin = blank(blank(s) + 1);
			s = address(p, begin, &cp->a2);
			if (s == begin)
				syntax();
		}
		s = blank(s);
		if (*s == '!') {
			cp->nonsel = true;
			s = blank(s + 1);
		}
		cp->code = *s++;
		if (cp->code == 's') {
			char delim = *s;
			s = pattern(p, s, &cp->re);
			cp->replacement = s;
			for (; *s != delim; s++) {
				if (!*s)
					syntax();
				if (*s == '\\' && (!*++s || isdigit((unsigned char)*s)))
					syntax();
			}
			cp->end = s++;
			while (*s == 'g' || *s == 'p') {
				if (*s++ == 'g')
					cp->global = true;
				else
					cp->print = true;
			}
		} else if (!cp->code || !strchr("pdq=", cp->code))
			syntax();
		s = blank(s);
		if (*s && *s != ';' && *s != '\n')
			syntax();
	}
}

/*
 * Track the earliest possible start of each matching prefix at this byte.
 * Extending a star reuses the same prefix, skipping it uses the preceding
 * prefix. This yields leftmost-longest matches without recursive backtracking.
 */
static bool
match(struct program *p, struct expr *re, const char *s, int offset,
    int *start, int *end)
{
	uint16_t starts[MAXATOM + 1];
	int best = UINT16_MAX;

	if (!re->count && !re->bol && !re->eol) {
		if (!(re = p->previous))
			errx(1, "no previous expression");
	}
	p->previous = re;
	if (re->bol && offset)
		return (false);
	memset(starts, 0xff, sizeof(starts));
	for (int i = offset;; i++) {
		unsigned char c = i == offset ? 0 : s[i - 1];
		int prev = starts[0];
		int first = starts[0] = re->bol && i ? UINT16_MAX : i;
		for (int j = 1; j <= re->count; j++) {
			const struct atom *a = &p->atoms[re->start + j - 2];
			bool ok = a->set ? (p->sets[a->set - 1][c / 8] &
			    (1u << (c % 8))) != 0 : (a->any || c == a->c);
			int old = starts[j];
			int pos = ok ? (a->star ? old : prev) : UINT16_MAX;
			if (a->star && starts[j - 1] < pos)
				pos = starts[j - 1];
			starts[j] = pos;
			if (pos < first)
				first = pos;
			prev = old;
		}
		int pos = starts[re->count];
		if (pos != UINT16_MAX && pos <= best && (!re->eol || !s[i])) {
			best = pos;
			*start = best;
			*end = i;
		}
		if (!s[i] || first == UINT16_MAX || first > best)
			break;
	}
	return (best != UINT16_MAX);
}

static bool
selected(struct program *p, struct addr *a, unsigned n, bool last, char *ps)
{
	int start, end;
	if (a->re.start)
		return (match(p, &a->re, ps, 0, &start, &end));
	return (!a->line || (a->line == UINT_MAX ? last : a->line == n));
}

static bool
applies(struct program *p, struct command *cp, unsigned n, bool last, char *ps)
{
	bool r;
	if (cp->inrange) {
		r = true;
		if (selected(p, &cp->a2, n, last, ps))
			cp->inrange = false;
		else if (cp->a2.line && cp->a2.line < n)
			cp->inrange = r = false;
	} else {
		r = selected(p, &cp->a1, n, last, ps);
		if (r && (cp->a2.re.start || cp->a2.line > n))
			cp->inrange = true;
	}
	return (cp->nonsel ? !r : r);
}

static void
append(char *ss, int *len, const char *s, int n)
{
	if (*len + n > MAXLINE)
		errx(1, "substitution exceeds %d bytes", MAXLINE);
	memcpy(ss + *len, s, n);
	*len += n;
}

static bool
substitute(struct program *p, struct command *cp, char *ps)
{
	char ss[MAXLINE + 1];
	int start, end, len = 0, le = 0;
	bool lastempty = true;

	if (!match(p, &cp->re, ps, 0, &start, &end))
		return (false);
	do {
		append(ss, &len, ps + le, start - le);
		/* Skip zero-length matches right after other matches. */
		if (lastempty || start != le || start != end) {
			for (const char *s = cp->replacement; s < cp->end; s++) {
				if (*s == '&')
					append(ss, &len, ps + start, end - start);
				else {
					char c = *s == '\\' ? escaped(*++s) : *s;
					append(ss, &len, &c, 1);
				}
			}
		}
		le = end;
		lastempty = start == end;
		if (lastempty) {
			if (!ps[le])
				break;
			append(ss, &len, ps + le, 1);
			le++;
		}
	} while (cp->global && match(p, &cp->re, ps, le, &start, &end));
	append(ss, &len, ps + le, strlen(ps + le));
	ss[len] = '\0';
	memcpy(ps, ss, len + 1);
	return (true);
}

struct input {
	char **files;
	const char *name;
	FILE *fp;
};

static bool
nextline(struct input *in, struct line *l)
{
	int n;

	for (;;) {
		if (!in->fp) {
			if (!*in->files)
				return (false);
			in->name = *in->files++;
			in->fp = strcmp(in->name, "-") ? fopen(in->name, "r") : stdin;
			if (!in->fp)
				err(1, "%s", in->name);
		}
		n = readline(in->fp, l->text, sizeof(l->text));
		if (n < 0)
			err(1, "%s", in->name);
		if (n)
			break;
		if (in->fp != stdin)
			fclose(in->fp);
		in->fp = NULL;
	}
	if (memchr(l->text, 0, n))
		errx(1, "binary input");
	l->newline = l->text[n - 1] == '\n';
	if (l->newline)
		l->text[n - 1] = '\0';
	return (true);
}

static void
output(const struct line *l)
{
	if (fputs(l->text, stdout) == EOF || (l->newline && putchar('\n') == EOF))
		err(1, "stdout");
}

static void
process(struct program *p, struct input *in)
{
	struct line lines[2], *ps, *next;
	unsigned linenum = 0;
	bool last = false;

	if (!nextline(in, &lines[0]))
		return;
	for (;;) {
		ps = &lines[linenum % 2];
		next = &lines[++linenum % 2];
		if (p->lookahead)
			last = !nextline(in, next);
		for (int i = 0; i < p->ncmd; i++) {
			struct command *cp = &p->cmd[i];
			if (!applies(p, cp, linenum, last, ps->text))
				continue;
			switch (cp->code) {
			case 'd':
				goto new;
			case 'p':
				output(ps);
				break;
			case 'q':
				if (!p->nflag)
					output(ps);
				return;
			case 's':
				if (substitute(p, cp, ps->text) && cp->print)
					output(ps);
				break;
			case '=':
				if (printf("%u\n", linenum) < 0)
					err(1, "stdout");
				break;
			}
		}
		if (!p->nflag)
			output(ps);
new:
		if (last || (!p->lookahead && !nextline(in, next)))
			return;
	}
}

int
sed_main(int argc, char **argv)
{
	struct program p = {0};
	struct input in = {0};
	bool eflag = false;
	int ch;

	while ((ch = getopt(argc, argv, "e:n")) != -1)
		switch (ch) {
		case 'e':
			eflag = true;
			compile(&p, optarg);
			break;
		case 'n':
			p.nflag = true;
			break;
		default:
			goto usage;
		}
	if (!eflag) {
		if (optind == argc)
			goto usage;
		compile(&p, argv[optind++]);
	}
	in.files = argv + optind;
	if (optind == argc) {
		in.name = "stdin";
		in.fp = stdin;
	}
	process(&p, &in);
	if (in.fp && in.fp != stdin)
		fclose(in.fp);
	if (fflush(stdout))
		err(1, "stdout");
	return (0);
usage:
	errx(1, "usage: sed [-n] [-e script ... | script] [file ...]");
}
