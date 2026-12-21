/* e7_dyn_sys.h — the tiny syscall shim the M2 dynamic-linking fixtures
 * share. No libc: each fixture is built with -nostdlib and calls the
 * kernel's syscall gate directly. */
typedef unsigned long u64; typedef long i64;
typedef unsigned int u32; typedef unsigned short u16; typedef unsigned char u8;
static inline long sys6(long n,long a,long b,long c,long d,long e,long f){
    register long r10 __asm__("r10")=d;
    register long r8 __asm__("r8")=e;
    register long r9 __asm__("r9")=f;
    long r;
    __asm__ volatile("syscall":"=a"(r):"a"(n),"D"(a),"S"(b),"d"(c),
                     "r"(r10),"r"(r8),"r"(r9):"rcx","r11","memory");
    return r;
}
static inline long sys3(long n,long a,long b,long c){return sys6(n,a,b,c,0,0,0);}
static inline long sys1(long n,long a){return sys6(n,a,0,0,0,0,0);}
static inline void wr(long fd,const char*s,u64 n){sys3(1,fd,(long)s,n);}
