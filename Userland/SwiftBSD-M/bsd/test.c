/*	$NetBSD: test.c,v 1.21 1999/04/05 09:48:38 kleink Exp $	*/

/*-
 * test(1); version 7-like  --  author Erik Baalbergen
 * modified by Eric Gisin to be used as built-in.
 * modified by Arnold Robbins to add SVR3 compatibility
 * (-x -c -b -p -u -g -k) plus Korn's -L -nt -ot -ef and new -S (socket).
 * modified by J.T. Conklin for NetBSD.
 *
 * This program is in the Public Domain.
 */
/*
 * SwiftBSD-M port of FreeBSD bin/test/test.c at b88a355f2f3d.
 * Keep the operand disambiguation rules and grammar. Use checked 32-bit
 * numbers and the directory syscall in place of stat. The native shell
 * bounds argv, so the only recursion (nested parentheses) is bounded too.
 */
#include "bsd.h"

extern int m_dir(const char *path, unsigned index, char *name);

#define error(...) errx(2, __VA_ARGS__)

enum token_types {
	UNOP = 0x100,
	BINOP = 0x200,
	BUNOP = 0x300,
	BBINOP = 0x400,
	PAREN = 0x500
};

enum token {
	EOI,
	OPERAND,
	FILRD = UNOP + 1,
	FILWR,
	FILEX,
	FILEXIST,
	FILREG,
	FILDIR,
	FILCDEV,
	FILBDEV,
	FILFIFO,
	FILSOCK,
	FILSYM,
	FILGZ,
	FILTT,
	FILSUID,
	FILSGID,
	FILSTCK,
	STREZ,
	STRNZ,
	FILUID,
	FILGID,
	FILNT = BINOP + 1,
	FILOT,
	FILEQ,
	STREQ,
	STRNE,
	STRLT,
	STRGT,
	INTEQ,
	INTNE,
	INTGE,
	INTGT,
	INTLE,
	INTLT,
	UNOT = BUNOP + 1,
	BAND = BBINOP + 1,
	BOR,
	LPAREN = PAREN + 1,
	RPAREN
};

#define TOKEN_TYPE(token) ((token) & 0xff00)

static const struct t_op {
	char op_text[2];
	short op_num;
} ops1[] = {
	{"=",	STREQ},
	{"<",	STRLT},
	{">",	STRGT},
	{"!",	UNOT},
	{"(",	LPAREN},
	{")",	RPAREN},
}, opsm1[] = {
	{"r",	FILRD},
	{"w",	FILWR},
	{"x",	FILEX},
	{"e",	FILEXIST},
	{"f",	FILREG},
	{"d",	FILDIR},
	{"c",	FILCDEV},
	{"b",	FILBDEV},
	{"p",	FILFIFO},
	{"u",	FILSUID},
	{"g",	FILSGID},
	{"k",	FILSTCK},
	{"s",	FILGZ},
	{"t",	FILTT},
	{"z",	STREZ},
	{"n",	STRNZ},
	{"h",	FILSYM},		/* for backwards compat */
	{"O",	FILUID},
	{"G",	FILGID},
	{"L",	FILSYM},
	{"S",	FILSOCK},
	{"a",	BAND},
	{"o",	BOR},
}, ops2[] = {
	{{'=', '='},	STREQ},
	{{'!', '='},	STRNE},
}, opsm2[] = {
	{{'e', 'q'},	INTEQ},
	{{'n', 'e'},	INTNE},
	{{'g', 'e'},	INTGE},
	{{'g', 't'},	INTGT},
	{{'l', 'e'},	INTLE},
	{{'l', 't'},	INTLT},
	{{'n', 't'},	FILNT},
	{{'o', 't'},	FILOT},
	{{'e', 'f'},	FILEQ},
};

static int nargc;
static char **t_wp;
static int parenlevel;

static int	aexpr(enum token);
static int	binop(enum token);
static int	filstat(const char *, enum token);
static int	equalf(const char *, const char *);
static int	getn(const char *);
static int	intcmp(const char *, const char *);
static int	isunopoperand(void);
static int	islparenoperand(void);
static int	isrparenoperand(void);
static int	nexpr(enum token);
static int	oexpr(enum token);
static int	primary(enum token);
static _Noreturn void	syntax(const char *, const char *);
static enum	token t_lex(char *);

int
test_main(int argc, char **argv)
{
	int	res;

	if (strcmp(getprogname(), "[") == 0) {
		if (strcmp(argv[--argc], "]") != 0)
			error("missing ']'");
		argv[argc] = NULL;
	}

	/* no expression => false */
	if (--argc <= 0)
		return 1;

	nargc = argc;
	t_wp = &argv[1];
	parenlevel = 0;
	if (nargc == 4 && strcmp(*t_wp, "!") == 0) {
		/* Things like ! "" -o x do not fit in the normal grammar. */
		--nargc;
		++t_wp;
		res = oexpr(t_lex(*t_wp));
	} else
		res = !oexpr(t_lex(*t_wp));

	if (nargc > 1)
		syntax(t_wp[1], "unexpected operator");

	return res;
}

static _Noreturn void
syntax(const char *op, const char *msg)
{

	if (op && *op)
		error("%s: %s", op, msg);
	else
		error("%s", msg);
}

static enum token
next(void)
{
	if (nargc <= 1)
		syntax(NULL, "argument expected");
	--nargc;
	return t_lex(*++t_wp);
}

static int
oexpr(enum token n)
{
	int res = aexpr(n);

	while (nargc > 1 && strcmp(t_wp[1], "-o") == 0) {
		next();
		res = aexpr(next()) || res;
	}
	return res;
}

static int
aexpr(enum token n)
{
	int res = nexpr(n);

	while (nargc > 1 && strcmp(t_wp[1], "-a") == 0) {
		next();
		res = nexpr(next()) && res;
	}
	return res;
}

static int
nexpr(enum token n)
{
	int invert = 0;

	while (n == UNOT) {
		invert = !invert;
		n = next();
	}
	return invert != primary(n);
}

static int
primary(enum token n)
{
	enum token nn;
	int res;

	if (n == EOI)
		return 0;		/* missing expression */
	if (n == LPAREN) {
		parenlevel++;
		if ((nn = next()) == RPAREN) {
			parenlevel--;
			return 0;	/* missing expression */
		}
		res = oexpr(nn);
		if (next() != RPAREN)
			syntax(NULL, "closing paren expected");
		parenlevel--;
		return res;
	}
	if (TOKEN_TYPE(n) == UNOP) {
		/* unary expression */
		if (--nargc == 0)
			syntax(NULL, "argument expected"); /* impossible */
		switch (n) {
		case STREZ:
			return strlen(*++t_wp) == 0;
		case STRNZ:
			return strlen(*++t_wp) != 0;
		case FILTT:
			error("-t: no terminal query");
		default:
			return filstat(*++t_wp, n);
		}
	}

	nn = t_lex(nargc > 1 ? t_wp[1] : NULL);
	if (TOKEN_TYPE(nn) == BINOP)
		return binop(nn);

	return strlen(*t_wp) > 0;
}

static int
binop(enum token n)
{
	const char *opnd1, *op, *opnd2;

	opnd1 = *t_wp;
	op = t_wp[1];
	if (nargc < 3)
		syntax(op, "argument expected");
	t_wp += 2;
	nargc -= 2;
	opnd2 = *t_wp;

	switch (n) {
	case STREQ:
		return strcmp(opnd1, opnd2) == 0;
	case STRNE:
		return strcmp(opnd1, opnd2) != 0;
	case STRLT:
		return strcmp(opnd1, opnd2) < 0;
	case STRGT:
		return strcmp(opnd1, opnd2) > 0;
	case INTEQ:
		return intcmp(opnd1, opnd2) == 0;
	case INTNE:
		return intcmp(opnd1, opnd2) != 0;
	case INTGE:
		return intcmp(opnd1, opnd2) >= 0;
	case INTGT:
		return intcmp(opnd1, opnd2) > 0;
	case INTLE:
		return intcmp(opnd1, opnd2) <= 0;
	case INTLT:
		return intcmp(opnd1, opnd2) < 0;
	case FILEQ:
		return equalf(opnd1, opnd2);
	default:
		error("%s: unsupported operator", op);
	}
}

/* The directory syscall distinguishes a missing path from an existing
 * non-directory without opening devices or consuming file descriptors. */
enum file_kind { MISSING, DIRECTORY, REGULAR, DEVICE };

static enum file_kind
lookup(const char *path, char *abs)
{
	char name[PATH_MAX];
	int rc;

	if (m_absolute(path, abs) < 0)
		return MISSING;
	rc = m_dir(abs, 0, name);
	if (rc >= 0)
		return DIRECTORY;
	if (rc != -M_ENOTDIR || path[strlen(path) - 1] == '/')
		return MISSING;
	return strncmp(abs, "/dev/", 5) == 0 ? DEVICE : REGULAR;
}

static int
equalf(const char *a, const char *b)
{
	char x[PATH_MAX], y[PATH_MAX];

	/* The VFS has no hard links. */
	return lookup(a, x) != MISSING && lookup(b, y) != MISSING &&
	    strcmp(x, y) == 0;
}

static int
filstat(const char *path, enum token mode)
{
	char nm[PATH_MAX], c;
	int rc, fd;
	enum file_kind kind;

	if (mode == FILUID || mode == FILGID)
		error("no file ownership information");
	kind = lookup(path, nm);
	if (kind == MISSING)
		return 0;

	switch (mode) {
	case FILEXIST:
		return 1;
	case FILDIR:
		return kind == DIRECTORY;
	case FILREG:
		return kind == REGULAR;
	case FILCDEV:
		return kind == DEVICE;
	case FILWR:
		/* Probing with open(O_WRONLY) could truncate a file. */
		return strcmp(nm, "/tmp") == 0 ||
		    strncmp(nm, "/tmp/", 5) == 0 ||
		    strcmp(nm, "/dev/null") == 0 ||
		    strcmp(nm, "/dev/zero") == 0 ||
		    strcmp(nm, "/dev/led/red") == 0;
	case FILEX:
		/* The VFS permits executable images only in these mounts. */
		return kind == DIRECTORY || strncmp(nm, "/rescue/", 8) == 0 ||
		    strncmp(nm, "/bin/", 5) == 0 ||
		    strncmp(nm, "/flash/", 7) == 0;
	case FILRD:
	case FILGZ:
		if (kind == DIRECTORY || (kind == DEVICE && mode == FILGZ))
			return mode == FILRD;
		fd = open(nm, O_RDONLY);
		if (fd < 0)
			return 0;
		rc = mode == FILRD || read(fd, &c, 1) == 1;
		(void)close(fd);
		return rc;
	default:
		/* No links, sockets, FIFOs, block devices or special bits. */
		return 0;
	}
}

static int
find_op_1char(const struct t_op *op, const struct t_op *end, const char *s)
{
	char c;

	c = s[0];
	while (op != end) {
		if (c == *op->op_text)
			return op->op_num;
		op++;
	}
	return OPERAND;
}

static int
find_op_2char(const struct t_op *op, const struct t_op *end, const char *s)
{
	while (op != end) {
		if (s[0] == op->op_text[0] && s[1] == op->op_text[1])
			return op->op_num;
		op++;
	}
	return OPERAND;
}

static int
find_op(const char *s)
{
	if (s[0] == '\0')
		return OPERAND;
	else if (s[1] == '\0')
		return find_op_1char(ops1, (&ops1)[1], s);
	else if (s[2] == '\0')
		return s[0] == '-' ? find_op_1char(opsm1, (&opsm1)[1], s + 1) :
		    find_op_2char(ops2, (&ops2)[1], s);
	else if (s[3] == '\0')
		return s[0] == '-' ? find_op_2char(opsm2, (&opsm2)[1], s + 1) :
		    OPERAND;
	else
		return OPERAND;
}

static enum token
t_lex(char *s)
{
	int num;

	if (s == NULL) {
		return EOI;
	}
	num = find_op(s);
	if (((TOKEN_TYPE(num) == UNOP || TOKEN_TYPE(num) == BUNOP)
				&& isunopoperand()) ||
	    (num == LPAREN && islparenoperand()) ||
	    (num == RPAREN && isrparenoperand()))
		return OPERAND;
	return num;
}

static int
isunopoperand(void)
{
	char *s;
	char *t;
	int num;

	if (nargc == 1)
		return 1;
	s = *(t_wp + 1);
	if (nargc == 2)
		return parenlevel == 1 && strcmp(s, ")") == 0;
	t = *(t_wp + 2);
	num = find_op(s);
	return TOKEN_TYPE(num) == BINOP &&
	    (parenlevel == 0 || t[0] != ')' || t[1] != '\0');
}

static int
islparenoperand(void)
{
	char *s;
	int num;

	if (nargc == 1)
		return 1;
	s = *(t_wp + 1);
	if (nargc == 2)
		return parenlevel == 1 && strcmp(s, ")") == 0;
	if (nargc != 3)
		return 0;
	num = find_op(s);
	return TOKEN_TYPE(num) == BINOP;
}

static int
isrparenoperand(void)
{
	char *s;

	if (nargc == 1)
		return 0;
	s = *(t_wp + 1);
	if (nargc == 2)
		return parenlevel == 1 && strcmp(s, ")") == 0;
	return 0;
}

/* atoi with error detection */
static int
getn(const char *s)
{
	char *p;
	long r;

	errno = 0;
	r = strtol(s, &p, 10);

	if (s == p)
		error("%s: bad number", s);

	if (errno != 0 || r < INT_MIN || r > INT_MAX)
		error((errno == EINVAL) ? "%s: bad number" :
					  "%s: out of range", s);

	while (isspace((unsigned char)*p))
		p++;

	if (*p)
		error("%s: bad number", s);

	return (int) r;
}

static int
intcmp (const char *s1, const char *s2)
{
	int q1, q2;

	q1 = getn(s1);
	q2 = getn(s2);

	if (q1 > q2)
		return 1;

	if (q1 < q2)
		return -1;

	return 0;
}
