## 10. Measured versus assumed

**Measured:** every table and quoted output above, plus `sh scripts/run-evidence.sh`
(103/103 on x86-64; aarch64 was not rerun after E117 through E118f were added and
its last measured total is 88/88), `sh scripts/run-appimage.sh` (45/45 glvnd glibc, 40/40 musl with five
named skips, 26/26 on each pre-glvnd glibc host, 7/7 on the gtk4 stage), `tools/gap.py --fetch`, the eight-distro inventory, the AppImage inventory,
the corpus test, the real mpv and `iHD` VA-API run in section 9.19, and the five-distro `ld.so.cache` survey in
`../ground-truth.md`.

**Assumed or UNVERIFIED:**

- **A real `iHD_drv_video.so` crossing is measured and an
  `i965_drv_video.so` crossing is not.** Section 9.19 carries the mpv run on
  musl Alpine. No measured host here provides the older Intel driver.

- The tests still skipped above: the DRM-native `radv` and `radeonsi` drivers
  (T5.1), the proprietary **graphics** driver (T5.2), and aarch64 hardware
  (T5.3). Each names what would unblock it. Hardware Vulkan through Intel
  `anv` is no longer among them; section 9.19 measures that path.
- **Hardware GL on the CLASSIC-Mesa path has never run here, and the reason is
  structural.** The only GPU route on this machine is Mesa's `d3d12` Gallium
  driver over `/dev/dxg`, which needs Mesa >= 21; every glibc distro at Mesa >=
  21 uses libglvnd, and the classic holdouts are musl distros that do not build
  `d3d12`. Measured: alpine:3.22 ships no `d3d12_dri.so`, and `/usr/lib/wsl/lib`
  ships `libd3d12.so`, `libdxcore.so` and CUDA but no GL, GLX or EGL at all. It
  is reported working on an RX 580 from outside
  (by @Samueru-sama); that
  is not reproduced here and is not adopted as if it were.
- **A GLES application has been measured, and now the GLES-on-classic-host
  REPAIR is too.** This entry used to say the repair had not been measured:
  E83 shows gtk4-demo calling 46 GLES entry points, but that AppImage bundles
  its own vendor library, so `gles-fwd.so` forwarded to the BUNDLED
  dispatcher. The host-drivers shape closed it: on alpine:3.22, which ships
  neither libGLESv2.so.2 nor an EGL vendor library, E91 to E94 measure
  `gles-fwd.so` taking `GLFWD_ALT_SONAME`, choosing the host libEGL.so.1,
  resolving all 358 entry points through `eglGetProcAddress` with none
  absent, and gtk4-demo living past the timeout calling 46 GLES entry points
  instead of dying inside a no-op dispatcher.
- **The aarch64 trampolines RUN, under qemu-user, and have never touched
  aarch64 silicon.** This entry used to say "assembled, never run", which is a
  weaker claim, and `make gl-fwd-qemu-check` plus E76/E76b replaced it: qemu
  executes an aarch64 binary on an x86_64 kernel in userspace, and everything
  under test is userspace: the trampoline, the register-saving resolver,
  ld.so binding a `DT_NEEDED` to a preloaded object with the same SONAME, and
  `dlopen`.

```
t_ints:
    bti  c
    mov  w17, #0x0          # the index, in IP1 because x16 is the branch reg
    adrp x16, glfwd_tab
    ldr  x16, [x16, #272]
    br   x16

E76   OK: first-call ints=204 floats=285.00 varargs=10 struct=[2..12]
      second-call-identical=yes absent-returned=0
E76b  ABSENT entry point called: t_absent
```

  What remains UNVERIFIED is aarch64 **hardware**: qemu-user emulates the
  instructions, not a real memory model, and no Mesa has been driven through
  these trampolines on an ARM machine.
- **The riscv64, ppc64le and loongarch64 trampolines RUN, under
  qemu-user, and have never touched their silicon.** Same standing as the
  aarch64 row above, with one addition the check there does not have: on
  ppc64le (ELFv2) the call enters the trampoline's global entry, which
  rebuilds the TOC from r12. The qemu vehicle passes one argument of every register
  class (integer, long, double, pointer) and verifies each value inside the
  target, calls twice so both the resolver and the patched slot are taken,
  checks a double return, makes the first call of a slot with eight live
  integer arguments, and exercises the absent stub. Measured with the
  Debian bullseye cross sysroots (glibc 2.31) for riscv64 and ppc64le,
  and the trixie sysroot (glibc 2.41) for loongarch64 under qemu 10.0,
  because qemu 7.2 faults on that glibc. The full artefact set also builds
  and passes `scripts/verify-artifacts.sh` per architecture, floor 2.31 for
  two of them and 2.36 for loongarch64, whose oldest possible glibc is
  2.36. What is UNVERIFIED beyond qemu: the hardware, a real host Mesa
  behind the shims, and the evidence suite, which needs demo AppImages that
  upstream does not publish for these three.
- **CORRECTION. The ppc64 trampoline ran, and the artefact could never load
  where it would ship.** The qemu-user result above held for ppc64 and that
  measurement stands. What it did not establish is the ABI of the place the
  artefact goes. Debian's `powerpc64-linux-gnu` toolchain targets ELFv1:
  measured on `debian:bullseye-slim` and on `debian:trixie-slim`,
  `powerpc64-linux-gnu-gcc` defines `_CALL_ELF 1`, the sysroot loader is
  `ld64.so.1`, and `-mabi=elfv2` refuses to link with `ld: ABI version 2 is
  not compatible with ABI version 1 output`. Every ppc64 artefact of v0.2.3
  carries that ABI: `readelf -h ppc64-cross-libc-dlopen.so` reports
  `flags 0x1, abiv1` and `readelf -d` reports `DT_NEEDED ld64.so.1`, against
  `0x2, abiv2` and `ld64.so.2` for the ppc64le asset beside it. The AppImage
  runtimes that would carry it are ELFv2 throughout, loader, libc and
  application binary, so their loader refuses the object and prints
  `ld.so: object 'cross-libc-dlopen.so' from --preload cannot be preloaded
  (cannot open shared object file): ignored` on a path that exists. A process
  is one ABI throughout, so an ELFv2 application cannot `dlopen` an ELFv1
  host driver whatever this project ships, and an ELFv1 one cannot load this
  project. ppc64 is therefore no longer built. ppc64le is ELFv2 and is
  unaffected.
- **The `_glapi_tls_Dispatch` case that motivates `gl-fwd`'s `RTLD_GLOBAL` was
  not reproduced on a shipping Mesa here.** The mechanism is measured (E54,
  E55); the report that a real DRI driver still relies on it is against Mesa
  10.1 and comes from outside this repository. Alpine 3.22's Mesa has no
  separate `libglapi.so.0`, and Alpine 3.15's `swrast_dri.so` carries the
  `DT_NEEDED` edge. Section 9.5.
- **1097 of 3470 GL entry points are unresolvable on Alpine's Mesa** and
  forward to a stub that returns zero, which matches what an application would
  get natively there. This entry used to end "but no application here has
  called one", which was true and unmeasurable. It is measured now: a call to
  one prints a line naming it, and `glprobe` reaches **zero** of the 1097 while
  calling 15 of the 3470 (9.8). What is still UNVERIFIED is any application
  that DOES reach one. None of the four measured here does, so the
  zero-returning path is exercised by construction and by E72, not by a real
  program hitting it.
- **T1.6 was not run under a thread sanitiser.** The crossings are exercised and
  bounded by a timeout, which catches a broken binding; it does not catch a race
  that happens not to fire.
- **The generated shim's stub-only symbols have never been called.** Their abort
  path is exercised by construction, not by a driver reaching it.
- **The `--host-dir` override and the symlink farm are tested in containers,
  not on a real desktop** where `XDG_RUNTIME_DIR` is a user-owned tmpfs. The
  permission model there is UNVERIFIED.
- **Design R has never run a GPU workload under an AUTO decision.** It now
  drives both a Vulkan device and the CUDA round trip under the switched runtime
  (E51, E52, section 7.6), but the switch is forced with `CROSS_LIBC_DLOPEN_RUNTIME=host`:
  no host here has a glibc newer than the bundled 2.44, so auto correctly
  declines every time. The path where auto chooses to switch AND a driver runs
  is still UNVERIFIED, and needs a host with a newer glibc than the bundle.
- A 32-bit build is UNVERIFIED.

---

---

[REPORT index](README.md) | [previous](09-the-second-boundary.md) | [next](11-known-unfixed.md)
