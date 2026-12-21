/*-
 * Written by Pace Willisson (pace@blitz.com)
 * and placed in the public domain.
 *
 * Largely rewritten by J.T. Conklin (jtc@wimsey.com)
 */

/*
 * SwiftBSD-M port of FreeBSD bin/expr/expr.y at b88a355f2f3d.
 * Use the grammar's left-associative precedence levels directly over
 * the bounded argument vector instead of linking a generated parser.
 * Values borrow argv strings and use checked 32-bit arithmetic. This
 * libc has byte collation and no regex engine for the ':' operator.
 */
#include "bsd.h"

#define ERR_EXIT 2

enum valtype { integer, numeric_string, string };
struct val {
	enum valtype type;
	union {
		const char *s;
		int i;
	} u;
};

enum { TOKEN = 256, GE, LE, NE };
static bool nonposix;

static struct val
make_integer(int i)
{
	return (struct val){integer, {.i = i}};
}

static int
is_integer(const char *s)
{
	if (nonposix) {
		if (*s == '\0')
			return (1);
		while (isspace((unsigned char)*s))
			s++;
	}
	if (*s == '-' || (nonposix && *s == '+'))
		s++;
	if (*s == '\0')
		return (0);
	while (isdigit((unsigned char)*s))
		s++;
	return (*s == '\0');
}

static struct val
make_str(const char *s)
{
	return (struct val){is_integer(s) ? numeric_string : string, {.s = s}};
}

static int
to_integer(struct val *vp)
{
	long i;

	if (vp->type == numeric_string) {
		errno = 0;
		i = strtol(vp->u.s, NULL, 10);
		if (errno != ERANGE && i >= INT_MIN && i <= INT_MAX) {
			vp->u.i = (int)i;
			vp->type = integer;
		}
	}
	return (vp->type == integer);
}

static int
assert_to_integer(struct val *vp)
{
	if (vp->type == string)
		errx(ERR_EXIT, "not a decimal number: '%s'", vp->u.s);
	if (!to_integer(vp))
		errx(ERR_EXIT, "operand too large: '%s'", vp->u.s);
	return (vp->u.i);
}

static int
is_zero_or_null(struct val *vp)
{
	if (vp->type == integer)
		return (vp->u.i == 0);

	return (*vp->u.s == 0 || (to_integer(vp) && vp->u.i == 0));
}

/* At most one computed integer needs formatting in a string comparison. */
static const char *
to_string(const struct val *vp, char buf[12])
{
	char *p = buf + 11;
	unsigned u;

	if (vp->type != integer)
		return (vp->u.s);
	u = vp->u.i < 0 ? 0u - (unsigned)vp->u.i : (unsigned)vp->u.i;
	*p = '\0';
	do {
		*--p = '0' + u % 10;
		u /= 10;
	} while (u);
	if (vp->u.i < 0)
		*--p = '-';
	return (p);
}

static int
compare_vals(struct val *a, struct val *b)
{
	char buf[12];

	if (a->type == string || b->type == string)
		return (strcmp(to_string(a, buf), to_string(b, buf)));
	assert_to_integer(a);
	assert_to_integer(b);
	return ((a->u.i > b->u.i) - (a->u.i < b->u.i));
}

static int
token(const char *p)
{
	if (p == NULL)
		return (0);
	if (p[0] && !p[1] && strchr("|&=<>+-*/%:()", *p))
		return (*p);
	if (p[0] && p[1] == '=' && !p[2]) {
		switch (*p) {
		case '>': return (GE);
		case '<': return (LE);
		case '!': return (NE);
		}
	}
	return (TOKEN);
}

static int
precedence(int op)
{
	switch (op) {
	case '|': return (1);
	case '&': return (2);
	case '=': case '>': case '<': case GE: case LE: case NE: return (3);
	case '+': case '-': return (4);
	case '*': case '/': case '%': return (5);
	case ':': errx(ERR_EXIT, "regular expressions unsupported");
	default: return (0);
	}
}

static struct val
apply(int op, struct val a, struct val b)
{
	int x, y, r;

	if (op == '|') {
		if (!is_zero_or_null(&a))
			return (a);
		if (!is_zero_or_null(&b))
			return (b);
		return (make_integer(0));
	}
	if (op == '&') {
		if (is_zero_or_null(&a) || is_zero_or_null(&b))
			return (make_integer(0));
		return (a);
	}
	if (precedence(op) == 3) {
		r = compare_vals(&a, &b);
		switch (op) {
		case '=': return (make_integer(r == 0));
		case '>': return (make_integer(r > 0));
		case '<': return (make_integer(r < 0));
		case GE: return (make_integer(r >= 0));
		case LE: return (make_integer(r <= 0));
		case NE: return (make_integer(r != 0));
		}
	}
	x = assert_to_integer(&a);
	y = assert_to_integer(&b);
	switch (op) {
	case '+':
		if (__builtin_add_overflow(x, y, &r))
			errx(ERR_EXIT, "overflow");
		break;
	case '-':
		if (__builtin_sub_overflow(x, y, &r))
			errx(ERR_EXIT, "overflow");
		break;
	case '*':
		if (__builtin_mul_overflow(x, y, &r))
			errx(ERR_EXIT, "overflow");
		break;
	case '/':
	case '%':
		if (y == 0)
			errx(ERR_EXIT, "division by zero");
		if (x == INT_MIN && y == -1) {
			if (op == '%')
				return (make_integer(0));
			errx(ERR_EXIT, "overflow");
		}
		r = op == '/' ? x / y : x % y;
		break;
	default:
		errx(ERR_EXIT, "syntax error");
	}
	return (make_integer(r));
}

static struct val
expression(char ***av, int min)
{
	struct val result;
	int op = token(**av);

	if (op == '(') {
		++*av;
		result = expression(av, 1);
		if (token(**av) != ')')
			errx(ERR_EXIT, "missing ')'");
	} else if (op == TOKEN)
		result = make_str(**av);
	else
		errx(ERR_EXIT, "syntax error");
	++*av;
	while (precedence(op = token(**av)) >= min) {
		++*av;
		result = apply(op, result, expression(av, precedence(op) + 1));
	}
	return (result);
}

int
expr_main(int argc, char *argv[])
{
	struct val result;
	char **av = argv + 1;
	int rc;

	nonposix = argc > 1 && strcmp(*av, "-e") == 0;
	if (nonposix)
		++av;
	if (*av && strcmp(*av, "--") == 0)
		++av;
	result = expression(&av, 1);
	if (*av != NULL)
		errx(ERR_EXIT, "syntax error");
	if (result.type == integer)
		rc = printf("%d\n", result.u.i);
	else
		rc = puts(result.u.s);
	if (rc < 0)
		err(ERR_EXIT, "stdout");
	return (is_zero_or_null(&result));
}
