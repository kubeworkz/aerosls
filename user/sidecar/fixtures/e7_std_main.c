/* e7_std_main.c — M2 standard-layout fixture: a PIE (ET_DYN) executable
 * whose PT_INTERP is the usual musl path /lib/ld-musl-x86_64.so.1. The
 * sidecar stages the guest ld.so at that path and this main at
 * /tmp/e7-std/main. It checks one R_X86_64_RELATIVE relocation, prints
 * E7STD-INTERP-OK and E7STD-MAIN-OK, then exits 0. */
#include "e7_dyn_sys.h"
volatile int std_val = 0x5678;
int * volatile std_ptr = (int *)&std_val;
void _start(void){
    if (*std_ptr != 0x5678) sys1(60, 51);
    wr(1, "E7STD-INTERP-OK\n", 16);
    wr(1, "E7STD-MAIN-OK\n", 14);
    sys1(60, 0);
    for(;;){}
}
