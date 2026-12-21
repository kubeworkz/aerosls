/* e7_dyn_libgnu.c — M2 shared object with DT_GNU_HASH and multiple
 * file-backed PT_LOAD segments (separate-code), resolved through the
 * main image's DT_RUNPATH rather than a hardcoded path. */
#include "e7_dyn_sys.h"
static volatile int gval = 9;
static int * volatile gptr = (int *)&gval;
long gnu_answer(void){
    if (*gptr != 9) sys1(60, 44);
    return 43;
}
