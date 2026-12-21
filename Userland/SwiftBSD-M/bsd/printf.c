/*-
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Copyright 2018 Staysail Systems, Inc. <info@staysail.tech>
 * Copyright 2014 Garrett D'Amore <garrett@damore.org>
 * Copyright 2010 Nexenta Systems, Inc.  All rights reserved.
 * Copyright (c) 1989, 1993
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
 * SwiftBSD-M port of FreeBSD usr.bin/printf/printf.c at b88a355f2f3d.
 * Keep format reuse, argument conversion and escape semantics. Format
 * 32-bit integers and byte strings directly, without dynamic allocation,
 * floating point, wide characters, or indexed arguments. Also accept
 * \xHH for binary data and \e for terminal escapes.
 */
#include "bsd.h"

static int
escape(char *fmt, int percent, size_t *len)
{
	char *save, *store, c;
	int value;

	for (save = store = fmt; ((c = *fmt) != 0); ++fmt, ++store) {
		if (c != '\\') {
			*store = c;
			continue;
		}
		switch (*++fmt) {
		case '\0':		/* EOS, user error */
			*store = '\\';
			*++store = '\0';
			*len = store - save;
			return (0);
		case '\\':		/* backslash */
		case '\'':		/* single quote */
			*store = *fmt;
			break;
		case 'a':		/* bell/alert */
			*store = '\a';
			break;
		case 'b':		/* backspace */
			*store = '\b';
			break;
		case 'c':
			if (!percent) {
				*store = '\0';
				*len = store - save;
				return (1);
			}
			*store = 'c';
			break;
		case 'e':
			*store = 27;
			break;
		case 'f':		/* form-feed */
			*store = '\f';
			break;
		case 'n':		/* newline */
			*store = '\n';
			break;
		case 'r':		/* carriage-return */
			*store = '\r';
			break;
		case 't':		/* horizontal tab */
			*store = '\t';
			break;
		case 'v':		/* vertical tab */
			*store = '\v';
			break;
		case 'x':
			value = 0;
			for (int i = 0; i < 2; ++i) {
				int ch = tolower(fmt[1]);
				if (!isdigit(ch) && !(ch >= 'a' && ch <= 'f')) {
					if (i == 0)
						value = 'x';
					break;
				}
				value = value * 16 +
				    (isdigit(ch) ? ch - '0' : ch - 'a' + 10);
				++fmt;
			}
			goto byte;
		case '0': case '1': case '2': case '3':
		case '4': case '5': case '6': case '7':
			c = (!percent && *fmt == '0') ? 4 : 3;
			for (value = 0;
			    c-- && *fmt >= '0' && *fmt <= '7'; ++fmt) {
				value <<= 3;
				value += *fmt - '0';
			}
			--fmt;
byte:
			if (percent && (unsigned char)value == '%') {
				*store++ = '%';
				*store = '%';
			} else
				*store = (char)value;
			break;
		default:
			*store = *fmt;
			break;
		}
	}
	*store = '\0';
	*len = store - save;
	return (0);
}

static unsigned
getnum(const char *s, bool signedconv, int *rval)
{
	char *ep;
	unsigned value;

	if (!s)
		return (0);
	if (*s == '"' || *s == '\'')
		return ((unsigned char)s[1]);

	errno = 0;
	value = signedconv ? (unsigned)strtol(s, &ep, 0) :
	    (unsigned)strtoul(s, &ep, 0);
	if (ep == s) {
		warnx("%s: expected numeric value", s);
		*rval = 1;
	} else if (*ep != '\0') {
		warnx("%s: not completely converted", s);
		*rval = 1;
	}
	if (errno == ERANGE) {
		warnx("%s: out of range", s);
		*rval = 1;
	}
	return (value);
}

/* Limit padding to the same bound as the rest of the rescue libc. */
static int
field(char **fmt, char ***args)
{
	int n = 0, bad = 0;

	if (**fmt == '*') {
		++*fmt;
		n = (int)getnum(**args, true, &bad);
		if (bad)
			exit(1);
		if (**args)
			++*args;
	} else {
		while (isdigit(**fmt) && n <= 1024)
			n = n * 10 + *(*fmt)++ - '0';
	}
	if (n < -1024 || n > 1024)
		errx(1, "field exceeds 1024 bytes");
	return (n);
}

static void
pad(int n, int c)
{
	while (n-- > 0)
		putchar(c);
}

/* Arguments and format are private, writable copies on the process stack.
 * Keep explicit byte counts so escaped NULs survive a pipe or redirection. */
static int
printf_doformat(char **fmt, char ***args, int *rval)
{
	char *p = *fmt, *arg, *text, buf[12], prefix[2];
	bool left = false, zero = false, alt = false;
	int width, prec = -1, zeros = 0, np = 0, stop = 0;
	char sign = 0, conv;
	size_t len;

	while (*p && strchr("#-+ 0", *p)) {
		switch (*p++) {
		case '#': alt = true; break;
		case '-': left = true; break;
		case '+': sign = '+'; break;
		case ' ': if (!sign) sign = ' '; break;
		case '0': zero = true; break;
		}
	}
	width = field(&p, args);
	if (width < 0) {
		width = -width;
		left = true;
	}
	if (*p == '.') {
		++p;
		prec = field(&p, args);
	}
	if (!*p)
		errx(1, "missing format character");
	conv = *p++;
	*fmt = p;
	arg = **args;
	if (arg)
		++*args;

	switch (conv) {
	case 'b':
	case 's':
	case 'c':
		text = arg ? arg : "";
		if (conv == 'b' && arg)
			stop = escape(arg, 0, &len);
		else
			len = strlen(text);
		if (conv == 'c') {
			if (!len)
				return (0);
			len = 1;
		} else if (prec >= 0 && len > (unsigned)prec)
			len = prec;
		break;
	case 'd': case 'i': case 'o': case 'u': case 'x': case 'X': {
		bool signedconv = conv == 'd' || conv == 'i';
		unsigned value = getnum(arg, signedconv, rval);
		unsigned base = conv == 'o' ? 8 :
		    conv == 'x' || conv == 'X' ? 16 : 10;
		const char *digits = conv == 'X' ?
		    "0123456789ABCDEF" : "0123456789abcdef";

		if (signedconv) {
			if ((int)value < 0) {
				value = 0u - value;
				sign = '-';
			}
			if (sign)
				prefix[np++] = sign;
		} else if (alt && base == 16 && value) {
			prefix[np++] = '0';
			prefix[np++] = conv;
		}
		text = buf + sizeof(buf);
		if (value || prec != 0) {
			do {
				*--text = digits[value % base];
				value /= base;
			} while (value);
		}
		len = buf + sizeof(buf) - text;
		if (zero && !left && prec < 0)
			prec = width - np;
		if (prec > (int)len)
			zeros = prec - (int)len;
		if (alt && base == 8 && !zeros && (!len || *text != '0'))
			zeros = 1;
		break;
	}
	default:
		errx(1, "illegal format character %c", conv);
	}
	width -= np + zeros + (int)len;
	if (!left)
		pad(width, ' ');
	for (int i = 0; i < np; ++i)
		putchar(prefix[i]);
	pad(zeros, '0');
	for (size_t i = 0; i < len; ++i)
		putchar((unsigned char)text[i]);
	if (left)
		pad(width, ' ');
	return (stop);
}

int
printf_main(int argc, char **argv)
{
	size_t len;
	int rval = 0;
	char *format, *fmt, **start;

	if (getopt(argc, argv, "") != -1 || optind == argc) {
		fprintf(stderr, "usage: printf format [arguments ...]\n");
		return (1);
	}
	argv += optind;
	format = *argv++;
	escape(format, 1, &len);

	/* Reuse the format until all arguments have been consumed. */
	do {
		start = argv;
		fmt = format;
		while (fmt < format + len) {
			if (*fmt != '%')
				putchar((unsigned char)*fmt++);
			else if (*++fmt == '%') {
				putchar('%');
				++fmt;
			} else if (printf_doformat(&fmt, &argv, &rval))
				goto done;
		}
		if (start == argv && *argv)
			errx(1, "missing format character");
	} while (*argv);
done:
	if (fflush(stdout))
		err(1, "stdout");
	return (rval);
}
