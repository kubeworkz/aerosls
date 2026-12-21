/* e7_dyn_lib.c — M2 shared object: ET_DYN, DT_HASH, exported
 * lib_answer, and one R_X86_64_RELATIVE relocation (lptr -> lval) that
 * the guest ld.so applies after its anonymous read-in map. */
#include "e7_dyn_sys.h"
static volatile int lval = 7;
static int * volatile lptr = (int *)&lval;
long lib_answer(void){
    if (*lptr != 7) sys1(60, 30);
    wr(1, "E7DYN-LIB-OK\n", 13);
    return 42;
}
