#!/bin/bash
# Stage 3, running in Debian bullseye (glibc 2.31), standing in for "an AppImage that
# bundles an older glibc". Every experiment states its PREDICTION; the harness reports
# MATCH / MISMATCH against it. A MISMATCH is a finding, not a failure of the harness.
set -u
# ⚠ THE BOOTSTRAP IS NOT THE TEST, AND ITS FAILURE IS NOT A MISMATCH. All of
# this used to be `>/dev/null 2>&1`, so a container whose apt could not fetch
# the toolchain ran the whole table with gcc missing and reported 56
# MISMATCHes naming the cases instead of the cause. That happened: on the
# 2026-09-04 v0.2.3 tag run, the aarch64 runner's view of the bullseye
# repositories stopped working mid-day, and the discarded apt output was the
# only witness. The logs below made the cause readable on the next failure:
# deb.debian.org's bullseye-security POOL is being emptied while its indices
# still advertise the emptied versions, so `apt-get install` dies with 404s
# mid-download on some mirror edges and not others, because the edges cache
# differently. Measured: the pool directory for glibc carries only bookworm
# files while the bullseye-security index still lists deb11u14.
#
# So this stage takes its bullseye from archive.debian.org, which is the
# permanent home of an EOL suite and serves the whole of it (measured: the
# index, every package this stage asks for, and an InRelease that verifies
# against the keyring this image already carries). bullseye-security and
# bullseye-updates are dropped: the archive has neither, and the floor this
# stage measures is glibc 2.31 itself, not a point update of it. http, not
# https, because this image ships no CA store and apt's package signatures
# are the integrity guarantee. Check-Valid-Until is disabled because an
# archived suite is never re-dated; it is a no-op today and protective the
# day the archived Release file grows a Valid-Until.
printf '%s\n' 'deb http://archive.debian.org/debian bullseye main' \
	> /etc/apt/sources.list
rm -f /etc/apt/sources.list.d/*.sources 2>/dev/null || true
apt-get update -qq -o Acquire::Check-Valid-Until=false -o Acquire::Retries=3 \
	>/work/.apt-update.log 2>&1 || true
apt-get install -y -qq -o Acquire::Retries=3 gcc binutils python3 make \
	>/work/.apt-install.log 2>&1 || true
for _tool in gcc python3 readelf make; do
    command -v "$_tool" >/dev/null 2>&1 || {
        echo "STAGE 3 CANNOT RUN: $_tool did not install; the apt output follows" >&2
	sed 's/^/  update| /' /work/.apt-update.log >&2
	sed 's/^/  install| /' /work/.apt-install.log >&2
	exit 2
    }
done
# The aarch64 cross toolchain and qemu-user are for section P, which RUNS the
# aarch64 trampolines rather than only assembling them. They are installed
# best-effort: if the host has no network for them the section SKIPS by name
# (section 7) rather than failing a suite whose other cases are unaffected.
#
# ⚠ Not on an aarch64 host, where section P builds with the native gcc and
# runs on the CPU. Installing an emulator for the architecture you are
# standing on is how E76 came to run under qemu on real aarch64 silicon.
if [ "$(uname -m)" != aarch64 ]; then
    apt-get install -y -qq --no-install-recommends -o Acquire::Retries=3 \
        gcc-aarch64-linux-gnu libc6-dev-arm64-cross qemu-user-static \
	>/work/.apt-cross.log 2>&1 || true
fi
cd /work

# ⚠ The same three architecture-carrying names stage 2 derives, derived the
# same way, because this stage is the MATCHER for what stage 2 emits: it runs
# /work/newglibc/<loader> and copies out of the multiarch directory. The two
# must agree, or the assertion is no longer the one that was written.
#
# CET is the fourth. -fcf-protection=full is x86-only, and on aarch64 gcc it
# is a hard error rather than a warning, so the four helper builds in sections
# M and N would not compile at all, and a helper that does not build reports
# itself as "./tramp2: No such file or directory", which names the wrong thing
# entirely. It buys endbr64 on x86-64 and there is no endbr64 on aarch64, so
# dropping it there removes nothing that was being measured.
# ⚠ $CET is deliberately unquoted below: it is one word or none, and "" would
# hand gcc an empty argument.
case "$(uname -m)" in
    x86_64)
        LDSO=ld-linux-x86-64.so.2 ; TRIPLET=x86_64-linux-gnu
        LIBDIR2=/lib64            ; CET=-fcf-protection=full ;;
    aarch64)
        LDSO=ld-linux-aarch64.so.1; TRIPLET=aarch64-linux-gnu
        LIBDIR2=/lib              ; CET= ;;
    *)
        echo "stage 3: no loader and triplet known for $(uname -m)" >&2
        exit 1 ;;
esac

BASE_GLIBC=$(ldd --version | head -1 | grep -oE '[0-9]+\.[0-9]+$')
PASS=0; FAIL=0

# ---------------------------------------------------------------- helpers
cat > strip_ver.py <<'PEOF'
# Neutralise DT_VERSYM/VERNEED/VERDEF/VERDEFNUM by retagging them to an unknown tag
# ld.so ignores, exactly what cross-libc-dlopen.c does. All four must go together:
# a verdef without its versym segfaults ld.so.
import struct, sys
d = bytearray(open(sys.argv[1], 'rb').read())
phoff, = struct.unpack_from('<Q', d, 0x20)
phnum, = struct.unpack_from('<H', d, 0x38)
for i in range(phnum):
    t, _, off, _, _, fsz, _, _ = struct.unpack_from('<IIQQQQQQ', d, phoff + i*56)
    if t != 2:            # PT_DYNAMIC
        continue
    for j in range(fsz // 16):
        tag, = struct.unpack_from('<q', d, off + j*16)
        if tag == 0:
            break
        if tag in (0x6ffffff0, 0x6ffffffe, 0x6ffffffc, 0x6ffffffd):
            struct.pack_into('<q', d, off + j*16, 0x414e594c)   # 'ANYL'
open(sys.argv[2], 'wb').write(d)
PEOF

cat > loader.c <<'CEOF'
#define _GNU_SOURCE
#include <stdio.h>
#include <dlfcn.h>
/* argv[1]=library  argv[2]=symbol  argv[3]="m" for dlmopen(LM_ID_NEWLM) */
int main(int argc, char **argv) {
    void *h;
    if (argc > 3 && argv[3][0] == 'm') h = dlmopen(LM_ID_NEWLM, argv[1], RTLD_NOW);
    else                               h = dlopen(argv[1], RTLD_NOW);
    if (!h) { printf("FAILED: %s\n", dlerror()); return 1; }
    int (*f)(void) = dlsym(h, argv[2]);
    if (!f) { printf("FAILED: no symbol %s\n", argv[2]); return 1; }
    printf("OK: %s()=%d\n", argv[2], f());
    return 0;
}
CEOF
gcc -O2 loader.c -o loader     -ldl
gcc -O2 loader.c -o loader_pth -ldl -Wl,--no-as-needed -lpthread

cat > shim_atexit.c <<'CEOF'
/* musl exports atexit dynamically; glibc keeps it in the static libc_nonshared.a,
   so it is absent from libc.so.6 and unresolvable for a musl-built guest. */
#include <stddef.h>
extern int __cxa_atexit(void (*)(void *), void *, void *);
__attribute__((visibility("default")))
int atexit(void (*fn)(void)) { return __cxa_atexit((void (*)(void *))fn, NULL, NULL); }
CEOF
gcc -shared -fPIC -O2 shim_atexit.c -o shim_atexit.so

cat > shim_forward.c <<'CEOF'
/* Forward-compatibility shim: implements symbols that exist only in NEWER glibc,
   over the older glibc we are actually running on. Generatable from glibc's own
   symbol tables -- this hand-written sample covers the two the test needs. */
#define _GNU_SOURCE
#include <stddef.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
#define VIS __attribute__((visibility("default")))
VIS size_t strlcpy(char *d, const char *s, size_t n) {
    size_t sl = strlen(s);
    if (n) { size_t c = sl < n - 1 ? sl : n - 1; memcpy(d, s, c); d[c] = 0; }
    return sl;
}
VIS size_t strlcat(char *d, const char *s, size_t n) {
    size_t dl = strnlen(d, n);
    if (dl == n) return n + strlen(s);
    return dl + strlcpy(d + dl, s, n - dl);
}
VIS void arc4random_buf(void *b, size_t n) {
    while (n) { long r = syscall(SYS_getrandom, b, n, 0); if (r <= 0) break;
                b = (char *)b + r; n -= (size_t)r; }
}
VIS unsigned arc4random(void) { unsigned v = 0; arc4random_buf(&v, sizeof v); return v; }
VIS unsigned arc4random_uniform(unsigned u) { return u ? arc4random() % u : 0; }
CEOF
gcc -shared -fPIC -O2 shim_forward.c -o shim_forward.so

python3 strip_ver.py libprobe_nomusl.so libprobe_s.so 2>/dev/null || true
python3 strip_ver.py libnew.so  libnew_s.so
python3 strip_ver.py libthr.so  libthr_s.so

# ---------------------------------------------------------------- harness
#
# ⛔ T-13. A helper build whose stderr goes to /dev/null turns a compiler error
# into a cascade of cases reporting "No such file or directory", which names
# the wrong thing entirely. It cost a debugging cycle once when an include
# broke tgt-fwd.so, and it cost another when a moved Python module broke the
# shim generator: ten cases and two cases respectively, neither naming a cause.
#
# ⚠ The stderr is captured rather than shown, and printed ONLY when the
# command fails. A passing run is exactly as quiet as before, and no assertion
# changes: this runs after the build, and the cases still score themselves.
BERR=/work/.build-stderr
bfail() {                     # bfail <label>; always returns 1
    printf '  BUILD FAILED: %s\n' "$1"
    [ -s "$BERR" ] && sed 's/^/           | /' "$BERR"
    return 1
}

run() {                       # run <id> <expect: OK|FAIL> <expect-substring> <cmd...>
    local id="$1" want="$2" needle="$3"; shift 3
    local out rc
    out=$("$@" 2>&1); rc=$?
    local got="OK"; [ $rc -ne 0 ] && got="FAIL"
    local verdict="MISMATCH"
    if [ "$got" = "$want" ] && printf '%s' "$out" | grep -qF "$needle"; then
        verdict="MATCH"; PASS=$((PASS+1))
    else
        FAIL=$((FAIL+1))
    fi
    printf '  %-6s %-4s predicted=%-4s  %s\n' "$id" "$verdict" "$want" "$(printf '%s' "$out" | head -1)"
    # ⛔ On a MISMATCH, the WHOLE captured output, not the first line of it.
    # A one-line summary of a failure names the symptom and hides the cause:
    # E16 reported "ok strlcpy short" for a probe that failed forty checks
    # later, and the cause was not in the line that was printed.
    # ⚠ This runs only after the case has already been scored, so it changes
    # no assertion. T-13 is the same shape applied to the helper builds.
    if [ "$verdict" = "MISMATCH" ]; then
        printf '%s\n' "$out" | sed 's/^/           | /'
        printf '           | (exit %s, wanted %s, needle: %s)\n' "$rc" "$want" "$needle"
    fi
}

echo "================================================================"
echo " Cross-libc dlopen evidence  --  base process glibc $BASE_GLIBC"
echo "================================================================"

echo
echo "-- A. musl host library into a glibc process ------------------"
run E1 FAIL "undefined symbol: atexit" \
    ./loader /work/libprobe_nomusl.so probe_answer
run E2 OK   "probe_answer()=42" \
    env LD_PRELOAD=/work/shim_atexit.so ./loader /work/libprobe_nomusl.so probe_answer

echo
echo "-- B. NEWER-glibc host library into an OLDER glibc process ----"
run E3 FAIL "GLIBC_2.38' not found" \
    ./loader /work/libnew.so newlib_answer
run E4 FAIL "undefined symbol: arc4random" \
    ./loader /work/libnew_s.so newlib_answer
run E5 OK   "newlib_answer()=99" \
    env LD_PRELOAD=/work/shim_forward.so ./loader /work/libnew_s.so newlib_answer

echo
echo "-- C. re-homed symbols (glibc 2.34 library consolidation) -----"
run E6 FAIL "undefined symbol: pthread_create" \
    ./loader /work/libthr_s.so thr_answer
run E7 OK   "thr_answer()=77" \
    ./loader_pth /work/libthr_s.so thr_answer

echo
echo "-- D. can a SECOND libc be loaded in-process? -----------------"
run E8 FAIL "GLIBC_2.35' not found" \
    ./loader /work/newglibc/libc.so.6 __libc_start_main
cp libnew.so libnew_rp.so
if command -v patchelf >/dev/null 2>&1; then patchelf --set-rpath /work/newglibc libnew_rp.so; fi
run E9 FAIL "GLIBC_2.35' not found" \
    ./loader /work/newglibc/libc.so.6 __libc_start_main m

echo
echo "-- E. exec-time whole-runtime switch: the answer for symbols we cannot predict"
printf '#include <stdio.h>\nint main(void){puts("hello from switched runtime");return 0;}\n' > h.c
gcc -O2 h.c -o h
run E10 OK "hello from switched runtime" \
    /work/newglibc/$LDSO --library-path /work/newglibc ./h

echo "  E11    (informational) mixing an OLD libdl with a NEW libc:"
/work/newglibc/$LDSO --library-path /work/newglibc:/lib/$TRIPLET \
    ./loader /work/libnew.so newlib_answer >/dev/null 2>&1
echo "         exit=$?  (139 = SIGSEGV: the runtime set must be switched WHOLE)"

# E12 answers "how do you guarantee forward compat for a symbol that does not exist yet?".
# You do not shim it. You run under the host's own runtime, so the symbol resolves natively.
# Note NO shim is preloaded here. Contrast with E5.
run E12 OK "newlib_answer()=99" \
    /work/hostrt/$LDSO --library-path /work/hostrt ./loader /work/libnew.so newlib_answer

echo
echo "-- F. library search path: --library-path vs /etc/ld.so.cache ---"
# Anylinux patches ld-linux.so to skip /etc/ld.so.cache (it segfaults on some hosts),
# so --library-path becomes the ONLY discovery mechanism. --inhibit-cache reproduces
# that patched loader exactly. /usr/local/lib is a real dir on every distro surveyed
# and is absent from sharun's hardcoded list, so this is a live gap, not a hypothetical.
echo "int foo_answer(void){return 55;}" > foo.c
mkdir -p /usr/local/lib
gcc -shared -fPIC -Wl,-soname,libfoo.so.1 foo.c -o /usr/local/lib/libfoo.so.1
ldconfig
cat > byname.c <<'CEOF'
#include <stdio.h>
#include <dlfcn.h>
int main(void){ void *h = dlopen("libfoo.so.1", RTLD_NOW);
    if(!h){ printf("FAILED: %s\n", dlerror()); return 1; }
    int (*f)(void) = dlsym(h,"foo_answer"); printf("OK: %d\n", f?f():-1); return 0; }
CEOF
gcc -O2 byname.c -o byname -ldl
LD=$LIBDIR2/$LDSO
SHARUN_LIKE="/work:/usr/lib:/lib:/usr/lib64:/lib64:/usr/lib/$TRIPLET"   # no /usr/local/lib

run E13a OK   "OK: 55" $LD --library-path "$SHARUN_LIKE" ./byname
run E13b FAIL "cannot open shared object file" $LD --library-path "$SHARUN_LIKE" --inhibit-cache ./byname
run E13c OK   "OK: 55" $LD --library-path "/usr/local/lib:$SHARUN_LIKE" --inhibit-cache ./byname

# ===================================================================
#  G. THE FIX: one case per change in ../src (one case per fix)
#
#  Everything above measures the problem. Everything below measures a
#  specific fix, and each one is written so it FAILS without that fix.
# ===================================================================
echo
echo "-- G. the fix ---------------------------------------------------"

if [ ! -f /repo/src/runtime-select.c ]; then
    echo "  E14..E20  SKIPPED - the repo is not mounted at /repo"
else
    # ---- Tier 0: the ELF rewriting, tested against the REAL implementation --
    # tests/elf-selftest.c #includes cross-libc-dlopen.c, so T0.4/T0.5/T0.7/T0.8
    # and T0.9 exercise the shipped predicates rather than a model of them.
    gcc -O2 -Wno-format-truncation /repo/tests/elf-selftest.c \
        -o elf-selftest -ldl 2>"$BERR" || bfail elf-selftest
    run E14 OK "ELF SELFTEST PASSED" ./elf-selftest /lib/$TRIPLET/libz.so.1

    # ---- Design B: the GENERATED shim ----
    # Generated here, in the container, for THIS process's glibc 2.31 floor,
    # so the test covers the generator, not a checked-in snapshot of its output.
    if command -v python3 >/dev/null 2>&1; then
        python3 /repo/tools/gen_forward_shim.py \
            --floor /repo/inventories/glibc-2.31.json \
            --target /repo/inventories/glibc-2.44.json \
            --out gen-shim.c --manifest gen-shim.json --quiet 2>"$BERR" || bfail gen-shim.c

        # E15: it compiles clean against the floor it claims to target.
        run E15 OK "compiled" sh -c \
            'gcc -shared -fPIC -O2 -Wall -Werror gen-shim.c -o gen-shim.so 2>&1 && echo compiled'

        # E16: and the implementations are CORRECT, not merely present:
        #      ~40 documented behaviours, on a glibc that really lacks them.
        gcc -O2 /repo/tests/shim-selftest.c -o shimtest \
            -L"$PWD" -l:gen-shim.so -Wl,-rpath,"$PWD" >"$BERR" 2>&1 || bfail shimtest
        run E16 OK "SHIM TEST PASSED" ./shimtest
    else
        echo "  E15    SKIPPED - no python3 in this image"
        echo "  E16    SKIPPED - depends on E15"
    fi

    # ---- Design R: the host-runtime selector ----
    gcc -O2 -Wno-format-truncation /repo/src/runtime-select.c \
        -o runtime-select -ldl 2>"$BERR" || bfail runtime-select

    # An AppDir bundling glibc 2.41, NEWER than this container's 2.31 host.
    rm -rf app_new && mkdir -p app_new/lib && cp -L /work/hostrt/* app_new/lib/ 2>/dev/null

    # E17: host OLDER than bundled -> keep bundled, and say why.
    run E17 OK "is not newer than bundled" \
        env APPDIR="$PWD/app_new" ./runtime-select --probe

    # An AppDir bundling this host's own 2.31: equal, so still bundled.
    # Bundle exactly the members hostrt stages, so "incomplete" can never be
    # the reason a later test refuses: E20 has to fail for the RIGHT reason.
    rm -rf app_old && mkdir -p app_old/lib
    for f in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 \
             libutil.so.1 libanl.so.1 libresolv.so.2; do
        cp -L "/lib/$TRIPLET/$f" app_old/lib/ 2>/dev/null || true
    done
    cp -L "$LIBDIR2/$LDSO" app_old/lib/ 2>/dev/null || true
    run E18 OK "runtime      : bundled" env APPDIR="$PWD/app_old" ./runtime-select --probe

    # E19: the override is real. Forcing bundled must be honoured verbatim.
    run E19 OK "forced by the user" \
        env APPDIR="$PWD/app_old" CROSS_LIBC_DLOPEN_RUNTIME=bundled ./runtime-select --probe

    # E20: THE E11 GUARD, and the reason Design R is not just "pick the newer
    #      one". Hand the selector a MIXED set (2.41's ld.so and libc beside
    #      2.31's libdl and libpthread) as if it were the host. E11 proved
    #      that combination segfaults on contact, so the only right answer is
    #      to refuse it. A selector that accepts it is worse than none.
    # Every member present, so "incomplete" cannot be the reason, but
    # libdl/libpthread/librt/libutil come from the OLD glibc.
    rm -rf mixedhost && mkdir -p mixedhost
    cp -L /work/hostrt/* mixedhost/ 2>/dev/null
    for f in libdl.so.2 libpthread.so.0 librt.so.1 libutil.so.1; do
        cp -L "/lib/$TRIPLET/$f" mixedhost/ 2>/dev/null || true
    done
    run E20 OK "NOT internally consistent" \
        env APPDIR="$PWD/app_old" ./runtime-select --probe --host-dir "$PWD/mixedhost"

    # E21: the control for E20. The SAME newer glibc, unmixed, must be
    #      ACCEPTED, because otherwise E20 would pass by refusing everything, which
    #      is not a guard, it is a broken selector.
    rm -rf goodhost && mkdir -p goodhost && cp -L /work/hostrt/* goodhost/ 2>/dev/null
    run E21 OK "runtime      : host" \
        env APPDIR="$PWD/app_old" ./runtime-select --probe --host-dir "$PWD/goodhost"

    # E104: the NixOS directories are on the assembled library path. NixOS is
    #       not FHS and writes no /etc/ld.so.conf: hardware.graphics publishes
    #       the host's GPU userspace under /run/opengl-driver/lib and the system
    #       profile is /run/current-system/sw/lib. sharun appends both, and the
    #       switched runtime has to as well or a host library that lives only
    #       there is invisible.
    if mkdir -p /run/opengl-driver/lib /run/current-system/sw/lib 2>/dev/null; then
        run E104 OK "OK: both NixOS dirs on the library path" \
            env APP="$PWD/app_old" HOSTD="$PWD/goodhost" sh -c '
                lp=$(env APPDIR="$APP" ./runtime-select --probe \
                            --host-dir "$HOSTD" --no-self-test |
                     sed -n "s/^library-path : //p")
                case ":$lp:" in
                    *:/run/opengl-driver/lib:*) a=yes ;;
                    *) a=no ;;
                esac
                case ":$lp:" in
                    *:/run/current-system/sw/lib:*) b=yes ;;
                    *) b=no ;;
                esac
                if [ "$a" = yes ] && [ "$b" = yes ]; then
                    echo "OK: both NixOS dirs on the library path"
                else
                    echo "MISSING: $lp"
                fi'
    else
        echo "  E104   SKIPPED - cannot create /run/opengl-driver/lib: not root"
    fi

    # ---- the build-time strict-environment option -------------------------
    #
    # APPDIR is a convention this project does not own: an AppImage runtime
    # exports it into every process it starts. It is kept by default for that
    # reason, and src/cld-env.h has the argument in full.
    #
    # ⭐ A consumer who wants ONE spelling and no interop can have it, and gets
    # it where the choice belongs: at build time, where whoever assembles the
    # bundle knows whether an AppImage runtime is in the picture. A library
    # cannot know that.
    #
    # ⛔ Two cases because one would not be a measurement. E87 alone would pass
    # if the strict build were simply broken and found no root under any name.
    gcc -O2 -DCLD_STRICT_ENV -Wall -Wextra -Wno-format-truncation -I/repo/src \
        /repo/src/runtime-select.c -o runtime-select-strict -ldl \
        2>"$BERR" || bfail runtime-select-strict

    # E87: the strict build IGNORES APPDIR. The needle is the appdir line and
    #      not the runtime line: "runtime : bundled" is also what a probe that
    #      found nothing reports, so it cannot tell the two apart.
    run E87 OK "appdir       : (unset)" \
        env APPDIR="$PWD/app_old" ./runtime-select-strict --probe

    # E88: and the same binary still works under this project's own name, so
    #      E87 is APPDIR being ignored rather than the build being inert.
    run E88 OK "appdir       : $PWD/app_old" \
        env CROSS_LIBC_DLOPEN_ROOT="$PWD/app_old" ./runtime-select-strict --probe

    # ---- the default build asks for no CET flag ----------------------------
    #
    # ⛔ -fcf-protection=full does no protective work here, measured in
    # docs/report/09-the-second-boundary.md 9.13: it adds six endbr64 to the
    # shims and cannot produce the IBT property note, because glibc's crti.o
    # carries no property and the linker ANDs that absence across the link.
    # The default recipe therefore passes no CET flag, and E101 is the case
    # that keeps that true: the SAME sources built by the default recipe and
    # by the same recipe with the flag asked for must NOT come out identical,
    # because a default build that asked for the flag would tie with the flag
    # arm and fail here. Measured on bullseye's gcc 10.2: 3472 against 3478.
    # ⚠ x86-64 only. endbr64 does not exist on the other architectures, and
    # on aarch64 gcc asking for the flag is a hard error rather than a
    # warning, so there is no flag arm to compare against.
    if [ "$(uname -m)" = x86_64 ]; then
        rm -rf srcbuild && mkdir srcbuild
        cp /repo/src/Makefile /repo/src/gl-fwd.c /repo/src/gl-fwd-gl.h \
           /repo/src/ld-conf.h /repo/src/cld-env.h srcbuild/ \
            2>"$BERR" || bfail "E101 sources"
        make -C srcbuild gl-fwd.so >/dev/null 2>"$BERR" \
            || bfail "gl-fwd.so (the default recipe)"
        n_def=$(objdump -d srcbuild/gl-fwd.so | grep -c endbr64)
        mv srcbuild/gl-fwd.so srcbuild/gl-fwd-default.so
        make -C srcbuild gl-fwd.so CET_CFLAGS='-fcf-protection=full' \
            >/dev/null 2>"$BERR" || bfail "gl-fwd.so (the flag arm)"
        n_flag=$(objdump -d srcbuild/gl-fwd.so | grep -c endbr64)
        run E101 OK "fewer endbr64 than the flag arm" \
            env N_DEF="$n_def" N_FLAG="$n_flag" sh -c \
            '[ "$N_DEF" -lt "$N_FLAG" ] &&
             echo "fewer endbr64 than the flag arm: default $N_DEF, asked for: $N_FLAG"'
    else
        echo "  E101   SKIPPED - endbr64 is an x86 instruction, and asking"
        echo "         this architecture's gcc for -fcf-protection=full is a"
        echo "         hard error rather than a warning."
    fi

    # ---- H. the version-binding trap, and the forwarders that close it ----
    #
    # T3.2 was blamed on glibc-vs-musl ABI differences for a long time. It is
    # not that. Removing an object's version requirements is itself enough to
    # break it, on ONE libc, with no musl and no Vulkan anywhere in the process.
    echo
    echo "-- H. the version-binding trap ----------------------------------"

    gcc -shared -fPIC -O2 /repo/tests/verprobe.c -o verprobe.so -lpthread
    python3 strip_ver.py verprobe.so verprobe_stripped.so

    # ⚠ The trap E22 measures belongs to THIS libc, not to this project. It
    # needs pthread_cond_init exported at TWO symbol versions, an obsolete one
    # beside the current one. Measured on debian:bullseye-slim: x86-64's
    # libc.so.6 and libpthread.so.0 each carry pthread_cond_init@GLIBC_2.2.5
    # and @@GLIBC_2.3.2, and the aarch64 libc of the same release carries only
    # @@GLIBC_2.17. So on aarch64 there is no obsolete definition to bind to,
    # the stripped object returns 0, and E22 reported MISMATCH.
    condvar_versions=0
    for _l in "/lib/$TRIPLET/libpthread.so.0" "/lib/$TRIPLET/libc.so.6"; do
        [ -e "$_l" ] || continue
        _n=$(readelf -sW "$_l" 2>/dev/null |
             grep -oE 'pthread_cond_init@+GLIBC_[0-9.]+' | sort -u | wc -l)
        [ "$_n" -gt "$condvar_versions" ] && condvar_versions=$_n
    done

    # E22: THE BUG. Same file, same libc, only the version tags removed, and
    #      pthread_cond_init now returns EINVAL(22) instead of 0. Everything
    #      users have reported as "the driver loads but nothing works" is this
    #      number. If this ever reports 0 the trap is gone from this glibc and
    #      E23 is measuring nothing, which is why both sides are asserted.
    if [ "$condvar_versions" -ge 2 ]; then
        run E22 OK "probe_cond_init()=22" ./loader /work/verprobe_stripped.so probe_cond_init
    else
        echo "  E22    SKIPPED - this libc exports pthread_cond_init at"
        echo "         $condvar_versions symbol version(s). The trap needs an obsolete"
        echo "         definition beside the current one, which x86-64 glibc"
        echo "         carries and this one does not."
    fi

    # E22b: the control. The very same object, unstripped, is fine, so E22
    #       cannot be blamed on the probe, the compiler or this container.
    run E22b OK "probe_cond_init()=0" ./loader /work/verprobe.so probe_cond_init

    # E23: THE FIX. The stripped object again, with the preload merely present.
    #      CROSS_LIBC_DLOPEN is deliberately NOT set: no dlopen
    #      interception, no ELF rewriting, nothing but version-compat.c's
    #      unversioned definitions sitting in the global lookup scope.
    gcc -shared -fPIC -O2 -Wall -Wextra -Wno-format-truncation -I/repo/src \
        /repo/src/cross-libc-dlopen.c /repo/src/forward-shim.c /repo/src/version-compat.c \
        -o cross-libc-dlopen.so -ldl 2>"$BERR" || bfail cross-libc-dlopen.so
    # ⛔ E23 is skipped WITH E22, not left running. E22's comment above says
    # why: with no trap in this libc the stripped object already returns 0, so
    # E23 passes whether or not version-compat.c does anything at all. It was
    # reporting MATCH on the ARM runner while asserting nothing, which is the
    # shape this repository calls a silent pass.
    # ⚠ The build stays unconditional: cross-libc-dlopen.so is used by the
    # host-dependency cases further down, which do not need the trap.
    # ⛔ CROSS_LIBC_DLOPEN=0 is stated rather than left unset. The feature is
    # ON by default now, and this case measures version-compat.c's unversioned
    # definitions sitting in the global lookup scope with NO dlopen
    # interception in the process. Relying on unset to mean off would have
    # turned this into a different measurement the day the default changed,
    # silently, and it would still have printed 0.
    if [ "$condvar_versions" -ge 2 ]; then
        run E23 OK "probe_cond_init()=0" \
            env CROSS_LIBC_DLOPEN=0 LD_PRELOAD=/work/cross-libc-dlopen.so \
                ./loader /work/verprobe_stripped.so probe_cond_init
    else
        echo "  E23    SKIPPED - it can only measure the fix where E22's trap"
        echo "         exists; without it the unstripped answer is already 0."
    fi

    # E116..E116j: a BARE SONAME. ld.so is the only thing that can resolve one,
    #      so it is asked first and the repair only runs after it resolved the
    #      name and refused it. The arms below are the answers this path has to
    #      give: the conventional directory, its feature-off control, the
    #      process's own search list, /etc/ld.so.conf, a name the loader never
    #      resolved, three shapes of a refused bundle copy, a musl object whose
    #      libc edge is the missing file, the transitive #67 shape, and a
    #      bundle object whose own dependency is missing.
    #
    #      The file needs GLIBC_2.38 and this process is glibc 2.31. Before the
    #      repair a bare name was never rewritten, so the caller's dlopen failed
    #      exactly as it does with no preload at all.
    #
    #      Where this host names the file is half the case. /etc/ld.so.conf
    #      here names the triplet directories and /usr/local/lib, NOT /usr/lib,
    #      which is the shape of the host that reported the Vulkan ICD gap:
    #      Arch and CachyOS write no directory into ld.so.conf at all, so the
    #      conventional list is what has to name the file ld.so just refused.
    #
    #      Every arm preloads shim_forward.so beside the preload. The rewrite
    #      removes the version tags, and the object then needs strlcpy and
    #      arc4random by name, which glibc 2.31 does not have. The checked-in
    #      forward-shim.c was generated for the 2.44 floor, so in this stage it
    #      covers none of them; shim_forward.so is the same stand-in E5 uses.
    #      A real AppImage regenerates the shim for its own floor at build time
    #      and the preload carries it, which is the configuration this stands in
    #      for.
    PRELOAD=/work/shim_forward.so:/work/cross-libc-dlopen.so
    cat > barename.c <<'CEOF'
#include <stdio.h>
#include <dlfcn.h>
static const char *argc_sym;
static void *load(const char *n) {
    void *h = dlopen(n, RTLD_NOW);
    if (!h) { printf("FAILED: %s\n", dlerror()); return NULL; }
    const char *sym = argc_sym ? argc_sym : "newlib_answer";
    int (*f)(void) = (int (*)(void))dlsym(h, sym);
    if (!f) { printf("FAILED: no %s: %s\n", sym, dlerror()); return NULL; }
    printf("OK: %s=%d\n", sym, f());
    return h;
}
int main(int argc, char **argv) {
    argc_sym = argc > 2 ? argv[2] : NULL;
    return load(argc > 1 ? argv[1] : "libcldbare.so") ? 0 : 1;
}
CEOF
    gcc -O2 barename.c -o barename -ldl 2>"$BERR" || bfail barename
    cp /work/libnew.so /usr/lib/libcldbare.so

    # E116a: the control. The preloads are present and the interposer is
    #        running; the only difference is the feature switch, and the
    #        prediction is the version refusal the loader gives on its own.
    #        That needle also proves the loader FOUND the file: were /usr/lib
    #        not on its search path the message would be "cannot open shared
    #        object file", which is the one failure this repair deliberately
    #        leaves alone.
    run E116a FAIL "GLIBC_2.38' not found" \
        env CROSS_LIBC_DLOPEN=0 LD_PRELOAD="$PRELOAD" ./barename libcldbare.so
    run E116 OK "OK: newlib_answer=99" \
        env LD_PRELOAD="$PRELOAD" ./barename libcldbare.so
    rm -f /usr/lib/libcldbare.so

    # E116b: the process's own search list. The file is in no conventional
    #        directory and no conf file names /work, so only the first entry of
    #        the repair's walk can answer. The loader finds it there too, which
    #        is what makes the pass-through fail at the version check.
    mkdir -p /work/bare-ldpath
    cp /work/libnew.so /work/bare-ldpath/libcldbare-ld.so
    run E116b OK "OK: newlib_answer=99" \
        env LD_LIBRARY_PATH=/work/bare-ldpath LD_PRELOAD="$PRELOAD" \
            ./barename libcldbare-ld.so

    # E116c: /etc/ld.so.conf. The loader finds the file through the explicit
    #        --library-path, which is not visible to the repair, and the repair
    #        can name it only through the conf file. That is the Debian/Ubuntu
    #        answer, and it is the branch a host that names its libdirs in the
    #        conf depends on.
    mkdir -p /work/bare-conf /etc/ld.so.conf.d
    cp /work/libnew.so /work/bare-conf/libcldbare-conf.so
    printf '/work/bare-conf\n' > /etc/ld.so.conf.d/zz-cld-bare.conf
    run E116c OK "OK: newlib_answer=99" \
        env -u LD_LIBRARY_PATH LD_PRELOAD="$PRELOAD" \
            $LD --library-path /work/bare-conf ./barename libcldbare-conf.so
    rm -f /etc/ld.so.conf.d/zz-cld-bare.conf

    # E116d: a name the loader NEVER resolved, but one the repair COULD name,
    #        because /usr/local/lib64 is on the conventional list and on no
    #        loader search path here. The answer must still be the loader's,
    #        and the classification is what makes that the answer: the message
    #        is read before the walk, so the walk never runs and there is no
    #        opportunity to turn a miss into a load it assembled itself.
    had_lib64=0
    [ -d /usr/local/lib64 ] && had_lib64=1
    if mkdir -p /usr/local/lib64 2>/dev/null; then
        cp /work/libnew.so /usr/local/lib64/libcldbare-nf.so
        run E116d OK "absent-name-not-repaired" sh -c '
            out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_DEBUG=1 \
                       LD_PRELOAD='$PRELOAD' ./barename libcldbare-nf.so 2>&1)
            case "$out" in
                *"bare libcldbare-nf.so, left alone: the loader did not resolve it"*"cannot open shared object file"*)
                    echo absent-name-not-repaired ;;
                *) echo "unexpected: $out" ;;
            esac'
        rm -f /usr/local/lib64/libcldbare-nf.so
        [ "$had_lib64" = 1 ] || rmdir /usr/local/lib64 2>/dev/null || true
    else
        echo "  E116d  SKIPPED - cannot create /usr/local/lib64: not root, and"
        echo "         a directory the loader does not search is what this needs."
    fi

    # E116e: the walk's bundle probe, on its own. The bundle has a copy of the
    #        name and the launcher did NOT put the bundle on the loader's path,
    #        so the loader refused the HOST copy and its message names the host.
    #        No message comparison can tell that the bundle owns the name, and
    #        the probe of <root>/<libdir> is the only thing that stops the
    #        repair. The host copy is one the repair WOULD load (E116's), so a
    #        missing probe fails at runtime here and not only in the trace: it
    #        rewrites and loads the host copy and prints OK: newlib_answer=99.
    #        The bundle copy only has to exist; it is never loaded.
    # E116f: the shape sharun builds, bundle on --library-path with the host
    #        copy behind it. Here the loader's message names the bundle object
    #        it refused, and that alone stops the repair.
    # E116g: the same from a bundle SUBDIRECTORY, which no probe of
    #        <root>/<libdir> can name, so the message is again the only
    #        evidence. Reading the REQUIRER rather than the provider is what
    #        keeps #67 working: in that report the PROVIDER is the bundle's
    #        libm and the refused object is the host driver.
    gcc -shared -fPIC -o /work/bare-broken.so -x c - 2>"$BERR" <<'CEOF' || bfail bare-broken.so
extern int cld_no_such_symbol(void);
int newlib_answer(void) { return cld_no_such_symbol(); }
CEOF

    BUNDLE=/work/bare-bundle
    mkdir -p "$BUNDLE/lib"
    cp /work/bare-broken.so "$BUNDLE/lib/libcldbare-b.so"
    cp /work/libnew.so /usr/lib/libcldbare-b.so
    run E116e OK "bundle-copy-not-replaced" sh -c '
        out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT='$BUNDLE' \
                   CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD='$PRELOAD' \
                   '$LD' --library-path /usr/lib \
                   ./barename libcldbare-b.so 2>&1)
        case "$out" in
            *"bare libcldbare-b.so lives in the bundle, left alone"*"GLIBC_2.38"*)
                echo bundle-copy-not-replaced ;;
            *) echo "unexpected: $out" ;;
        esac'

    BUNDLE=/work/bare-bundle-lp
    mkdir -p "$BUNDLE/lib"
    cp /work/bare-broken.so "$BUNDLE/lib/libcldbare-bp.so"
    cp /work/libnew.so /usr/lib/libcldbare-bp.so
    run E116f OK "bundle-copy-not-replaced-under-library-path" sh -c '
        out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT='$BUNDLE' \
                   CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD='$PRELOAD' \
                   '$LD' --library-path '$BUNDLE'/lib:/usr/lib \
                   ./barename libcldbare-bp.so 2>&1)
        case "$out" in
            *"bare libcldbare-bp.so: the loader'"'"'s refusal names the bundle, left alone"*"undefined symbol: cld_no_such_symbol"*)
                echo bundle-copy-not-replaced-under-library-path ;;
            *) echo "unexpected: $out" ;;
        esac'

    BUNDLE=/work/bare-bundle-sub
    mkdir -p "$BUNDLE/usr/lib"
    cp /work/bare-broken.so "$BUNDLE/usr/lib/libcldbare-bs.so"
    cp /work/libnew.so /usr/lib/libcldbare-bs.so
    run E116g OK "bundle-subdir-not-replaced" sh -c '
        out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT='$BUNDLE' \
                   CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD='$PRELOAD' \
                   '$LD' --library-path '$BUNDLE'/usr/lib:/usr/lib \
                   ./barename libcldbare-bs.so 2>&1)
        case "$out" in
            *"the loader'"'"'s refusal names the bundle, left alone"*"undefined symbol: cld_no_such_symbol"*)
                echo bundle-subdir-not-replaced ;;
            *) echo "unexpected: $out" ;;
        esac'

    # E116h: a MUSL-built object opened by bare SONAME. The loader finds it and
    #        then fails on its libc.musl-*.so.1 edge, which is the edge the
    #        repair drops. Reading that message as "the name was never resolved"
    #        would refuse the only repair that works, so the test is on the name
    #        dlopen() was given rather than on the phrase alone. atexit resolves
    #        from this preload's musl bridge, the same definition E2 stands in
    #        for with its own shim.
    cp /work/libprobe.so /usr/lib/libcldbare-musl.so
    run E116h OK "OK: probe_answer=42" \
        env LD_PRELOAD="$PRELOAD" ./barename libcldbare-musl.so probe_answer
    rm -f /usr/lib/libcldbare-musl.so

    # E116i: the shape #67 actually reported. The bare name resolves to a host
    #        object that needs nothing rewritten; the object BELOW it needs a
    #        version the provider on the search path does not have. Only the
    #        child is rewritten, and the top-level object still finds it because
    #        the rewritten copy keeps its SONAME.
    TRANS=/work/bare-trans
    mkdir -p "$TRANS"
    printf 'V1 { global: trans_foo; local: *; };\n' > "$TRANS/v1.map"
    printf 'V2 { global: trans_foo; local: *; };\n' > "$TRANS/v2.map"
    printf 'int trans_foo(void) { return 42; }\n' > "$TRANS/prov.c"
    printf 'extern int trans_foo(void);\nint trans_drv_answer(void) { return trans_foo(); }\n' > "$TRANS/drv.c"
    printf 'extern int trans_drv_answer(void);\nint trans_answer(void) { return trans_drv_answer(); }\n' > "$TRANS/top.c"
    gcc -shared -fPIC -Wl,--version-script="$TRANS/v1.map" -Wl,-soname,libtrans-prov.so \
        -o "$TRANS/libtrans-prov.so" "$TRANS/prov.c" 2>"$BERR" || bfail libtrans-prov.so
    gcc -shared -fPIC -Wl,-soname,libtrans-drv.so -o "$TRANS/libtrans-drv.so" \
        "$TRANS/drv.c" -L"$TRANS" -l:libtrans-prov.so 2>"$BERR" || bfail libtrans-drv.so
    gcc -shared -fPIC -Wl,--version-script="$TRANS/v2.map" -Wl,-soname,libtrans-prov.so \
        -o "$TRANS/libtrans-prov.so" "$TRANS/prov.c" 2>"$BERR" || bfail libtrans-prov-v2
    gcc -shared -fPIC -o /usr/lib/libcldbare-trans.so "$TRANS/top.c" \
        -L"$TRANS" -l:libtrans-drv.so 2>"$BERR" || bfail libcldbare-trans.so
    run E116i OK "OK: trans_answer=42" \
        env LD_LIBRARY_PATH="$TRANS" LD_PRELOAD="$PRELOAD" \
            ./barename libcldbare-trans.so trans_answer
    rm -f /usr/lib/libcldbare-trans.so

    # E116j: a bundle object whose own DEPENDENCY is the missing file, with a
    #        loadable host copy behind it. The loader's message names the
    #        dependency and never the bundle path, so no path comparison can
    #        tell that the object was the bundle's; the parent is left alone
    #        instead, and the bundle's refusal stands. The exception is a musl
    #        libc edge, which E116h pins.
    BUNDLE=/work/bare-bundle-md
    mkdir -p "$BUNDLE/usr/lib"
    printf 'int cld_md_stub(void) { return 0; }\n' > /work/cld-md-stub.c
    printf 'extern int cld_md_stub(void);\nint newlib_answer(void) { return cld_md_stub() + 42; }\n' > /work/cld-md.c
    gcc -shared -fPIC -Wl,-soname,libcldbare-missing999.so \
        -o /work/libcldbare-missing999.so /work/cld-md-stub.c 2>"$BERR" || bfail libcldbare-missing999.so
    gcc -shared -fPIC -Wl,-soname,libcldbare-md.so -o "$BUNDLE/usr/lib/libcldbare-md.so" \
        /work/cld-md.c -L/work -l:libcldbare-missing999.so 2>"$BERR" || bfail libcldbare-md.so
    rm -f /work/libcldbare-missing999.so
    cp /work/libnew.so /usr/lib/libcldbare-md.so
    run E116j OK "missing-dependency-not-replaced" sh -c '
        out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT='$BUNDLE' \
                   CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD='$PRELOAD' \
                   '$LD' --library-path '$BUNDLE'/usr/lib:/usr/lib \
                   ./barename libcldbare-md.so 2>&1)
        case "$out" in
            *"left alone: the loader did not resolve it"*"libcldbare-missing999.so: cannot open shared object file"*)
                echo missing-dependency-not-replaced ;;
            *) echo "unexpected: $out" ;;
        esac'

    # E116k: a RELATIVE path is a path too. `./name` carries a slash, so ld.so
    #        opens it as given rather than searching, and the repair has nothing
    #        to name. Before the gate tested for any slash this was classified as
    #        a bare name it never resolved: a trace line that read as the repair
    #        speaking about a name, and a second failed load to put the message
    #        back. The absence of that line is the assertion, the way E85 does it.
    run E116k OK "relative-path-not-a-bare-name" sh -c '
        out=$(env CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD='$PRELOAD' \
                   ./barename ./cld-relative-absent.so 2>&1)
        case "$out" in
            *"bare ./cld-relative-absent.so"*) echo "treated-as-a-bare-name: $out" ;;
            *"cannot open shared object file"*) echo relative-path-not-a-bare-name ;;
            *) echo "unexpected: $out" ;;
        esac'

    rm -rf /work/bare-bundle /work/bare-bundle-lp /work/bare-bundle-sub "$BUNDLE" "$TRANS" \
           /work/bare-broken.so /work/bare-ldpath /work/bare-conf \
           /work/cld-md.c /work/cld-md-stub.c \
           /usr/lib/libcldbare-b.so /usr/lib/libcldbare-bp.so /usr/lib/libcldbare-bs.so \
           /usr/lib/libcldbare-md.so

    # E102: the preload exports no name this host's own libc family also
    #      exports, beyond the audited interpositions. This is the case the
    #      aarch64 artefact shipped without: the generated shim defined
    #      __stack_chk_guard as a function stub, this architecture's loader
    #      exports the name as the process-wide stack canary, a preload
    #      definition wins every lookup in the process including the
    #      loader's own, and chromium's GPU process died with SIGSEGV under
    #      the preload with the feature switch off (issue #37). On the x86-64
    #      runner this libc exports no such name, because the canary lives
    #      at %fs:0x28 there, so the case passes both ways on that row and
    #      its teeth are the architectures whose loader owns the canary. It
    #      still guards every row against a collision of the same shape.
    #
    # ⚠ readelf over "$@", not "$1": the target is a LIST, libc plus its
    # loader, and the first shape of this check read only the first member
    # and found nothing. A case that cannot see its own defect is the
    # failure mode this repository calls a silent pass.
    #
    # ⚠ The exemptions are read out of the source that defines them, so the
    # assertion cannot drift from the forwarder set: dlopen is the project's
    # own interposition, and version-compat.c's forwarders each forward to
    # the default definition they displaced.
    host_libc="/lib/$TRIPLET/libc.so.6"
    [ -f "$host_libc" ] || host_libc="/usr/lib/$TRIPLET/libc.so.6"
    defined_names() {
        # The [<localentry>: 8] column PPC64 ELFv2 readelf prints between
        # visibility and index is stripped for the same reason as in
        # scripts/verify-artifacts.sh: unstripped, every name parses as 8].
        readelf --dyn-syms -W "$@" 2>/dev/null |
            sed 's/\[<localentry>:[^]]*\]//' |
            awk '$7 != "UND" && ($5 == "GLOBAL" || $5 == "WEAK") &&
                 $6 == "DEFAULT" { n = $8; sub(/@.*/, "", n); print n }' |
            sort -u
    }
    { printf '%s\n' dlopen cross_libc_dlopen_init_now
      sed -n 's/^VC_VISIBLE .*[ *]\([A-Za-z_][A-Za-z0-9_]*\)(.*/\1/p' \
          /repo/src/version-compat.c
    } | sort -u > /work/e102-exempt
    { defined_names /work/cross-libc-dlopen.so
      defined_names "$host_libc" "$LIBDIR2/$LDSO"
    } | sort | uniq -d | grep -vxF -f /work/e102-exempt \
        > /work/e102-collisions || true
    # ⛔ The colliding names are PRINTED, not just the verdict. The first
    # shape asserted only that the file was empty, so a failure was
    # `E102 MISMATCH` naming nothing; verify-artifacts.sh prints them and
    # this case now does too. The needle is echoed only when the list is
    # empty, so a collision cannot fall through to a pass.
    run E102 OK "no libc-family name reexported" sh -c '
        if [ -s /work/e102-collisions ]; then
            echo "E102: the preload reexports names this libc family also has:"
            sed "s/^/        /" /work/e102-collisions
        else
            echo no libc-family name reexported
        fi'

    # ---- the deprecated ANYLINUX_* spellings, and that they are gone ------
    #
    # Every control here used to have a second spelling, read as a deprecated
    # alias so that a bundle built before the rename kept working. No such
    # bundle exists: this project has never published a release, so nothing
    # sets one, and carrying the aliases meant every control had two names and
    # one of them appeared in no document.
    #
    # ⛔ These two are a PAIR and neither means anything alone. E84 says the
    # debug control works, so E85's silence is the alias being gone rather than
    # the preload failing to load at all. E85 MISMATCHED before the aliases
    # were removed, which is what makes it a measurement.
    #
    # ⚠ E85 asserts an ABSENCE, and `run` can only assert that a string is
    # present, so the absence is turned into a word. Reading grep's status
    # inside the case is deliberate and is not the "exit code through a pipe"
    # trap: the pipeline IS the assertion here, not a check whose code is being
    # misread.
    #
    # ⚠ ANYLINUX_LIB_DEBUG is still set by experiments/40-appimage.sh and by
    # scripts/_upstream-controls-inner.sh, and must stay. Those drive
    # UPSTREAM's binary, which understands only the old names, and
    # scripts/verify-upstream-controls.sh measures the difference.
    # E84: the control, and both halves are needed. "global-scope lib" is
    #      printed only from the ENABLED path; "dlopen pass-through" is
    #      printed from both, and a case needling that would pass with the
    #      feature off. Measured on debian:bullseye-slim before this needle
    #      was chosen.
    run E84 OK "global-scope lib" \
        env CROSS_LIBC_DLOPEN=1 CROSS_LIBC_DLOPEN_DEBUG=1 \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/verprobe.so probe_cond_init

    # E85: the DEBUG alias is gone. Feature on under its new name, so the
    #      interposer IS running and E84 proves it prints; only the debug
    #      control is spelled the old way, so one variable is under test.
    #      ⚠ An absence, and `run` can only assert presence, so the absence is
    #      turned into a word. Reading grep's answer inside the case is the
    #      assertion here, not an exit code being read through a pipe.
    run E85 OK "debug-alias-is-silent" sh -c \
        'out=$(env CROSS_LIBC_DLOPEN=1 ANYLINUX_LIB_DEBUG=1 \
                   LD_PRELOAD=/work/cross-libc-dlopen.so \
                   ./loader /work/verprobe.so probe_cond_init 2>&1)
         case "$out" in
             *"[cross-libc-dlopen.so]"*) echo "debug-alias-STILL-READ" ;;
             *)                          echo "debug-alias-is-silent" ;;
         esac'

    # E86: the ENABLE alias is gone, and now that the feature is on by default
    #      the way to show that is to try to TURN IT OFF with the old name.
    #      A build that still read the alias would bail at mode=0 here.
    run E86 OK "global-scope lib" \
        env ANYLINUX_LIB_FOREIGN_DLOPEN=0 CROSS_LIBC_DLOPEN_DEBUG=1 \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/verprobe.so probe_cond_init

    # ---- on by default, and the off switch that makes the controls work ----
    #
    # ⭐ The point of the default. A consumer that preloads the object and asks
    # for nothing else gets the feature. Before this, it got a run that did
    # nothing and said nothing about why, unless it also shipped a marker file
    # or set a variable.
    #
    # ⚠ CROSS_LIBC_DLOPEN_DEBUG is set only so the object reports what it did.
    # It does not enable anything: E90 has it set too and reads mode=0.
    run E89 OK "global-scope lib" \
        env CROSS_LIBC_DLOPEN_DEBUG=1 LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/verprobe.so probe_cond_init

    # E90: and OFF is still reachable, which is what every A/B control in
    #      experiments/40-appimage.sh depends on for its "feature off" arm.
    #      ⛔ Without this, E89 would be a one-sided result: "it is on" means
    #      nothing if it cannot be turned off.
    run E90 OK "attempt bail: mode=0" \
        env CROSS_LIBC_DLOPEN=0 CROSS_LIBC_DLOPEN_DEBUG=1 \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/verprobe.so probe_cond_init

    # ---- libcrypt.so.1: the bundle's copy, never the host's --------------
    #
    # It moved off cld_global_scope_libs[] onto cld_global_scope_bundled[].
    # The two lists differ in one way that matters: every entry on the first
    # has a host copy worth loading, because a host driver built against the
    # host's own libm wants the host's libm. libcrypt is not that. It is a
    # separate package, a musl host has none at all (Alpine keeps crypt inside
    # libc.so), and a glibc host's copy may be a 131232-byte ufc-crypt or a
    # 32768-byte libxcrypt, either of which disagrees with the musl object
    # that calls it about the size of struct crypt_data. Measured on glibc
    # 2.24: SIGSEGV. The bundle's copy is chosen by whoever assembled the
    # bundle and matches the runtime it carries, so that one is loaded.
    #
    # ⛔ E111, E112 and E113 are a set, in the shape E84/E85 already use.
    #   E111  the host copy is NOT reached, with no bundle copy present
    #   E112  the other libraries ARE still loaded, so a build whose
    #         constructor stopped running cannot pass E111 by printing nothing
    #   E113  a bundle copy IS loaded, so E111 cannot pass by the feature
    #         having stopped working in the other direction
    run E111 OK "libcrypt-not-loaded-from-host" sh -c \
        'out=$(env CROSS_LIBC_DLOPEN_DEBUG=1 CROSS_LIBC_DLOPEN_ROOT=/work/nocrypt \
                   LD_PRELOAD=/work/cross-libc-dlopen.so \
                   ./loader /work/verprobe.so probe_cond_init 2>&1)
         case "$out" in
             *"global-scope lib libcrypt.so.1: loaded"*) echo "libcrypt-LOADED-FROM-HOST" ;;
             *"global-scope bundled libcrypt.so.1: not bundled"*) echo "libcrypt-not-loaded-from-host" ;;
             *) echo "no-libcrypt-line-at-all" ;;
         esac'

    # ⚠ The needle is narrowed to the line E111 would have matched, so this
    # cannot pass on some other library's line. `run` greps for a substring of
    # the whole output and the debug trace prints several "global-scope lib"
    # lines; the first version needled only that prefix and was scored MATCH
    # on the LIBVA line, which is to say it asserted nothing about libm.
    run E112 OK "global-scope lib libm.so.6: loaded" sh -c \
        'out=$(env CROSS_LIBC_DLOPEN_DEBUG=1 CROSS_LIBC_DLOPEN_ROOT=/work/nocrypt \
                   LD_PRELOAD=/work/cross-libc-dlopen.so \
                   ./loader /work/verprobe.so probe_cond_init 2>&1)
         case "$out" in
             *"global-scope lib libm.so.6: loaded"*) echo "global-scope lib libm.so.6: loaded" ;;
             *) echo "controller-missing" ;;
         esac'

    # E113: the other direction. A bundle that DOES carry libcrypt.so.1 gets
    #       it loaded, which is the whole point of the second list. A build
    #       that had dropped the name outright would report "not bundled" here
    #       too, and pass E111 for the wrong reason.
    #
    #       ⚠ E113 scores a debug line, so it says the file was opened and not
    #       that anything resolved. E114 below is the case that asks the
    #       second question; this one is here so a bundle-tier regression
    #       names itself rather than surfacing as E114's failure.
    # ⚠ libcrypt.so.1 is a SYMLINK in this image, so `find -type f` matches
    # nothing and the first version of this case copied no library at all and
    # then failed for that reason. Resolve the target, do not guess the name.
    #
    # ⛔ The copy comes from the image's own file, so this case cannot tell
    # "the bundle list loaded it" from "the soname was already mapped". That
    # is a real limit and it is why E114 exists: only a probe object can say
    # which copy answered. This case is here so a bundle-tier regression names
    # itself instead of surfacing as E114's failure.
    mkdir -p /work/hascrypt/lib
    _lc=$(find / -name 'libcrypt.so.1*' 2>/dev/null | head -1)
    if [ -z "$_lc" ]; then
        echo "  E113   SKIPPED - no libcrypt.so.1 in this image, so there is"
        echo "         nothing to place in the bundle. E114b needs one too."
    else
        _real=$(readlink -f "$_lc" 2>/dev/null || echo "$_lc")
        cp "$_real" /work/hascrypt/lib/libcrypt.so.1
    fi
    # E114: the assertion none of the three above can make, and the reason
    #       tests/cryptprobe.c exists. E111, E112 and E113 all score the
    #       preload's own debug lines, and a debug line says what the code
    #       meant to do, not whether a symbol resolved. Measured: a build that
    #       opened the bundle copy RTLD_LOCAL instead of RTLD_GLOBAL printed
    #       the identical "loaded" line and passed all three, while the probe
    #       object still failed with "undefined symbol: crypt".
    #
    #       The probe is a shared object with crypt UNDEFINED and no DT_NEEDED
    #       on a provider, which is the shape of a musl-built host driver once
    #       cross-libc-dlopen drops its libc edge. It returns a bitmask, and
    #       every bit is a separate question: loaded at all, returned
    #       something, answered from outside itself, and gave the hash
    #       libxcrypt gives rather than musl's DES fallback for an unknown
    #       salt. 15 is all four.
    gcc -shared -fPIC -O2 /repo/tests/cryptprobe.c -o /work/libcryptprobe.so \
        -Wl,--unresolved-symbols=ignore-all 2>"$BERR" || bfail cryptprobe
    run E114 FAIL "undefined symbol: crypt" \
        env CROSS_LIBC_DLOPEN_ROOT=/work/nocrypt \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/libcryptprobe.so crypt_probe
    # 31, not 15: bit 16 is the one that proves the BUNDLE's copy answered.
    # ⛔ Without it the case passes on the host's own libcrypt, because the
    # loader still searches /etc/ld.so.cache: measured, a list naming the
    # wrong soname returned 15 from /lib/x86_64-linux-gnu/libcrypt.so.1.
    run E114b OK "crypt_probe()=31" \
        env CROSS_LIBC_DLOPEN_ROOT=/work/hascrypt \
            CLD_CRYPT_PROBE_ROOT=/work/hascrypt \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./loader /work/libcryptprobe.so crypt_probe

    run E113 OK "libcrypt.so.1: loaded from the bundle" sh -c \
        'out=$(env CROSS_LIBC_DLOPEN_DEBUG=1 CROSS_LIBC_DLOPEN_ROOT=/work/hascrypt \
                   LD_PRELOAD=/work/cross-libc-dlopen.so \
                   ./loader /work/verprobe.so probe_cond_init 2>&1)
         case "$out" in
             *"global-scope bundled libcrypt.so.1: loaded"*) echo "libcrypt.so.1: loaded from the bundle" ;;
             *) echo "bundle-copy-ignored: $(printf %s "$out" | grep -c libcrypt)" ;;
         esac'

    # E115: the first call to a forwarded symbol must not allocate. An
    #       allocator that calls sched_getaffinity() during its own init (FEX's
    #       jemalloc) holds its init lock there, so an allocation made from
    #       inside the call deadlocks. tests/initalloc.c reports that as exit 3
    #       where the real thing hangs with nothing printed.
    # E115a is the control, for both builds of the allocator: without the
    #       preload each exits 0, so a 3 below comes from the object under test
    #       and not from the allocator or the harness. It runs sh, not true,
    #       because a bare true never allocates without the preload and the
    #       allocator's init would not run at all; armed=1,1 says it did.
    # E115b is the part this project cannot remove. glibc 2.33 and older calloc
    #       a thread's error buffer on its first dl* call, so an allocator that
    #       has not made one yet still re-enters through dlsym() on this
    #       floor. E115 takes that allocation before the clock starts, because
    #       it measures what the preload owns. E115b measures the rest, and a
    #       floor on glibc 2.34 or newer turns it into a MISMATCH on purpose,
    #       which is the cue to delete the limit from docs/limits.md.
    gcc -shared -fPIC -O2 -Wall -Wextra /repo/tests/initalloc.c -o /work/initalloc.so \
        -pthread -ldl 2>"$BERR" || bfail initalloc
    gcc -shared -fPIC -O2 -Wall -Wextra -DINITALLOC_COLD /repo/tests/initalloc.c \
        -o /work/initalloc-cold.so -pthread -ldl 2>"$BERR" || bfail initalloc-cold
    run E115a OK "initalloc-exit=0 cold-exit=0 armed=1,1" sh -c \
        'out=$(LD_PRELOAD=/work/initalloc.so /bin/sh -c : 2>&1); a=$?
         n=$(printf %s "$out" | grep -c "initalloc: init ran")
         out=$(LD_PRELOAD=/work/initalloc-cold.so /bin/sh -c : 2>&1); b=$?
         m=$(printf %s "$out" | grep -c "initalloc: init ran")
         echo "initalloc-exit=$a cold-exit=$b armed=$n,$m"'
    # ⚠ An exit 0 alone is also what a preload or an allocator that ld.so
    # ignored produces. E115 therefore counts two lines: the allocator saying
    # its init ran, and the forwarder's own resolution line. 1 and 1 means both
    # objects loaded and sched_getaffinity() was resolved through the preload.
    run E115 OK "initalloc-exit=0 armed=1 resolved=1" sh -c \
        'out=$(env CROSS_LIBC_DLOPEN_DEBUG=1 \
                   LD_PRELOAD=/work/cross-libc-dlopen.so:/work/initalloc.so /bin/true 2>&1)
         rc=$?
         echo "initalloc-exit=$rc armed=$(printf %s "$out" | grep -c "initalloc: init ran") resolved=$(printf %s "$out" | grep -c "version-compat: sched_getaffinity@")"'
    run E115b OK "cold-exit=3 via calloc" sh -c \
        'out=$(LD_PRELOAD=/work/cross-libc-dlopen.so:/work/initalloc-cold.so /bin/true 2>&1)
         rc=$?
         echo "cold-exit=$rc via $(printf %s "$out" | sed -n "s/.* via //p")"'

    # E24: the trap stated in terms of libc alone, the obsolete definition
    #      really does reject the attribute Mesa passes.
    # E25: the memcpy exclusion is justified, not assumed.
    # E27: WHICH resolution primitive may be trusted. dlsym(RTLD_NEXT) answers
    #      with the obsolete definition on glibc 2.31 and the default one on
    #      2.41, which is exactly why version-compat.c reads the version name
    #      out of the ELF and uses dlvsym.
    gcc -O2 /repo/tests/vertrap.c -o vertrap -ldl -lpthread 2>"$BERR" || bfail vertrap
    run E24 OK "e24 PASSED" ./vertrap e24
    run E25 OK "e25 PASSED" ./vertrap e25
    run E27 OK "e27 PASSED" ./vertrap e27

    # E26: the audit. A future glibc must not be able to add a trap that
    #      version-compat.c neither forwards nor explicitly declines.
    run E26 OK "every trap in this libc is forwarded" \
        python3 /repo/tools/version_traps.py /lib/$TRIPLET/libc.so.6 \
                --check /repo/src/version-compat.c --quiet

    # ---- I. the failure report says the right thing ----------------------
    #
    # A DT_NEEDED that cannot be opened makes every symbol it would have
    # provided look unresolved. The old report blamed the bundled glibc for
    # all of them and pointed at CROSS_LIBC_DLOPEN_RUNTIME=host, which cannot help:
    # 258 LLVM symbols, none of which any libc has ever exported (issue #1).
    echo
    echo "-- I. diagnosing a dependency that could not be opened ----------"
    cat > vendor.c <<'VEOF'
__attribute__((visibility("default"))) int LLVMGetTargetFromTriple(void) { return 1; }
__attribute__((visibility("default"))) int _ZN4llvm9Attribute16getWithAlignmentEv(void) { return 2; }
VEOF
    cat > user.c <<'UEOF'
extern int LLVMGetTargetFromTriple(void);
extern int _ZN4llvm9Attribute16getWithAlignmentEv(void);
__attribute__((visibility("default")))
int use(void) { return LLVMGetTargetFromTriple() + _ZN4llvm9Attribute16getWithAlignmentEv(); }
UEOF
    gcc -shared -fPIC -O2 vendor.c -o libvendor.so.1 -Wl,-soname,libvendor.so.1
    gcc -shared -fPIC -O2 user.c -o hostdep.so -L"$PWD" -l:libvendor.so.1
    mkdir -p gone && mv libvendor.so.1 gone/      # now unfindable, as on Gentoo

    # E28: the report names the dependency instead of accusing the libc.
    run E28 FAIL "dependencies could not be opened" \
        env CROSS_LIBC_DLOPEN=1 CROSS_LIBC_DLOPEN_DEBUG=1 \
            LD_PRELOAD=/work/cross-libc-dlopen.so ./loader /work/hostdep.so use

    # E29: and the message the CALLER gets is still ld.so's, not one of the
    #      report's own dlsym misses. Every failed probe replaces the pending
    #      dlerror(), so without care the app is told this preload has an
    #      undefined symbol, the wrong object entirely.
    run E29 FAIL "libvendor.so.1: cannot open shared object file" \
        env CROSS_LIBC_DLOPEN=1 CROSS_LIBC_DLOPEN_DEBUG=1 \
            LD_PRELOAD=/work/cross-libc-dlopen.so ./loader /work/hostdep.so use
fi

echo
echo "-- K. dlopen scope: what a plugin can see of its loader's closure --"
#
# A driver does not always declare everything it uses. Classic Mesa's DRI
# driver imports _glapi_* with NO DT_NEEDED edge on libglapi.so.0: natively
# that resolves because libGL.so.1 is in the GLOBAL scope and pulled libglapi
# in as its own dependency. A loader that dlopens libGL RTLD_LOCAL breaks that
# without touching either file, and the driver fails with "undefined symbol"
# for a symbol that is present in the process.
#
# Reproduced here in three tiny objects rather than by finding a 2014 Mesa: the
# mechanism is a property of ld.so, not of Mesa, and stating it in twelve lines
# is worth more than a distro that has to be excavated. It is the reason
# src/gl-fwd.c asks for RTLD_GLOBAL, and the reason it asks only for the ONE
# object it loads, rather than making every cross-libc dlopen global.
cat > prov.c <<'CEOF'
__attribute__((visibility("default"))) int prov_symbol(void) { return 7; }
CEOF
cat > mid.c <<'CEOF'
extern int prov_symbol(void);
__attribute__((visibility("default"))) int mid_entry(void) { return prov_symbol(); }
CEOF
cat > plug.c <<'CEOF'
/* imports prov_symbol with no DT_NEEDED edge to whoever defines it */
extern int prov_symbol(void);
__attribute__((visibility("default"))) int plug_entry(void) { return prov_symbol() + 1; }
CEOF
cat > scope.c <<'CEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
/* argv[1] = "local" | "global": how the MIDDLE object is loaded. */
int main(int argc, char **argv) {
    int global = argc > 1 && argv[1][0] == 'g';
    void *mid = dlopen("./libmid.so", RTLD_NOW | (global ? RTLD_GLOBAL : RTLD_LOCAL));
    if (!mid) { printf("FAILED: mid: %s\n", dlerror()); return 1; }
    void *plug = dlopen("./libplug.so", RTLD_NOW | RTLD_GLOBAL);
    if (!plug) { printf("FAILED: plugin: %s\n", dlerror()); return 1; }
    int (*f)(void) = dlsym(plug, "plug_entry");
    printf("OK: plug_entry()=%d\n", f ? f() : -1);
    return 0;
}
CEOF
gcc -shared -fPIC -O2 prov.c -o libprov.so -Wl,-soname,libprov.so
gcc -shared -fPIC -O2 mid.c  -o libmid.so  -Wl,-soname,libmid.so -L"$PWD" -l:libprov.so -Wl,-rpath,"$PWD"
gcc -shared -fPIC -O2 plug.c -o libplug.so -Wl,-soname,libplug.so
gcc -O2 scope.c -o scope -ldl

# E54: the loader's closure loaded RTLD_LOCAL. The plugin's undeclared import
#      cannot see it, and the message names a symbol that IS in the process.
run E54 FAIL "undefined symbol: prov_symbol" ./scope local
# E55: the same two files, the middle one RTLD_GLOBAL. Nothing else changed.
run E55 OK   "plug_entry()=8"                ./scope global

echo
echo "-- L. preload constructor order --------------------------------"
#
# gl-fwd.so's constructor dlopens a HOST library, which needs the bundled libc
# runtime set that cross-libc-dlopen.so's constructor puts in the global scope. So
# the order matters, and the intuitive answer is wrong: ld.so runs preload
# constructors in REVERSE of the list. Listing gl-fwd.so after cross-libc-dlopen.so,
# which is what a reader would write and what upstream's packaging note said,
# runs it FIRST. Measured, because the alternative is to depend on it.
cat > ctor.c <<'CEOF'
#include <stdio.h>
__attribute__((constructor)) static void c(void) { fputs(NAME "\n", stderr); }
CEOF
cat > ctormain.c <<'CEOF'
int main(void) { return 0; }
CEOF
gcc -shared -fPIC -DNAME='"ctor-A"' ctor.c -o ctorA.so
gcc -shared -fPIC -DNAME='"ctor-B"' ctor.c -o ctorB.so
gcc -O2 ctormain.c -o ctormain
# E56: A listed first, B listed second, so B's constructor runs first.
run E56 OK "ctor-B" env LD_PRELOAD="$PWD/ctorA.so:$PWD/ctorB.so" ./ctormain
# E57: and it is the ORDER that decides it, not the file: swap them and the
#      first line swaps too. Without this pair, E56 alone cannot tell "reverse
#      order" from "B always happens to go first".
run E57 OK "ctor-A" env LD_PRELOAD="$PWD/ctorB.so:$PWD/ctorA.so" ./ctormain

echo
echo "-- M. a trampoline forwards any signature ----------------------"
#
# src/gl-fwd.c forwards 3470 entry points as two-instruction tail jumps rather
# than as C wrappers, because a wrapper needs a prototype and a wrong prototype
# corrupts arguments silently. The claim being tested is that a tail jump is
# signature-independent: same object, same trampoline, called through six
# different shapes including a float-heavy one and a varargs one.
cat > tgt.c <<'CEOF'
#include <stdarg.h>
#include <string.h>
__attribute__((visibility("default")))
long t_ints(long a, long b, long c, long d, long e, long f, long g, long h) {
    return a + b*2 + c*3 + d*4 + e*5 + f*6 + g*7 + h*8;
}
__attribute__((visibility("default")))
double t_floats(double a, double b, double c, double d,
                double e, double f, double g, double h, double i) {
    return a + b*2 + c*3 + d*4 + e*5 + f*6 + g*7 + h*8 + i*9;
}
__attribute__((visibility("default")))
long t_varargs(const char *fmt, ...) {
    va_list ap; long sum = 0; va_start(ap, fmt);
    for (const char *p = fmt; *p; p++)
        sum += (*p == 'd') ? (long)va_arg(ap, double) : va_arg(ap, long);
    va_end(ap); return sum;
}
struct big { long v[6]; };
__attribute__((visibility("default")))
struct big t_struct(struct big in) { for (int i = 0; i < 6; i++) in.v[i] *= 2; return in; }
CEOF
cat > tramp.c <<'CEOF'
/* the same trampoline shape src/gl-fwd.c generates, by hand for four names */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
__attribute__((visibility("hidden"))) void *glfwd_tab[4];
#define STUB(i, n) __asm__(".text\n.globl " #n "\n.type " #n ",@function\n" \
        #n ":\n\t.byte 0xf3,0x0f,0x1e,0xfa\n\tjmp *glfwd_tab+8*" #i "(%rip)\n")
STUB(0, t_ints);
STUB(1, t_floats);
STUB(2, t_varargs);
STUB(3, t_struct);
extern long t_ints(long, long, long, long, long, long, long, long);
extern double t_floats(double, double, double, double, double, double, double, double, double);
extern long t_varargs(const char *, ...);
struct big { long v[6]; };
extern struct big t_struct(struct big);
static const char *names[4] = { "t_ints", "t_floats", "t_varargs", "t_struct" };
int main(void) {
    void *h = dlopen("./libtgt.so", RTLD_NOW);
    if (!h) { printf("FAILED: %s\n", dlerror()); return 1; }
    for (int i = 0; i < 4; i++) glfwd_tab[i] = dlsym(h, names[i]);
    long i8 = t_ints(1,2,3,4,5,6,7,8);
    double f9 = t_floats(1,2,3,4,5,6,7,8,9);
    long va = t_varargs("dldl", 1.5, 2L, 3.5, 4L);
    struct big in = {{1,2,3,4,5,6}}, out = t_struct(in);
    int ok = (i8 == 204) && (f9 > 284.99 && f9 < 285.01) && (va == 10) &&
             (out.v[0] == 2 && out.v[5] == 12);
    printf("%s: ints=%ld floats=%.2f varargs=%ld struct=[%ld..%ld]\n",
           ok ? "OK" : "FAILED", i8, f9, va, out.v[0], out.v[5]);
    return ok ? 0 : 1;
}
CEOF
gcc -shared -fPIC -O2 tgt.c -o libtgt.so -Wl,-soname,libtgt.so
# E58: eight integer registers, nine float registers, a varargs call whose %al
#      carries the float count, and a struct returned through hidden memory,
#      all through a jump that knows none of their shapes.
#
# ⚠ This section's STUB macro is x86-64 machine code written by hand: an
# endbr64 as four literal bytes, then `jmp *glfwd_tab+8*i(%rip)`. It is a
# miniature of src/gl-fwd.c's trampoline, not that trampoline, and it cannot
# assemble anywhere else. On aarch64 gas rejects it with "unknown mnemonic
# `jmp'", the binary is never produced, and E58 reported "./tramp: No such
# file or directory", which names the wrong thing entirely.
#
# The capability this stage lacks on aarch64 is a hand-written x86-64
# trampoline. What the REAL aarch64 trampolines do is measured, on this same
# host, by E69 through E73 in section N and by E76/E76b in section P: those
# build src/gl-fwd.c itself rather than a copy of it.
if [ "$(uname -m)" = x86_64 ]; then
    gcc -O2 $CET tramp.c -o tramp -ldl
    run E58 OK "OK: ints=204" ./tramp
else
    echo "  E58    SKIPPED - section M's trampoline is hand-written x86-64 asm"
    echo "         and this host is $(uname -m). src/gl-fwd.c's own aarch64"
    echo "         trampolines are measured by E69-E73 and E76/E76b."
fi

echo
echo "-- N. the resolver: a table slot that can run code -------------"
#
# E58 measures a trampoline whose slot already holds an address. That design
# could not do anything AT the first call, which cost two things: the host
# stack had to be loaded in every process whether or not it would be used, and
# an entry point the host does not implement was a silent zero.
#
# src/gl-fwd.c now starts every slot at a register-saving resolver and the
# trampoline carries its own index. These cases measure that resolver, the
# real one, built from src/gl-fwd.c with a four-name table, not a copy of it
# that could drift. libtgt.so from section M is the "host library".
cat > tgt-fwd.h <<'CEOF'
#ifndef GLFWD_SONAME
#define GLFWD_SONAME  "libtgt.so"
#define GLFWD_COUNT   5
#endif
GLFWD_SYM(0, t_ints)
GLFWD_SYM(1, t_floats)
GLFWD_SYM(2, t_varargs)
GLFWD_SYM(3, t_struct)
GLFWD_SYM(4, t_absent)
CEOF
# t_absent is in the table and NOT in libtgt.so, which is the 1097-entry-point
# case in miniature: a name the shim must export and the host cannot provide.
cp /repo/src/gl-fwd.c /repo/src/ld-conf.h /repo/src/cld-env.h .
gcc -shared -fPIC -O2 -Wall -Wextra -Wno-format-truncation $CET \
    -DGLFWD_TABLE='"tgt-fwd.h"' -DGLFWD_TAG='"tgt-fwd.so"' \
    -DGLFWD_GETPROC='"t_getproc"' \
    -Wl,-soname,libtgt.so gl-fwd.c -o tgt-fwd.so -ldl 2>"$BERR" || bfail tgt-fwd.so

cat > tramp2.c <<'CEOF'
/* Calls each entry point TWICE. The first call goes through the resolver with
   every argument still in its register; the second goes through the patched
   slot. If the resolver drops or reorders anything, the two disagree -- and a
   test that called once could not tell the difference. */
#include <stdio.h>
struct big { long v[6]; };
extern long   t_ints(long, long, long, long, long, long, long, long);
extern double t_floats(double, double, double, double, double, double, double, double, double);
extern long   t_varargs(const char *, ...);
extern struct big t_struct(struct big);
extern long   t_absent(long, long);
int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    long   i1 = t_ints(1,2,3,4,5,6,7,8),   i2 = t_ints(1,2,3,4,5,6,7,8);
    double f1 = t_floats(1,2,3,4,5,6,7,8,9), f2 = t_floats(1,2,3,4,5,6,7,8,9);
    long   v1 = t_varargs("dldl", 1.5, 2L, 3.5, 4L),
           v2 = t_varargs("dldl", 1.5, 2L, 3.5, 4L);
    struct big in = {{1,2,3,4,5,6}}, s1 = t_struct(in), s2 = t_struct(in);
    long   a1 = t_absent(7, 9);
    int first = (i1 == 204) && (f1 > 284.99 && f1 < 285.01) && (v1 == 10) &&
                (s1.v[0] == 2 && s1.v[5] == 12);
    int same  = (i1 == i2) && (f1 == f2) && (v1 == v2) &&
                (s1.v[0] == s2.v[0] && s1.v[5] == s2.v[5]);
    printf("%s: first-call ints=%ld floats=%.2f varargs=%ld struct=[%ld..%ld]"
           " second-call-identical=%s absent-returned=%ld\n",
           (first && same && a1 == 0) ? "OK" : "FAILED",
           i1, f1, v1, s1.v[0], s1.v[5], same ? "yes" : "no", a1);
    return (first && same && a1 == 0) ? 0 : 1;
}
CEOF
cat > mapped.c <<'CEOF'
/* Links the shim's soname. With no argument it calls NOTHING; with one it
   makes a single call. Then it asks the KERNEL what is mapped, because "it
   started faster" is not evidence about what was loaded. */
#include <stdio.h>
#include <string.h>
extern long t_ints(long, long, long, long, long, long, long, long);
int main(int argc, char **argv) {
    long called = (argc > 1) ? t_ints(1,2,3,4,5,6,7,8) : -1;
    FILE *f = fopen("/proc/self/maps", "r");
    char line[4096]; int host = 0, shim = 0;
    while (f && fgets(line, sizeof line, f)) {
        if (strstr(line, "/libtgt.so"))  host = 1;
        if (strstr(line, "/tgt-fwd.so")) shim = 1;
    }
    if (f) fclose(f);
    int want_host = (argc > 1);
    int ok = shim && (host == want_host);
    printf("%s: shim mapped=%d target mapped=%d (called=%ld)\n",
           ok ? "OK" : "FAILED", shim, host, called);
    return ok ? 0 : 1;
}
CEOF
# Linked against the SHIM, not against libtgt.so: the shim carries libtgt.so's
# SONAME, so DT_NEEDED reads libtgt.so and ld.so binds it to whichever object
# claims that name, which is the whole mechanism, reproduced in miniature.
# t_absent exists only in the shim, so this is also the only thing that links.
# --no-as-needed because mapped.c with no argument references nothing, and the
# default would drop the DT_NEEDED that the case is about.
gcc -O2 $CET tramp2.c -o tramp2 ./tgt-fwd.so -Wl,-rpath,"$PWD"
gcc -O2 $CET mapped.c -o mapped ./tgt-fwd.so -Wl,--no-as-needed \
    -Wl,-rpath,"$PWD"

# The shim owns libtgt.so's soname, so the ONE name it is allowed to resolve
# cannot come from ld.so, because ld.so would hand back the shim. CROSS_LIBC_DLOPEN_GL_HOST_DIR
# is the handoff that names the directory to look in.
fwd() { env LD_PRELOAD="$PWD/tgt-fwd.so" CROSS_LIBC_DLOPEN_GL_HOST_DIR="$PWD" "$@"; }

# E69: eight integer registers, nine float registers, a varargs %al count and a
#      struct returned through hidden memory, all surviving a C call made in
#      the MIDDLE of the forward. And the second call agrees with the first,
#      which is what says the slot was patched with the right address rather
#      than that the resolver got lucky once.
run E69 OK "OK: first-call ints=204" fwd ./tramp2

# E70: and it really was resolved at the CALL and not in a constructor. If
#      anything ever moves the load back into the constructor, this notices.
run E70 OK "none resolved yet" fwd env CROSS_LIBC_DLOPEN_DEBUG=1 ./tramp2

# E71/E71b: B4, asked of /proc/self/maps. Same binary, one argument apart: a
#      process that links the soname and calls nothing must not map the target,
#      and the same process that makes ONE call must. Single-sided, E71 would
#      also pass if the shim were simply broken.
run E71  OK "shim mapped=1 target mapped=0" fwd ./mapped
run E71b OK "shim mapped=1 target mapped=1" fwd ./mapped call

# E72: B1. The entry point the host does not implement is CALLED, and the shim
#      names it. Before the resolver existed this returned zero in silence,
#      which is the failure mode this repository warns about most.
run E72 OK "ABSENT entry point called: t_absent" \
    fwd env CROSS_LIBC_DLOPEN_DEBUG=1 ./tramp2

# E73: and the number an application can now be measured by, namely how much of a
#      dispatcher it actually touches. Five names, four the host has, five
#      called. This is the counter B6 needs to stop guessing with.
run E73 OK "5 of 5 entry points were CALLED (4 forwarded, 1 absent)" \
    fwd env CROSS_LIBC_DLOPEN_DEBUG=1 ./tramp2

echo
echo "-- O. the shim asks the HOST where its libraries are ------------"
#
# The shim resolves exactly one soname, because ld.so cannot: that name is
# taken by the shim itself. WHERE it looks used to be a hardcoded list of
# conventional directories, and that list was a guess about somebody else's
# packaging. It drifted: Ubuntu's alternatives layout puts classic libGL.so.1
# in <triplet>/mesa and classic libEGL.so.1 in <triplet>/mesa-egl, the list had
# the first and not the second, and EGL therefore failed on every pre-glvnd
# Ubuntu while GL worked. Reported from outside, by @Samueru-sama.
#
# The repair is to stop guessing: /etc/ld.so.conf is where the host writes its
# own answer down, in plain text, and src/ld-conf.h is now the ONE walk of it
# that both gl-fwd.c and runtime-select.c use.
#
# Measured on a directory no list could contain, so a pass cannot come from the
# hardcoded entries. The control is the same run with the conf file removed,
# using the mechanism's own presence, not an env switch invented to disable it.
mkdir -p /opt/cross-libc-unguessable-42 /etc/ld.so.conf.d
cp libtgt.so /opt/cross-libc-unguessable-42/libtgt.so
# E103's decoy: the same library with EI_CLASS flipped, so it is an ELF of the
# other class and ld.so refuses it. A genuine ELF32 cannot be built on every
# runner (as --32 is x86 only), and the ident byte is what decides the class on
# all of them.
mkdir -p /opt/cross-libc-wrongclass-41
cp libtgt.so /opt/cross-libc-wrongclass-41/libtgt.so
printf '\001' | dd of=/opt/cross-libc-wrongclass-41/libtgt.so bs=1 seek=4 conv=notrunc status=none
[ -f /etc/ld.so.conf ] || printf 'include /etc/ld.so.conf.d/*.conf\n' > /etc/ld.so.conf
confdir() { printf '/opt/cross-libc-unguessable-42\n' > /etc/ld.so.conf.d/zz-cross-libc.conf; }
# The same file with the wrong-class directory named first, which is what a
# host whose own answer orders its 32bit library directory before the 64bit one
# looks like.
confdir_decoy() { printf '/opt/cross-libc-wrongclass-41\n/opt/cross-libc-unguessable-42\n' > /etc/ld.so.conf.d/zz-cross-libc.conf; }
noconf()  { rm -f /etc/ld.so.conf.d/zz-cross-libc.conf; }
# No CROSS_LIBC_DLOPEN_GL_HOST_DIR here: the whole question is whether the shim finds it
# without being told, so the handoff that would tell it is left out.
fwd_noenv() { env LD_PRELOAD="$PWD/tgt-fwd.so" CROSS_LIBC_DLOPEN_DEBUG=1 "$@"; }

# E75: the directory is named ONLY by /etc/ld.so.conf.d, and the shim finds it.
confdir
run E75 OK "target /opt/cross-libc-unguessable-42/libtgt.so" fwd_noenv ./tramp2
# E103: the same run with a directory the host names FIRST holding a
#       wrong-class libtgt.so. The walk used to stop at the first name that
#       existed, dlopen then refused that file, and the shim reported no target
#       even though the next named directory held one that loads. The shim skips
#       a candidate of the other class and keeps walking.
confdir_decoy
run E103 OK "target /opt/cross-libc-unguessable-42/libtgt.so" fwd_noenv ./tramp2
# E75b: the control that must FAIL. Same directory, same library, same
#       binary, with the conf file gone, so nothing names it and the shim comes up
#       empty. Without this, E75 would also pass if the shim had simply
#       guessed the directory, which is the habit being removed.
noconf
run E75b FAIL "no target; all 5 entry points return zero" fwd_noenv ./tramp2

# E105: NixOS publishes the host's GPU userspace under /run/opengl-driver/lib
#       and writes no /etc/ld.so.conf naming it. The shim's fixed host list has
#       to carry that directory, or a NixOS host has no target at all. The conf
#       file is still gone, from E75b's control, so nothing else names it.
if mkdir -p /run/opengl-driver/lib 2>/dev/null &&
   cp libtgt.so /run/opengl-driver/lib/libtgt.so 2>/dev/null; then
    run E105 OK "target /run/opengl-driver/lib/libtgt.so" fwd_noenv ./tramp2
    rm -f /run/opengl-driver/lib/libtgt.so
else
    echo "  E105   SKIPPED - cannot write /run/opengl-driver/lib: not root"
fi

# E75c: a shim with no target must not shadow the providers behind it. The
#       preload wins the lookup, so with tgt-fwd.so preloaded the binary's
#       t_ints binds to the shim whatever else the process carries, and
#       libnext.so is a provider the binary links, which is the position the
#       application's own libraries hold in the real shape of this: gles-fwd
#       and gl-fwd both export the GL 1.x names, the shim without a target
#       returned zero from all of them, and an application's glGetString came
#       back NULL against a GLX context that was real. Measured on contour
#       over an Alpine host without libGLESv2.so.2, and recorded in
#       docs/report/09-the-second-boundary.md 9.20.
cat > libnext.c <<'CEOF'
#include <stdarg.h>
/* The same four names libtgt.so exports, each returning one more, so a pass
   here cannot come from libtgt.so: it is not reachable in this state anyway,
   but a magic that differs is what says the call went where it claims. */
__attribute__((visibility("default")))
long t_ints(long a, long b, long c, long d, long e, long f, long g, long h) {
    return a + b*2 + c*3 + d*4 + e*5 + f*6 + g*7 + h*8 + 1;
}
__attribute__((visibility("default")))
double t_floats(double a, double b, double c, double d,
                double e, double f, double g, double h, double i) {
    return a + b*2 + c*3 + d*4 + e*5 + f*6 + g*7 + h*8 + i*9 + 1;
}
__attribute__((visibility("default")))
long t_varargs(const char *fmt, ...) {
    va_list ap; long sum = 1; va_start(ap, fmt);
    for (const char *p = fmt; *p; p++)
        sum += (*p == 'd') ? (long)va_arg(ap, double) : va_arg(ap, long);
    va_end(ap); return sum;
}
struct big { long v[6]; };
__attribute__((visibility("default")))
struct big t_struct(struct big in) {
    for (int i = 0; i < 6; i++) in.v[i] = in.v[i] * 2 + 1;
    return in;
}
CEOF
cat > nextprov.c <<'CEOF'
/* Links libnext.so and calls t_ints, which the shim also exports. With the
   shim preloaded the binding lands on the shim, preload beats DT_NEEDED, so
   the only way this prints 205 is the shim handing the call to what sits
   behind it. t_absent exists only in the shim and is asked for by dlsym, so
   the same binary runs with and without the preload. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
extern long t_ints(long, long, long, long, long, long, long, long);
int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    long i = t_ints(1,2,3,4,5,6,7,8);
    const char *absent_state = "not loaded";
    long a = 0;
    long (*t_absent)(long, long) =
        (long (*)(long, long))dlsym(RTLD_DEFAULT, "t_absent");
    if (t_absent) {
        absent_state = "shim provided";
        a = t_absent(7, 9);
    }
    int ok = (i == 205) && (!t_absent || a == 0);
    printf("%s: next-provider ints=%ld absent=%s returned=%ld\n",
           ok ? "OK" : "FAILED", i, absent_state, a);
    return ok ? 0 : 1;
}
CEOF
gcc -shared -fPIC -O2 libnext.c -o libnext.so
gcc -O2 $CET nextprov.c -o nextprov -ldl -L"$PWD" -lnext -Wl,-rpath,"$PWD"

# The preload is ON and the shim has no target: the same state as E75b.
run E75c OK "OK: next-provider ints=205" \
    env LD_PRELOAD="$PWD/tgt-fwd.so" ./nextprov
# E75d: the control, no preload at all. libnext.so serves the name natively,
#       which is the answer the fallthrough has to reproduce. Without this
#       control E75c could not tell a fix from a second fallback that was
#       already happening.
run E75d OK "OK: next-provider ints=205" ./nextprov
# E75e: and the line the debug log carries, so the spelling a reader greps for
#       is pinned the way E75b pins the other no-target outcome. Four of the
#       five names sit behind the shim in libnext.so, and the fifth, t_absent,
#       has no provider anywhere, so its slot keeps the absent stub.
run E75e OK "no target; 4 of 5 entry points fall through to the next provider in scope" \
    fwd_noenv ./nextprov
# E75f: the same fallthrough in EAGER mode. The constructor runs the pass
#       before main(), which is where dlsym(RTLD_NEXT) has to work too: the
#       whole scope is relocated and mapped by then, and if the eager copy of
#       the table skipped the fallthrough the probe would get 205 from
#       nowhere. Measured, not by construction: without this case the eager
#       half of the repair is an inference.
run E75f OK "OK: next-provider ints=205" \
    env LD_PRELOAD="$PWD/tgt-fwd.so" CROSS_LIBC_DLOPEN_GL_EAGER=1 ./nextprov
# Left REMOVED, not restored: section P runs after this one and its aarch64
# shim would otherwise find the x86-64 libtgt.so through this very conf file.
rm -rf /opt/cross-libc-unguessable-42 /opt/cross-libc-wrongclass-41

echo
echo "-- P. the aarch64 trampolines, RUN -----------------------------"
#
# "It assembles" is a weaker claim than "it works", and until now the aarch64
# half of src/gl-fwd.c had only the weaker one: make gl-fwd-asm-check produced
# correct instructions and correct relocations and executed none of them.
#
# This machine is x86_64 and there is no aarch64 silicon to borrow, but there
# does not have to be. qemu-user runs an aarch64 binary on an x86_64 kernel in
# userspace, and everything under test here IS userspace: the trampoline, the
# register-saving resolver, ld.so's binding of a DT_NEEDED to a preloaded
# object with the same SONAME, and dlopen.
#
# qemu-aarch64-static is invoked BY NAME rather than through binfmt_misc. A
# binfmt handler is a kernel registration that outlives the container and
# changes how the machine treats every aarch64 file afterwards; naming the
# emulator changes nothing outside this process. It also needs no --privileged.
#
# ⚠ Do NOT reach for `podman run --platform linux/arm64` instead. Pulling a tag
# for another platform REPLACES the cached image for that tag, so the next run
# of the suite gets `exec container process: Exec format error` from an image
# it has used a hundred times. That cost a run here.
# ⭐ WHEN THE HOST IS THE TARGET, DO NOT EMULATE IT. Everything above was
# written on an x86_64 machine, where qemu-user is the only way to run these
# instructions at all. CI now also runs this stage on ubuntu-24.04-arm, and
# there the emulator is not a bridge, it is a layer between the trampoline and
# the CPU that is the whole reason for running there.
#
# ⛔ Measured: on that runner E76 and E76b passed THROUGH qemu-aarch64-static,
# on aarch64 silicon. .github/workflows/gates.yml added that runner saying in
# so many words that qemu "emulates the instructions and not a memory model",
# so the one host where the memory model is real was the one host still not
# using it. docs/report/09-the-second-boundary.md 9.16.
#
# The prediction is identical on both paths. Only the vehicle differs, and the
# vehicle is PRINTED, because a reader looking at one log has no other way to
# tell which of the two produced it.
a64_vehicle=''
if [ "$(uname -m)" = aarch64 ]; then
    A64=gcc
    a64_vehicle="native: the host IS aarch64, no emulator in the path"
    a64run()  { env LD_PRELOAD="$PWD/tgt-fwd.so" \
                    CROSS_LIBC_DLOPEN_GL_HOST_DIR="$PWD" "$@"; }
    a64dbg()  { env LD_PRELOAD="$PWD/tgt-fwd.so" \
                    CROSS_LIBC_DLOPEN_GL_HOST_DIR="$PWD" \
                    CROSS_LIBC_DLOPEN_DEBUG=1 "$@"; }
elif command -v qemu-aarch64-static >/dev/null 2>&1 &&
     command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    A64=aarch64-linux-gnu-gcc
    a64_vehicle="qemu-user on $(uname -m): userspace emulation, not a memory model"
    a64run()  { qemu-aarch64-static -L /usr/aarch64-linux-gnu \
                    -E LD_PRELOAD="$PWD/tgt-fwd.so" \
                    -E CROSS_LIBC_DLOPEN_GL_HOST_DIR="$PWD" "$@"; }
    a64dbg()  { qemu-aarch64-static -L /usr/aarch64-linux-gnu \
                    -E LD_PRELOAD="$PWD/tgt-fwd.so" \
                    -E CROSS_LIBC_DLOPEN_GL_HOST_DIR="$PWD" \
                    -E CROSS_LIBC_DLOPEN_DEBUG=1 "$@"; }
else
    A64=''
fi

if [ -z "$A64" ]; then
    skip E76 "no qemu-aarch64-static or aarch64-linux-gnu-gcc: apt-get install qemu-user-static gcc-aarch64-linux-gnu libc6-dev-arm64-cross"
    skip E76b "as E76"
else
    echo "   vehicle: $a64_vehicle"
    # Absolute, both ways: `cd a64 && ...` followed by `cd ..` walks out of
    # /work entirely if the copy failed, and everything after it then runs
    # somewhere unexpected.
    mkdir -p /work/a64
    cp gl-fwd.c ld-conf.h cld-env.h tgt.c tgt-fwd.h tramp2.c /work/a64/
    cd /work/a64
    $A64 -shared -fPIC -O2 tgt.c -o libtgt.so -Wl,-soname,libtgt.so 2>"$BERR" || bfail "libtgt.so (aarch64)"
    $A64 -shared -fPIC -O2 -Wall -Wextra -Wno-format-truncation \
         -DGLFWD_TABLE='"tgt-fwd.h"' -DGLFWD_TAG='"tgt-fwd.so"' \
         -DGLFWD_GETPROC='"t_getproc"' \
         -Wl,-soname,libtgt.so gl-fwd.c -o tgt-fwd.so -ldl 2>"$BERR" || bfail tgt-fwd.so
    $A64 -O2 tramp2.c -o tramp2 ./tgt-fwd.so 2>"$BERR" || bfail "tramp2 (aarch64)"
    # E76: the same four shapes E69 puts through the x86-64 resolver, through
    #      the aarch64 one. x0-x7, x8's indirect-result pointer and q0-q7 all
    #      surviving a bl in the middle of the forward, and the index arriving
    #      in x17 because x16 was already the branch register.
    run E76 OK "OK: first-call ints=204" a64run ./tramp2
    # E76b: and the absent path, which is the arch-specific `mov x0,#0 / movi
    #       d0,#0` rather than x86-64's `xor/pxor`.
    run E76b OK "ABSENT entry point called: t_absent" a64dbg ./tramp2
    cd ..
fi

echo
echo "-- Q. libva's driver search: LIBVA_DRIVERS_PATH is ours to assemble"
#
# libva never dlopens its driver by soname. va_openDriver() walks a search
# list and dlopens the ABSOLUTE path it constructs from each entry,
# <dir>/<name>_drv_video.so. The list is LIBVA_DRIVERS_PATH, or the
# VA_DRIVERS_PATH compiled into whichever libva is running. That compiled
# default names the layout of the distro that BUILT it, so a bundled libva
# carries its build host's answer into a process on a different one. No
# library path can correct that, because no soname lookup ever happens.
#
# The feature under test: when libva.so.2 is in the process, the preload
# appends each existing host <libdir>/dri-nonfree, <libdir>/dri-freeworld
# and <libdir>/dri directory to LIBVA_DRIVERS_PATH, in that order and
# behind anything already set, and touches nothing in a process that never
# loads libva. The bundle's own lib/dri is never added: a bundle that
# ships VA drivers manages this variable itself, and those entries already
# sit ahead of anything appended here.
#
# The fake libva below implements va_openDriver's CONTRACT: getenv,
# colon-split, constructed absolute path, RTLD_NOW|RTLD_GLOBAL|RTLD_NODELETE,
# dlsym __vaDriverInit_1_0. The fake drivers answer with the directory
# they were built for, so the verdict line names WHICH directory won rather
# than merely that a directory did. The answer round-trips through the
# driver's own function, so a pass is not "a string appeared".
mkdir -p /work/va/host/lib/dri /work/va/userdri /work/va/bundle/lib/dri
cat > va_drv.c <<'CEOF'
#include <stddef.h>
static const char *const va_vendor = VA_VENDOR;
int __vaDriverInit_1_0(void *ctx) { (void)ctx; return 0; }
const char *va_driver_vendor(void) { return va_vendor; }
CEOF
gcc -shared -fPIC -O2 -DVA_VENDOR='"HOST"'   va_drv.c -o /work/va/host/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-HOST
gcc -shared -fPIC -O2 -DVA_VENDOR='"USER"'   va_drv.c -o /work/va/userdri/vastub_drv_video.so 2>"$BERR" || bfail vastub-USER
gcc -shared -fPIC -O2 -DVA_VENDOR='"BUNDLE"' va_drv.c -o /work/va/bundle/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-BUNDLE

cat > va_libva.c <<'CEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
static void *drv;
int vaInitialize(void) {
    const char *search = secure_getenv("LIBVA_DRIVERS_PATH");
    if (!search || !*search) return 1;
    char *copy = strdup(search);
    if (!copy) return 1;
    int rc = 1;
    for (char *dir = strtok(copy, ":"); dir; dir = strtok(NULL, ":")) {
        char path[4096];
        snprintf(path, sizeof path, "%s/%s%s", dir, "vastub", "_drv_video.so");
        void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL | RTLD_NODELETE);
        if (!h) continue;   /* silent on files that are not there, as libva is */
        int (*init)(void *) = (int (*)(void *))dlsym(h, "__vaDriverInit_1_0");
        if (init && init(NULL) == 0) { drv = h; rc = 0; break; }
        dlclose(h);
    }
    free(copy);
    return rc;
}
const char *va_stub_vendor(void) {
    if (!drv) return "(no driver)";
    const char *(*f)(void) = (const char *(*)(void))dlsym(drv, "va_driver_vendor");
    return f ? f() : "(no vendor)";
}
CEOF
gcc -shared -fPIC -O2 va_libva.c -o /work/va/libva.so.2 \
    -Wl,-soname,libva.so.2 -ldl 2>"$BERR" || bfail libva.so.2

# Consumer A links libva at startup, the shape of every ffmpeg/mpv/browser
cat > va_consumer.c <<'CEOF'
#include <stdio.h>
#include <stdlib.h>
extern int vaInitialize(void);
extern const char *va_stub_vendor(void);
int main(void) {
    const char *e = getenv("LIBVA_DRIVERS_PATH");
    if (vaInitialize() != 0) { printf("NO-DRIVER env=[%s]\n", e ? e : "(unset)"); return 1; }
    printf("DRIVER=%s env=[%s]\n", va_stub_vendor(), e ? e : "(unset)");
    return 0;
}
CEOF
gcc -O2 va_consumer.c -o va_consumer \
    -L/work/va -l:libva.so.2 -Wl,-rpath,/work/va 2>"$BERR" || bfail va_consumer

# Consumer B never loads libva: the guard's other arm
cat > va_nolib.c <<'CEOF'
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    const char *e = getenv("LIBVA_DRIVERS_PATH");
    printf("env=[%s]\n", e ? e : "(unset)");
    return 0;
}
CEOF
gcc -O2 va_nolib.c -o va_nolib 2>"$BERR" || bfail va_nolib

# Consumer C dlopens a PLUGIN that NEEDs libva, the shape of gstreamer
# loading libgstva.so: libva rides in as a dependency of the dlopened
# object, after main. Direct references keep the NEEDED alive against
# --as-needed. (dlopen("libva.so.2") directly from the consumer does NOT
# work here, and the reason is its own finding: an interposed dlopen's
# caller is the preload, so the consumer's own RUNPATH is not searched.
# A bundle-shaped process reaches libva through LD_LIBRARY_PATH or through
# a dlopened object's dependency, which is the shape below.)
cat > va_late.c <<'CEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    void *h = dlopen("/work/va/va_plugin.so", RTLD_NOW);
    if (!h) { printf("NO-PLUGIN %s\n", dlerror()); return 1; }
    int (*init)(void) = (int (*)(void))dlsym(h, "plugin_va_init");
    const char *(*vend)(void) = (const char *(*)(void))dlsym(h, "plugin_va_vendor");
    const char *e = getenv("LIBVA_DRIVERS_PATH");
    if (!e || !*e) { printf("NO-DRIVER env=[(unset)]\n"); return 1; }
    if (init() != 0) { printf("NO-DRIVER env=[%s]\n", e); return 1; }
    printf("DRIVER=%s env=[%s]\n", vend(), e);
    return 0;
}
CEOF
cat > va_plugin.c <<'CEOF'
extern int vaInitialize(void);
extern const char *va_stub_vendor(void);
int plugin_va_init(void) { return vaInitialize(); }
const char *plugin_va_vendor(void) { return va_stub_vendor(); }
CEOF
gcc -shared -fPIC -O2 va_plugin.c -o /work/va/va_plugin.so \
    -L/work/va -l:libva.so.2 -Wl,-rpath,/work/va 2>"$BERR" || bfail va_plugin
gcc -O2 va_late.c -o va_late -ldl 2>"$BERR" || bfail va_late

# E95: libva linked at startup. /work/va/host/lib stands in for the host's
#      libdir on the process's search list; the conventional directories
#      cannot know /work, so only the assembled list can answer.
run E95 OK "DRIVER=HOST env=[/work/va/host/lib/dri" \
    env LD_LIBRARY_PATH=/work/va/host/lib \
        LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer

# E96: the control, and the case that fails without the feature. Feature
#      off means the variable stays unset, the fake libva walks nothing,
#      and the driver is never found.
run E96 FAIL "NO-DRIVER env=[(unset)]" \
    env CROSS_LIBC_DLOPEN=0 LD_LIBRARY_PATH=/work/va/host/lib \
        LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer

# E97: the late load. gstreamer dlopens its va plugin, which pulls libva in
#      after main; the check that assembles the list runs after that very
#      dlopen returns, which is still before vaInitialize can read it.
run E97 OK "DRIVER=HOST env=[/work/va/host/lib/dri" \
    env LD_LIBRARY_PATH=/work/va/host/lib \
        LD_PRELOAD=/work/cross-libc-dlopen.so ./va_late

# E98: a value already set keeps its place. The user's directory is tried
#      first and answers USER; the host directory is APPENDED behind it,
#      the same place the conventions put every appended path entry.
run E98 OK "DRIVER=USER env=[/work/va/userdri:/work/va/host/lib/dri" \
    env LIBVA_DRIVERS_PATH=/work/va/userdri LD_LIBRARY_PATH=/work/va/host/lib \
        LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer

# E99: the bundle's own dri directory never enters the list. An absence,
#      and `run` can only assert presence, so the absence is turned into a
#      word, the way E85 does.
run E99 OK "bundle-dri-absent" sh -c \
    'out=$(env CROSS_LIBC_DLOPEN_ROOT=/work/va/bundle \
                LD_LIBRARY_PATH=/work/va/host/lib \
                LD_PRELOAD=/work/cross-libc-dlopen.so \
                ./va_consumer 2>&1)
     case "$out" in
         */work/va/bundle/*) echo "bundle-dri-PRESENT: $out" ;;
         *"DRIVER=HOST"*)    echo "bundle-dri-absent" ;;
         *)                  echo "no-driver: $out" ;;
     esac'

# E100: no libva in the process, so the variable is not ours to write.
#       Consumer B links nothing of the kind and the feature is ON.
run E100 OK "env=[(unset)]" \
    env LD_PRELOAD=/work/cross-libc-dlopen.so ./va_nolib

# E106: NixOS publishes the host's VA drivers under /run/opengl-driver/lib/dri,
#       which is neither FHS nor named by /etc/ld.so.conf, so only a list that
#       carries it can answer. LD_LIBRARY_PATH is cleared, because a directory
#       on the process's own search list is not what this case is about.
if mkdir -p /run/opengl-driver/lib/dri 2>/dev/null; then
    gcc -shared -fPIC -O2 -DVA_VENDOR='"NIX"' va_drv.c \
        -o /run/opengl-driver/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-NIX
    run E106 OK "DRIVER=NIX env=[/run/opengl-driver/lib/dri" \
        env -u LD_LIBRARY_PATH LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer
else
    echo "  E106   SKIPPED - cannot create /run/opengl-driver/lib/dri: not root"
fi

# E107: Fedora's RPM Fusion packages install their VA drivers in sibling
#       directories beside <libdir>/dri, and Fedora's libva searches them
#       first. With all three present, dri-nonfree wins and the assembled
#       list carries nonfree, freeworld, then dri in that order. A symlink
#       alias on LD_LIBRARY_PATH must not add a second copy of any entry.
mkdir -p /work/va/fedora/lib/dri-nonfree /work/va/fedora/lib/dri-freeworld \
    /work/va/fedora/lib/dri /work/va/fedora-alias
ln -s /work/va/fedora/lib /work/va/fedora-alias/lib
gcc -shared -fPIC -O2 -DVA_VENDOR='"NONFREE"' va_drv.c \
    -o /work/va/fedora/lib/dri-nonfree/vastub_drv_video.so 2>"$BERR" || bfail vastub-NONFREE
gcc -shared -fPIC -O2 -DVA_VENDOR='"FREEWORLD"' va_drv.c \
    -o /work/va/fedora/lib/dri-freeworld/vastub_drv_video.so 2>"$BERR" || bfail vastub-FREEWORLD
gcc -shared -fPIC -O2 -DVA_VENDOR='"BASE"' va_drv.c \
    -o /work/va/fedora/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-BASE
run E107 OK "nonfree-first order ok" sh -c '
    out=$(env LD_LIBRARY_PATH=/work/va/fedora/lib:/work/va/fedora-alias/lib \
              LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer 2>&1)
    case "$out" in
        *fedora-alias*) echo "alias-duplicated: $out" ;;
        "DRIVER=NONFREE env=[/work/va/fedora/lib/dri-nonfree:/work/va/fedora/lib/dri-freeworld:/work/va/fedora/lib/dri]"|\
        "DRIVER=NONFREE env=[/work/va/fedora/lib/dri-nonfree:/work/va/fedora/lib/dri-freeworld:/work/va/fedora/lib/dri:"*)
            echo "nonfree-first order ok" ;;
        *) echo "unexpected: $out" ;;
    esac'

# E108: dri-nonfree absent, dri-freeworld present. The freeworld directory is
#       still probed before dri, so it is the one that answers.
mkdir -p /work/va/fedora-fw/lib/dri-freeworld /work/va/fedora-fw/lib/dri
gcc -shared -fPIC -O2 -DVA_VENDOR='"FREEWORLD"' va_drv.c \
    -o /work/va/fedora-fw/lib/dri-freeworld/vastub_drv_video.so 2>"$BERR" || bfail vastub-FREEWORLD2
gcc -shared -fPIC -O2 -DVA_VENDOR='"BASE"' va_drv.c \
    -o /work/va/fedora-fw/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-BASE2
run E108 OK "freeworld-first order ok" sh -c '
    out=$(env LD_LIBRARY_PATH=/work/va/fedora-fw/lib \
              LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer 2>&1)
    case "$out" in
        *dri-nonfree*) echo "unexpected sibling: $out" ;;
        "DRIVER=FREEWORLD env=[/work/va/fedora-fw/lib/dri-freeworld:/work/va/fedora-fw/lib/dri]"|\
        "DRIVER=FREEWORLD env=[/work/va/fedora-fw/lib/dri-freeworld:/work/va/fedora-fw/lib/dri:"*)
            echo "freeworld-first order ok" ;;
        *) echo "unexpected: $out" ;;
    esac'

# E109: neither RPM Fusion directory exists. The base dri directory is still
#       found, and no missing sibling directory is appended ahead of it.
mkdir -p /work/va/fedora-base/lib/dri
gcc -shared -fPIC -O2 -DVA_VENDOR='"BASE"' va_drv.c \
    -o /work/va/fedora-base/lib/dri/vastub_drv_video.so 2>"$BERR" || bfail vastub-BASE3
run E109 OK "base-only order ok" sh -c '
    out=$(env LD_LIBRARY_PATH=/work/va/fedora-base/lib \
              LD_PRELOAD=/work/cross-libc-dlopen.so ./va_consumer 2>&1)
    case "$out" in
        *dri-nonfree*|*dri-freeworld*) echo "unexpected sibling: $out" ;;
        "DRIVER=BASE env=[/work/va/fedora-base/lib/dri]"|\
        "DRIVER=BASE env=[/work/va/fedora-base/lib/dri:"*)
            echo "base-only order ok" ;;
        *) echo "unexpected: $out" ;;
    esac'

# ------------------------------------------------ R. glvnd's host core ----
#
# T4.2 says bundled libraries beat host libraries, and it is right for
# versioned runtimes such as libstdc++ and libgcc_s. It is wrong for glvnd's
# core: every dispatcher (libGL.so.1, libEGL.so.1, libGLESv2.so.2,
# libGLX.so.0) has the slot layout of libGLdispatch.so.0 baked into its
# generated entry stubs, and that layout is not part of the SONAME. A host
# dispatcher paired with the bundle's core jumps through the wrong slot.
# Measured with host glvnd 1.7.0 and bundled glvnd 1.7.1: glGetIntegerv jumped
# through slot 0x1f38 while the bundled dispatch table numbered it 0x1f60,
# GL_UNIFORM_BUFFER_OFFSET_ALIGNMENT stayed unwritten, and GTK4 divided by it.
# docs/report/09-the-second-boundary.md 9.24 has the measurement.
#
# The stand-ins here state the same predicate without a GPU: two
# libGLdispatch.so.0 copies export cld_core_impl() with different answers,
# and a dispatcher calls through its DT_NEEDED edge. The bundle ships a copy
# and a host copy exists in the places the host lookup must try.
G=/work/cld-glvnd
B="$G/bundle"
mkdir -p "$B/lib" "$G/host" "$G/host-lp" "$G/host-lp-core" \
         "$G/host-conf" "$G/host-conf-core" "$G/host-usr" "$G/host-other" \
         "$G/host-run/bin" "$G/host-run/core" "$G/host-near" "$G/host-none" \
         "$G/host-sib" "$G/host-rpath/bin" "$G/host-rpath/core" "$G/host-ver" \
         "$G/host-failcore" \
         "$G/glfwd-host" "$G/glfwd-host-bad" "$G/glfwd-host-novendor" \
         "$G/glfwd-host-fail" \
         "$G/glfwd-bundle/lib" "$G/glfwd-bundle-self/lib" "$G/wrong"
cat > glvnd_probe.c <<'CEOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
    if (argc < 2) return 2;
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h) { printf("FAILED: %s\n", dlerror()); return 1; }
    const char *(*core)(void) = (const char *(*)(void))dlsym(h, "disp_core");
    const char *(*other)(void) = (const char *(*)(void))dlsym(h, "disp_other");
    if (!core) { printf("FAILED: no disp_core\n"); return 1; }
    printf("OK: core=%s", core());
    if (other) printf(" other=%s", other());
    printf("\n");
    return 0;
}
CEOF
gcc -O2 glvnd_probe.c -o glvnd_probe -ldl 2>"$BERR" || bfail glvnd_probe
cat > core_host.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return "HOST"; }
CEOF
cat > core_bundle.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return "BUNDLE"; }
CEOF
cat > disp_core.c <<'CEOF'
extern const char *cld_core_impl(void);
__attribute__((visibility("default")))
const char *disp_core(void) { return cld_core_impl(); }
CEOF
cat > other_host.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_other_impl(void) { return "HOST"; }
CEOF
cat > other_bundle.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_other_impl(void) { return "BUNDLE"; }
CEOF
cat > disp_other.c <<'CEOF'
extern const char *cld_core_impl(void);
extern const char *cld_other_impl(void);
__attribute__((visibility("default")))
const char *disp_core(void) { return cld_core_impl(); }
__attribute__((visibility("default")))
const char *disp_other(void) { return cld_other_impl(); }
CEOF
gcc -shared -fPIC -O2 core_host.c -o "$G/host/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-host
gcc -shared -fPIC -O2 core_bundle.c -o "$B/lib/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-bundle
cp "$G/host/libGLdispatch.so.0" "$G/host-lp-core/libGLdispatch.so.0"
cp "$G/host/libGLdispatch.so.0" "$G/host-conf-core/libGLdispatch.so.0"
cp "$G/host/libGLdispatch.so.0" "$G/host-other/libGLdispatch.so.0"
gcc -shared -fPIC -O2 disp_core.c -o "$G/host/libclddisp.so" \
    -L"$G/host" -l:libGLdispatch.so.0 -Wl,-rpath,'$ORIGIN' \
    -Wl,-soname,libclddisp.so 2>"$BERR" || bfail libclddisp
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-lp/libclddisp-lp.so" \
    -L"$G/host-lp-core" -l:libGLdispatch.so.0 \
    -Wl,-soname,libclddisp-lp.so 2>"$BERR" || bfail libclddisp-lp
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-conf/libclddisp-conf.so" \
    -L"$G/host-conf-core" -l:libGLdispatch.so.0 \
    -Wl,-soname,libclddisp-conf.so 2>"$BERR" || bfail libclddisp-conf
gcc -shared -fPIC -O2 other_host.c -o "$G/host-other/libcld-other.so.1" \
    -Wl,-soname,libcld-other.so.1 2>"$BERR" || bfail libcld-other-host
gcc -shared -fPIC -O2 other_bundle.c -o "$B/lib/libcld-other.so.1" \
    -Wl,-soname,libcld-other.so.1 2>"$BERR" || bfail libcld-other-bundle
gcc -shared -fPIC -O2 disp_other.c -o "$G/host-other/libclddisp-other.so" \
    -L"$G/host-other" -l:libGLdispatch.so.0 -l:libcld-other.so.1 \
    -Wl,-rpath,'$ORIGIN' -Wl,-soname,libclddisp-other.so \
    2>"$BERR" || bfail libclddisp-other
gcc -shared -fPIC -O2 disp_core.c -o "$B/lib/libcldbdisp.so" \
    -L"$B/lib" -l:libGLdispatch.so.0 -Wl,-soname,libcldbdisp.so \
    2>"$BERR" || bfail libcldbdisp
# A candidate of the other ELF class that the loader skips, so the walk must
# continue past it rather than hand this fake to cld_load().
python3 -c 'import sys; sys.stdout.buffer.write(b"\x7fELF\x01\x01\x01" + b"\0"*57)' \
    > "$G/wrong/libGLdispatch.so.0"
# RUNPATH and precedence fixtures: each names the host core through one
# different loader mechanism and returns its own label.
cat > core_runpath.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return "RUNPATH"; }
CEOF
cat > core_near.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return "NEAR"; }
CEOF
cat > core_rpath.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return "RPATH"; }
CEOF
gcc -shared -fPIC -O2 core_runpath.c -o "$G/host-run/core/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-runpath
gcc -shared -fPIC -O2 core_near.c -o "$G/host-near/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-near
cp "$G/host-near/libGLdispatch.so.0" "$G/host-sib/libGLdispatch.so.0"
gcc -shared -fPIC -O2 core_rpath.c -o "$G/host-rpath/core/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-rpath
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-run/bin/libclddisp-run.so" \
    -L"$G/host-run/core" -l:libGLdispatch.so.0 \
    -Wl,-rpath,'$ORIGIN/../core' -Wl,-soname,libclddisp-run.so \
    2>"$BERR" || bfail libclddisp-run
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-near/libclddisp-near.so" \
    -L"$G/host-near" -l:libGLdispatch.so.0 \
    -Wl,-rpath,'$ORIGIN' -Wl,-soname,libclddisp-near.so \
    2>"$BERR" || bfail libclddisp-near
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-sib/libclddisp-sib.so" \
    -L"$G/host-sib" -l:libGLdispatch.so.0 \
    -Wl,-soname,libclddisp-sib.so 2>"$BERR" || bfail libclddisp-sib
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-rpath/bin/libclddisp-rpath.so" \
    -L"$G/host-rpath/core" -l:libGLdispatch.so.0 -Wl,--disable-new-dtags \
    -Wl,-rpath,'${ORIGIN}/../core' -Wl,-soname,libclddisp-rpath.so \
    2>"$BERR" || bfail libclddisp-rpath
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-none/libclddisp-none.so" \
    -L"$G/host-lp-core" -l:libGLdispatch.so.0 \
    -Wl,-soname,libclddisp-none.so 2>"$BERR" || bfail libclddisp-none
# A host core that itself needs a version its provider no longer carries has
# to go through cld_load()'s rewrite, not merely be opened by path.
printf 'V1 { global: cld_ver_impl; local: *; };\n' > ver1.map
printf 'V2 { global: cld_ver_impl; local: *; };\n' > ver2.map
cat > corever_v1.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_ver_impl(void) { return "HOSTVER"; }
CEOF
cat > corever_v2.c <<'CEOF'
__attribute__((visibility("default")))
const char *cld_ver_impl(void) { return "UNUSED"; }
CEOF
cat > core_host_ver.c <<'CEOF'
extern const char *cld_ver_impl(void);
__attribute__((visibility("default")))
const char *cld_core_impl(void) { return cld_ver_impl(); }
CEOF
gcc -shared -fPIC -O2 -Wl,--version-script=ver2.map \
    -Wl,-soname,libcld-corever.so.1 corever_v2.c \
    -o "$G/host-ver/libcld-corever.so.1" 2>"$BERR" || bfail corever-v2
gcc -shared -fPIC -O2 core_host_ver.c \
    -o "$G/host-ver/libGLdispatch.so.0" \
    -L"$G/host-ver" -l:libcld-corever.so.1 -Wl,-rpath,'$ORIGIN' \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-host-ver
gcc -shared -fPIC -O2 -Wl,--version-script=ver1.map \
    -Wl,-soname,libcld-corever.so.1 corever_v1.c \
    -o "$G/host-ver/libcld-corever.so.1" 2>"$BERR" || bfail corever-v1
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-ver/libclddisp-ver.so" \
    -L"$G/host-ver" -l:libGLdispatch.so.0 -Wl,-rpath,'$ORIGIN' \
    -Wl,-soname,libclddisp-ver.so 2>"$BERR" || bfail libclddisp-ver
# A named host core that itself fails to load, and a host gl-fwd target that
# fails only after its host core has mapped.
cat > core_bad.c <<'CEOF'
extern void cld_core_missing(void);
__attribute__((visibility("default")))
const char *cld_core_impl(void) { cld_core_missing(); return "BAD"; }
CEOF
gcc -shared -fPIC -O2 core_bad.c -o "$G/host-failcore/libGLdispatch.so.0" \
    -Wl,-soname,libGLdispatch.so.0 2>"$BERR" || bfail libGLdispatch-bad
gcc -shared -fPIC -O2 disp_core.c -o "$G/host-failcore/libclddisp-bad.so" \
    -L"$G/host-failcore" -l:libGLdispatch.so.0 \
    -Wl,-soname,libclddisp-bad.so 2>"$BERR" || bfail libclddisp-bad
ln -sfn "$B" "$G/bundle-link"
# gl-fwd's target selection stand-ins: a good host target, a bad bundled
# target, and a marker file that says a vendor library exists.
cp libtgt.so "$G/glfwd-host/libtgt.so"
: > "$G/glfwd-host/libGLX_fake.so.0"
cp libtgt.so "$G/glfwd-host-novendor/libtgt.so"
cat > tgt_fail.c <<'CEOF'
extern const char *cld_core_impl(void);
extern int cld_tgt_missing_data;
__attribute__((visibility("default")))
long t_ints(long a, long b, long c, long d, long e, long f, long g, long h) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; (void)h;
    return cld_core_impl()[0] + cld_tgt_missing_data;
}
CEOF
gcc -shared -fPIC -O2 tgt_fail.c -o "$G/glfwd-host-fail/libtgt.so" \
    -L"$G/host" -l:libGLdispatch.so.0 -Wl,-soname,libtgt.so \
    2>"$BERR" || bfail glfwd-fail-target
cp "$G/host/libGLdispatch.so.0" "$G/glfwd-host-fail/libGLdispatch.so.0"
: > "$G/glfwd-host-fail/libGLX_fake.so.0"
cat > tgt_bad.c <<'CEOF'
__attribute__((visibility("default")))
long t_ints(long a, long b, long c, long d, long e, long f, long g, long h) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; (void)h;
    return 0;
}
CEOF
gcc -shared -fPIC -O2 tgt_bad.c -o "$G/glfwd-bundle/lib/libtgt.so" \
    -Wl,-soname,libtgt.so 2>"$BERR" || bfail glfwd-bad-target
cp "$G/glfwd-bundle/lib/libtgt.so" "$G/glfwd-host-bad/libtgt.so"
: > "$G/glfwd-host-bad/libGLX_fake.so.0"
cp libtgt.so "$G/glfwd-bundle-self/lib/libtgt.so"
: > "$G/glfwd-bundle-self/lib/libGLX_fake.so.0"

# E117a: the feature-off control. No rewriting and no bundled preference; the
#        loader finds the host core through the dispatcher's own RUNPATH.
run E117a OK "OK: core=HOST" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN=0 CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host/libclddisp.so"
# E117: the host dispatcher with the feature on must load the HOST
#       libGLdispatch, not the bundle's copy T4.2 would select.
run E117 OK "OK: core=HOST" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host/libclddisp.so"
# E117b: the other direction. A dispatcher inside the bundle still gets the
#        bundle's core; the exemption is for host dispatchers only.
run E117b OK "OK: core=BUNDLE" \
    env LD_LIBRARY_PATH="$B/lib" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$B/lib/libcldbdisp.so"
# E117c: the host copy is named only by the process's own library path.
run E117c OK "OK: core=HOST" \
    env LD_LIBRARY_PATH="$G/host-lp-core" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-lp/libclddisp-lp.so"
# E117d: the same path puts the bundle's copy FIRST and a wrong-class decoy
#        in between. Both must be skipped, not stop the walk, and the host
#        copy behind them must answer.
run E117d OK "OK: core=HOST" \
    env LD_LIBRARY_PATH="$B/lib:$G/wrong:$G/host-lp-core" \
        CROSS_LIBC_DLOPEN_ROOT="$B" LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-lp/libclddisp-lp.so"
# E117e: the host copy is named only by /etc/ld.so.conf.
printf '%s\n' "$G/host-conf-core" > /etc/ld.so.conf.d/zz-cld-glvnd.conf
run E117e OK "OK: core=HOST" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-conf/libclddisp-conf.so"
rm -f /etc/ld.so.conf.d/zz-cld-glvnd.conf
# E117f: the host copy is named only by the conventional directory list.
#        On the bullseye floor /etc/ld.so.conf does not name /usr/lib, so the
#        conventional list is the branch that answers.
if [ ! -e /usr/lib/libGLdispatch.so.0 ]; then
    cp "$G/host/libGLdispatch.so.0" /usr/lib/libGLdispatch.so.0
    gcc -shared -fPIC -O2 disp_core.c -o "$G/host-usr/libclddisp-usr.so" \
        -L/usr/lib -l:libGLdispatch.so.0 -Wl,-soname,libclddisp-usr.so \
        2>"$BERR" || bfail libclddisp-usr
    run E117f OK "OK: core=HOST" \
        env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
            LD_PRELOAD=/work/cross-libc-dlopen.so \
            ./glvnd_probe "$G/host-usr/libclddisp-usr.so"
    rm -f /usr/lib/libGLdispatch.so.0
else
    echo "  E117f  SKIPPED - /usr/lib/libGLdispatch.so.0 already exists"
fi
# E117g: the exemption is narrow. T4.2 still loads the BUNDLE's libcld-other
#        while only the glvnd core comes from the host.
run E117g OK "OK: core=HOST other=BUNDLE" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-other/libclddisp-other.so"
# E117h: the host copy is named only by the requiring dispatcher's RUNPATH,
#        including the $ORIGIN token.
run E117h OK "OK: core=RUNPATH" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-run/bin/libclddisp-run.so"
# E117i: LD_LIBRARY_PATH comes before RUNPATH, as it does for the loader.
run E117i OK "OK: core=HOST" \
    env LD_LIBRARY_PATH="$G/host-lp-core" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-run/bin/libclddisp-run.so"
# E117j: LD_LIBRARY_PATH comes before a sibling core beside the dispatcher.
run E117j OK "OK: core=HOST" \
    env LD_LIBRARY_PATH="$G/host-lp-core" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-near/libclddisp-near.so"
# E117k: a symlinked bundle root still owns its canonical files, so the
#        bundled copy is skipped and the host copy behind it answers.
run E117k OK "OK: core=HOST" \
    env LD_LIBRARY_PATH="$G/bundle-link/lib:$G/host-lp-core" \
        CROSS_LIBC_DLOPEN_ROOT="$G/bundle-link" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-lp/libclddisp-lp.so"
# E117l: no host copy is nameable, so the bundled fallback is kept rather
#        than turning the load into a failure.
run E117l OK "OK: core=BUNDLE" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-none/libclddisp-none.so"
# E117m: only a wrong-class candidate is visible, so the loader refuses it
#        and the same bundled fallback answers.
run E117m OK "OK: core=BUNDLE" \
    env LD_LIBRARY_PATH="$G/wrong" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-none/libclddisp-none.so"
# E117n: the host core is found by path and also needs rewriting; the recursive
#        cld_load() strips its version edge before loading it.
run E117n OK "OK: core=HOSTVER" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-ver/libclddisp-ver.so"
# E117o: a dispatcher with no RUNPATH finds the host core beside it.
run E117o OK "OK: core=NEAR" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-sib/libclddisp-sib.so"
# E117p: DT_RPATH (not RUNPATH) is searched before LD_LIBRARY_PATH, and
#        ${ORIGIN} expands in it.
run E117p OK "OK: core=RPATH" \
    env LD_LIBRARY_PATH="$G/host-lp-core" CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-rpath/bin/libclddisp-rpath.so"
# E117q: a named host core that fails to load refuses the parent instead of
#        letting the loader substitute the bundle's copy.
run E117q FAIL "FAILED:" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$B" \
        LD_PRELOAD=/work/cross-libc-dlopen.so \
        ./glvnd_probe "$G/host-failcore/libclddisp-bad.so"

# E118: a non-self-contained bundle on a glvnd host chooses the HOST
#       dispatcher, so all three shims share one glvnd stack and core.
run E118 OK "OK: first-call ints=204" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$G/glfwd-bundle" \
        CROSS_LIBC_DLOPEN_GL_HOST_DIR="$G/glfwd-host" \
        LD_PRELOAD="/work/cross-libc-dlopen.so:/work/tgt-fwd.so" ./tramp2
# E118b: a self-contained bundle carries its own vendor library and keeps its
#        BUNDLED dispatcher even when the host has one.
run E118b OK "OK: first-call ints=204" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$G/glfwd-bundle-self" \
        CROSS_LIBC_DLOPEN_GL_HOST_DIR="$G/glfwd-host-bad" \
        LD_PRELOAD="/work/cross-libc-dlopen.so:/work/tgt-fwd.so" ./tramp2
# E118c: a classic host with no vendor library still takes its own host
#        target instead of the bundled dispatcher.
run E118c OK "OK: first-call ints=204" \
    env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT="$G/glfwd-bundle" \
        CROSS_LIBC_DLOPEN_GL_HOST_DIR="$G/glfwd-host-novendor" \
        LD_PRELOAD="/work/cross-libc-dlopen.so:/work/tgt-fwd.so" ./tramp2
# E118d: the host target fails after mapping its host core, so the bundled
#        fallback is refused rather than paired with that host core.
run E118d OK "bundled-fallback-refused" sh -c '
    out=$(env -u LD_LIBRARY_PATH CROSS_LIBC_DLOPEN_ROOT='$G'/glfwd-bundle \
              CROSS_LIBC_DLOPEN_GL_HOST_DIR='$G'/glfwd-host-fail \
              CROSS_LIBC_DLOPEN_DEBUG=1 \
              LD_PRELOAD="/work/cross-libc-dlopen.so:/work/tgt-fwd.so" \
              ./tramp2 2>&1)
    case "$out" in
        *"libGLdispatch.so.0 is already mapped"*)
            echo bundled-fallback-refused ;;
        *) echo "unexpected: $out" ;;
    esac'
rm -rf "$G" glvnd_probe glvnd_probe.c core_host.c core_bundle.c \
       core_runpath.c core_near.c core_rpath.c core_bad.c core_host_ver.c \
       corever_v1.c corever_v2.c ver1.map ver2.map disp_core.c \
       disp_other.c other_host.c other_bundle.c tgt_bad.c tgt_fail.c

echo
echo "================================================================"
echo " predictions matched: $PASS   mismatched: $FAIL"
echo "================================================================"
[ "$FAIL" -eq 0 ]
