/*
 * SwiftBSD-M one-column ls, implemented directly against the kernel's
 * indexed directory syscall. It has no dependency on FTS or stat.
 */
#include "bsd.h"

extern int m_dir(const char *path, unsigned index, char *name);

static void
usage(void)
{
	(void)fprintf(stderr, "usage: ls [-1Aar] [path]\n");
	exit(1);
}

int
ls_main(int argc, char **argv)
{
	/* Fits 32 RAM names plus applets, or 64 shorter flash names. */
	char storage[M_FILE_COUNT * PATH_MAX + 1024];
	char *entries[M_FILE_COUNT + 32 + 2];
	char name[PATH_MAX], *next = storage;
	char *path;
	size_t len, end;
	unsigned count, i, pos;
	int ch, dots, reverse, rc;

	dots = reverse = 0;
	while ((ch = getopt(argc, argv, "1Aar")) != -1) {
		switch (ch) {
		case '1':
			break;
		case 'A':
			dots = 1;
			break;
		case 'a':
			dots = 2;
			break;
		case 'r':
			reverse = 1;
			break;
		default:
			usage();
		}
	}
	if (argc - optind > 1)
		usage();
	path = argc == optind ? "/" : argv[optind];
	end = len = strlen(path);
	while (end > 1 && path[end - 1] == '/')
		path[--end] = '\0';
	count = 0;
	if (dots == 2) {
		entries[count++] = ".";
		entries[count++] = "..";
	}
	for (i = 0; ; ++i) {
		rc = m_dir(path, i, name);
		if (i == 0 && rc == -M_ENOTDIR && len == end)
			return (puts(path) == EOF);
		if (rc < 0) {
			errno = -rc;
			err(1, "%s", path);
		}
		if (rc == 0)
			break;
		if (name[0] == '.' && !dots)
			continue;
		if (count == sizeof(entries) / sizeof(entries[0]) ||
		    strlen(name) + 1 > (size_t)(storage + sizeof(storage) - next))
			errx(1, "%s: too many entries", path);
		for (pos = count; pos && strcmp(entries[pos - 1], name) > 0; --pos)
			entries[pos] = entries[pos - 1];
		entries[pos] = strcpy(next, name);
		next += strlen(name) + 1;
		++count;
	}
	for (i = 0; i < count; ++i)
		if (puts(entries[reverse ? count - i - 1 : i]) == EOF)
			err(1, "stdout");
	return (0);
}
