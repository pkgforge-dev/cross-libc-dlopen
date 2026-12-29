/* Which strerror_r did this object's reference reach?
 *
 * musl's strerror_r returns int, zero for success. glibc's symbol of the same
 * name returns char *, and its int version is spelled __xpg_strerror_r. GLib
 * built on musl tests the result as an int, reads glibc's pointer as a failure
 * and hands its caller a NULL message.
 *
 * The prototypes are written out because <string.h> redirects the name on
 * glibc, and the plain name is what is under test.
 *
 *   -DERRPROBE_POSIX   the caller a musl build produces
 *   (default)          the caller a glibc _GNU_SOURCE build produces
 *   -DERRPROBE_NEW     the second, plus a reference no older glibc satisfies,
 *                      so that the preload has to strip the object
 *
 * Every probe returns 0 for the variant its caller was compiled against, 1 for
 * the other one, and 2 for the right shape carrying no message.
 */
typedef __SIZE_TYPE__ size_t;

#define ERRPROBE_ENOENT 2

#ifdef ERRPROBE_POSIX
extern int strerror_r(int, char *, size_t);

int probe_strerror(void) {
	char buf[128] = "";
	if (strerror_r(ERRPROBE_ENOENT, buf, sizeof(buf)) != 0)
		return 1;
	return buf[0] ? 0 : 2;
}
#else
extern char *strerror_r(int, char *, size_t);

int probe_strerror(void) {
	char buf[128] = "";
	const char *msg = strerror_r(ERRPROBE_ENOENT, buf, sizeof(buf));
	if (!msg)
		return 1;
	return msg[0] ? 0 : 2;
}

#ifdef ERRPROBE_NEW
extern size_t strlcpy(char *, const char *, size_t);
size_t probe_needs_new_glibc(char *d, const char *s, size_t n) { return strlcpy(d, s, n); }
#else
extern void *dlsym(void *, const char *);

/* A dlsym caller names no version either, and expects what glibc documents. */
int probe_strerror_dlsym(void) {
	char buf[128] = "";
	char *(*fn)(int, char *, size_t) =
		(char *(*)(int, char *, size_t))dlsym((void *)0, "strerror_r");
	const char *msg = fn ? fn(ERRPROBE_ENOENT, buf, sizeof(buf)) : (void *)0;
	if (!msg)
		return 1;
	return msg[0] ? 0 : 2;
}
#endif
#endif
