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

#define ERRPROBE_ENOENT  2
#define ERRPROBE_UNKNOWN 4095

#ifdef ERRPROBE_POSIX
typedef int strerror_r_t(int, char *, size_t);
#define WRONG_VARIANT(ret) ((ret) != 0)
#define MESSAGE(ret, buf)  (buf)
#else
typedef char *strerror_r_t(int, char *, size_t);
#define WRONG_VARIANT(ret) (!(ret))
#define MESSAGE(ret, buf)  (ret)
#endif

extern strerror_r_t strerror_r;
extern void *dlsym(void *, const char *);

#define PROBE(fn, errnum) do {                                 \
	char buf[128] = "";                                    \
	__typeof__((fn)(0, buf, 0)) ret = (fn)(errnum, buf, sizeof(buf)); \
	if (WRONG_VARIANT(ret))                                \
		return 1;                                      \
	return MESSAGE(ret, buf)[0] ? 0 : 2;                   \
} while (0)

int probe_strerror(void) { PROBE(strerror_r, ERRPROBE_ENOENT); }

/* musl reports success for a number it has no message for; glibc's POSIX
 * variant reports EINVAL. */
int probe_strerror_unknown(void) { PROBE(strerror_r, ERRPROBE_UNKNOWN); }

/* A dlsym caller names no version, and still means its own libc's variant. */
int probe_strerror_dlsym(void) {
	strerror_r_t *fn = (strerror_r_t *)dlsym((void *)0, "strerror_r");
	if (!fn)
		return 3;
	PROBE(fn, ERRPROBE_ENOENT);
}

#ifdef ERRPROBE_NEW
extern size_t strlcpy(char *, const char *, size_t);
size_t probe_needs_new_glibc(char *d, const char *s, size_t n) { return strlcpy(d, s, n); }
#endif
