// cpu-flags.c: print this CPU's x86 feature flags under their Linux /proc/cpuinfo names (Windows has no /proc).
// install.ps1 builds it next to llama-server.exe; install.ps1 and serve.ps1 use it to pick the kernel path and the
// speculation default the same way install.sh / serve do on Linux.
#include <stdio.h>
#include <cpuid.h>
#include <stdint.h>

static uint64_t xgetbv0(void) {
    uint32_t lo, hi;
    __asm__ volatile("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
    return ((uint64_t) hi << 32) | lo;
}

int main(void) {
    unsigned a, b, c, d, max = __get_cpuid_max(0, NULL);
    if (max < 1) return 1;
    __cpuid(1, a, b, c, d);
    const int osxsave = (c >> 27) & 1;
    const uint64_t xcr0 = osxsave ? xgetbv0() : 0;
    const int ymm = (xcr0 & 0x6) == 0x6, zmm = ymm && (xcr0 & 0xe0) == 0xe0;   // OS saves YMM / ZMM state
    if ((c >> 12) & 1 && ymm) printf("fma ");
    if ((c >> 29) & 1 && ymm) printf("f16c ");
    if ((c >> 28) & 1 && ymm) printf("avx ");
    if (max >= 7) {
        __cpuid_count(7, 0, a, b, c, d);
        if ((b >> 5) & 1 && ymm) printf("avx2 ");
        if (zmm) {
            if ((b >> 16) & 1) printf("avx512f ");
            if ((b >> 30) & 1) printf("avx512bw ");
            if ((b >> 31) & 1) printf("avx512vl ");
            if ((c >> 1) & 1)  printf("avx512vbmi ");
            if ((c >> 11) & 1) printf("avx512_vnni ");
        }
        __cpuid_count(7, 1, a, b, c, d);
        if ((a >> 4) & 1 && ymm) printf("avx_vnni ");
    }
    printf("\n");
    return 0;
}
