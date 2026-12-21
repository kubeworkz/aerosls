/* e7_dyn_main.c — M2 dynamic-linking fixture: a PIE (ET_DYN) executable
 * with one R_X86_64_RELATIVE relocation, a PT_INTERP (/tmp/e7-dyn/ld.so),
 * and calls to the ld.so-capable syscall set (204, 262, 267, 302, 334).
 * Prints E7DYN-SYS-OK after the syscall checks and E7DYN-MAIN-OK after
 * the relocation check, then exits 0. Any failure exits with its code. */
#include "e7_dyn_sys.h"
volatile int data_val = 0x1234;
int * volatile ptr = (int *)&data_val;
/* Large read-only data: pushes the packed main+ld.so container past the
 * old 3900-byte inline exec cap so the stage-arena path is exercised. */
const volatile unsigned char big_blob[16384] = { [0 ... 16383] = 0x5A };
static u64 ld64(const u8 *p){ u64 v=0; for(int i=7;i>=0;i--) v=(v<<8)|p[i]; return v; }
static __attribute__((noreturn)) void die(long c){ sys1(60, c); for(;;){} }
void _start(void){
    u8 st[144], mask[8], rl[16], area[32];
    if (big_blob[0] != 0x5A || big_blob[16383] != 0x5A) die(8);
    if (*ptr != 0x1234) die(9);
    /* sched_getaffinity(0, 8, mask): one CPU, bit 0 set. */
    if (sys6(204, 0, 8, (long)mask, 0, 0, 0) != 8 || mask[0] != 1) die(10);
    /* prlimit64(0, RLIMIT_STACK, NULL, &rl): 16 bytes, non-zero pair. */
    if (sys6(302, 0, 3, 0, (long)rl, 0, 0) != 0) die(11);
    if ((ld64(rl) | ld64(rl + 8)) == 0) die(12);
    /* rseq(area, 32, 0): registration accepted. */
    if (sys6(334, (long)area, 32, 0, 0, 0, 0) != 0) die(13);
    /* newfstatat(AT_FDCWD, "/tmp/e7-dyn/lib.so", &st, 0): 144-byte stat. */
    if (sys6(262, -100, (long)"/tmp/e7-dyn/lib.so", (long)st, 0, 0, 0) != 0)
        die(14);
    if (ld64(st + 48) == 0) die(15);
    /* readlinkat(AT_FDCWD, same path, buf, 64): exists with no symlinks,
     * so Linux answers EINVAL (-22). */
    if (sys6(267, -100, (long)"/tmp/e7-dyn/lib.so", (long)area, 64, 0, 0) != -22)
        die(16);
    wr(1, "E7DYN-SYS-OK\n", 14);
    wr(1, "E7DYN-BIG-OK\n", 14);
    wr(1, "E7DYN-MAIN-OK\n", 15);
    sys1(60, 0);
    for(;;){}
}
