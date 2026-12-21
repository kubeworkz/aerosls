/* e7_dyn_ldso.c — M2 guest dynamic linker (a minimal ld.so).
 * ET_DYN, entered at AT_BASE by the kernel; _start saves the initial %rsp
 * in %rbx and calls ldso_main, which returns the main image's entry.
 * ldso_main parses the auxv (AT_PHDR/AT_PHNUM/AT_ENTRY/AT_BASE), applies
 * the main image's RELA relocations, mprotects the main RELRO page to
 * PROT_READ, loads /tmp/e7-dyn/lib.so musl-style: a PROT_NONE anonymous
 * reservation followed by page-aligned MAP_PRIVATE|MAP_FIXED file maps of
 * each PT_LOAD segment with the segment's own protections. It then applies
 * the library's RELA relocations, resolves and calls lib_answer through
 * DT_HASH, and prints E7DYN-FMAP-OK and E7DYN-LIB-OK.
 * Next it follows the main image's DT_NEEDED entry in the directory named
 * by DT_RUNPATH, opens it with old open(2), checks its size with fstat(5),
 * maps all of its file-backed PT_LOAD segments (three or more in the
 * separate-code build), resolves gnu_answer through DT_GNU_HASH and calls
 * it. Prints E7DYN-RUNPATH-OK, E7DYN-MSEG-OK, E7DYN-GNU-HASH-OK and
 * E7DYN-LDSO-OK, then returns the main entry. Any failure exits with its
 * code. */
#include "e7_dyn_sys.h"
struct Ph { u32 type, flags; u64 off, vaddr, paddr, filesz, memsz, align; };
struct Dy { i64 tag; u64 val; };
struct Re { u64 off, info; i64 add; };
struct Sy { u32 name; u8 info, other; u16 shndx; u64 value, size; };
#define PT_LOAD 1
#define PT_DYNAMIC 2
#define PT_PHDR 6
static u64 read64(const u8 *p){u64 v=0; for(int i=7;i>=0;i--) v=(v<<8)|p[i]; return v;}
static u32 read32(const u8 *p){return (u32)p[0]|((u32)p[1]<<8)|((u32)p[2]<<16)|((u32)p[3]<<24);}
static void write64(u8 *p, u64 v){for(int i=0;i<8;i++){p[i]=(u8)(v&255);v>>=8;}}
static __attribute__((noreturn)) void die(long c){ sys1(60, c); for(;;){} }
static int streq(const char*a,const char*b){while(*a&&*a==*b){a++;b++;}return *a==*b;}
static int copystr(char *dst, int lim, u64 base, u64 strtab, u64 off){
  const char *s=(const char*)(base+strtab+off); int n=0;
  while(s[n] && n<lim-1){ dst[n]=s[n]; n++; }
  dst[n]=0; return n;
}
static int appends(char *dst, int n, const char *s, int lim){
  while(*s && n<lim-1) dst[n++]=*s++;
  dst[n]=0; return n;
}
static u32 gnu_hash(const char *s){
  u32 h=5381; for(;*s;s++) h=h*33u+(u8)*s; return h;
}
static u64 lookup_gnu(u64 base, u64 symtab, u64 strtab, u64 syment, u64 gh,
                      const char *want){
  u32 nb=read32((u8*)(base+gh)), symoff=read32((u8*)(base+gh+4));
  u32 bloom_sz=read32((u8*)(base+gh+8));
  const u8 *buckets=(u8*)(base+gh+16)+8*(u64)bloom_sz;
  const u8 *chains=buckets+4*(u64)nb;
  if(!nb) return 0;
  u32 h=gnu_hash(want);
  u32 bi=read32(buckets+4*(u64)(h%nb));
  if(bi<symoff) return 0;
  for(u32 i=bi;;i++){
    u32 ch=read32(chains+4*(u64)(i-symoff));
    if((ch|1u)==(h|1u)){
      u8 *sym=(u8*)(base+symtab+(u64)i*syment);
      u32 no=read32(sym);
      if(no && streq((const char*)(base+strtab+no),want))
        return base+read64(sym+8);
    }
    if(ch&1u) break;
  }
  return 0;
}
static int apply_rela(u64 base, u8 *dynp){
  u64 rela=0, relasz=0, relaent=24; int bad=0;
  for(;;){ i64 tag=(i64)read64(dynp); u64 val=read64(dynp+8); dynp+=16;
    if(tag==0) break;
    if(tag==7) rela=val; else if(tag==8) relasz=val; else if(tag==9) relaent=val; }
  if(!rela||!relasz) return 0;
  u8 *rp=(u8*)(base+rela);
  u64 n=relasz/relaent;
  for(u64 i=0;i<n;i++){
    u8 *e=rp+i*relaent;
    u64 off=read64(e); u64 info=read64(e+8); i64 add=(i64)read64(e+16);
    u32 typ=(u32)(info&0xffffffffu);
    if(typ==8){ write64((u8*)(base+off),(u64)((i64)base+add)); }
    else if(typ!=0) bad=1;
  }
  return bad?-1:0;
}
__attribute__((visibility("hidden"))) u64 ldso_main(u64 *sp){
  u64 argc=sp[0];
  u64 *p=sp+1+argc+1;
  while(*p) p++;
  p++;
  u64 phdr=0,phent=0,phnum=0,entry=0;
  for(;;){ u64 t=read64((u8*)p); u64 v=read64((u8*)(p+1)); p+=2;
    if(t==0) break;
    if(t==3) phdr=v; else if(t==4) phent=v; else if(t==5) phnum=v; else if(t==9) entry=v; }
  u64 main_phdr=phdr;
  u64 main_base=0, main_dyn=0;
  for(u64 i=0;i<phnum;i++){
    u8 *ph=(u8*)(main_phdr+i*phent);
    u32 typ=read32(ph);
    if(typ==PT_PHDR) main_base=main_phdr-read64(ph+16);
    else if(typ==PT_DYNAMIC) main_dyn=read64(ph+16);
  }
  if(!main_base) main_base=(main_phdr&~0xfffULL);
  if(!main_dyn) die(11);
  if(apply_rela(main_base,(u8*)(main_base+main_dyn))!=0) die(12);
  /* RELRO: the page holding the main image's dynamic/data segment. */
  if(sys3(10,(long)(main_base+(main_dyn&~0xfffULL)),4096,1)!=0) die(27);
  /* load lib.so: reserve the range with PROT_NONE anon, then map each
   * PT_LOAD segment's pages from the file with MAP_PRIVATE|MAP_FIXED. */
  const char lp[]="/tmp/e7-dyn/lib.so";
  long fd=sys6(257,(long)-100,(long)lp,0,0,0,0);
  if(fd<0) die(13);
  u8 hdr[64]; if(sys3(0,fd,(long)hdr,64)!=64) die(14);
  u64 phoff=read64(hdr+32); u16 lphnum=(u16)(hdr[56]|(hdr[57]<<8)); u16 lphent=(u16)(hdr[54]|(hdr[55]<<8));
  if(lphnum>16||lphent!=56) die(15);
  u8 phbuf[16*56];
  if(sys3(8,fd,(long)phoff,0)<0) die(16);
  if(sys3(0,fd,(long)phbuf,(long)lphnum*56)!=(long)lphnum*56) die(17);
  u64 lo=~0ULL, hi=0, ldyn=0;
  for(u64 i=0;i<lphnum;i++){
    u8 *ph=phbuf+i*56; u32 typ=read32(ph);
    if(typ==PT_LOAD){ u64 v=read64(ph+16), m=read64(ph+40); u64 a=v&~0xfffULL, b=(v+m+0xfff)&~0xfffULL; if(a<lo) lo=a; if(b>hi) hi=b; }
    else if(typ==PT_DYNAMIC) ldyn=read64(ph+16);
  }
  if(lo>=hi||!ldyn) die(18);
  u64 total=hi-lo;
  long ma=sys6(9,0,(long)total,0,0x22,-1,0);
  if(ma<0) die(19);
  for(u64 i=0;i<lphnum;i++){
    u8 *ph=phbuf+i*56; if(read32(ph)!=PT_LOAD) continue;
    u64 off=read64(ph+8), v=read64(ph+16), m=read64(ph+40); u32 fl=read32(ph+4);
    u64 va=v&~0xfffULL, end=(v+m+0xfff)&~0xfffULL, ml=end-va;
    if(!ml) continue;
    if(off < (v-va)) die(20);
    u64 fo=off-(v-va);
    if(fo & 0xfffULL) die(20);
    long prot=((fl&4)?1:0)|((fl&2)?2:0)|((fl&1)?4:0);
    if(!prot) prot=1;
    long r=sys6(9,(long)((u64)ma+(va-lo)),(long)ml,prot,0x12,fd,(long)fo);
    if(r!=(long)((u64)ma+(va-lo))) die(20);
  }
  sys3(3,fd,0,0);
  wr(1,"E7DYN-FMAP-OK\n",14);
  u64 lbase=(u64)ma-lo;
  if(apply_rela(lbase,(u8*)(lbase+ldyn))!=0) die(22);
  /* dynsym lookup through DT_HASH + DT_STRTAB */
  u64 symtab=0,strtab=0,syment=24,hash=0;
  { u8 *d=(u8*)(lbase+ldyn); for(;;){ i64 t=(i64)read64(d); u64 v=read64(d+8); d+=16; if(t==0)break; if(t==6) symtab=v; else if(t==5) strtab=v; else if(t==11) syment=v; else if(t==4) hash=v; } }
  if(!symtab||!strtab||!hash) die(23);
  u32 nchain=read32((u8*)(lbase+hash)+4);
  const char want[]="lib_answer";
  u64 fn=0;
  for(u32 i=1;i<nchain;i++){
    u8 *s=(u8*)(lbase+symtab+(u64)i*syment);
    u32 no=read32(s);
    if(no && streq((const char*)(lbase+strtab+no),want)){ fn=lbase+read64(s+8); break; }
  }
  if(!fn) die(24);
  /* mprotect library text RX */
  for(u64 i=0;i<lphnum;i++){
    u8 *ph=phbuf+i*56; if(read32(ph)!=PT_LOAD) continue;
    if(read32(ph+4)&1){ u64 v=read64(ph+16), m=read64(ph+40); u64 a=(u64)ma+((v&~0xfffULL)-lo); u64 b=((v+m+0xfff)&~0xfffULL)-lo; if(sys3(10,(long)a,(long)(b-(a-(u64)ma)),5)!=0) die(25); }
  }
  long (*f)(void)=(long(*)(void))fn;
  if(f()!=42) die(26);
  wr(1,"E7DYN-LIB-OK\n",13);
  /* RUNPATH lookup: follow the main image's DT_NEEDED entry in the
   * directory named by DT_RUNPATH, using old open(2) and fstat(5). */
  u64 m_strtab=0, m_runpath=0, m_needed=0;
  { u8 *d=(u8*)(main_base+main_dyn);
    for(;;){ i64 t=(i64)read64(d); u64 v=read64(d+8); d+=16;
      if(t==0) break;
      if(t==5) m_strtab=v;
      else if(t==1 && !m_needed) m_needed=v;
      else if(t==29) m_runpath=v; } }
  if(!m_strtab||!m_needed||!m_runpath) die(31);
  char gneed[64], grpath[128], gpath[192];
  copystr(gneed,64,main_base,m_strtab,m_needed);
  copystr(grpath,128,main_base,m_strtab,m_runpath);
  if(!gneed[0]||!grpath[0]) die(31);
  int gn=0;
  gn=appends(gpath,gn,grpath,sizeof(gpath));
  gn=appends(gpath,gn,"/",sizeof(gpath));
  appends(gpath,gn,gneed,sizeof(gpath));
  long gfd=sys6(2,(long)gpath,0,0,0,0,0);   /* old open(gpath, O_RDONLY) */
  if(gfd<0) die(32);
  u8 gst[144];
  if(sys6(5,gfd,(long)gst,0,0,0,0)!=0) die(33);  /* fstat(gfd, &gst) */
  if(read64(gst+48)==0) die(33);
  wr(1,"E7DYN-RUNPATH-OK\n",17);
  u8 ghdr[64];
  if(sys3(0,gfd,(long)ghdr,64)!=64) die(34);
  u64 gphoff=read64(ghdr+32);
  u16 glphnum=(u16)(ghdr[56]|(ghdr[57]<<8));
  u16 glphent=(u16)(ghdr[54]|(ghdr[55]<<8));
  if(glphnum>16||glphent!=56) die(35);
  u8 gphbuf[16*56];
  if(sys3(8,gfd,(long)gphoff,0)<0) die(36);
  if(sys3(0,gfd,(long)gphbuf,(long)glphnum*56)!=(long)glphnum*56) die(36);
  u64 glo=~0ULL, ghi=0, gdyn=0;
  for(u64 i=0;i<glphnum;i++){
    u8 *ph=gphbuf+i*56; u32 typ=read32(ph);
    if(typ==PT_LOAD){ u64 v=read64(ph+16), m=read64(ph+40);
      u64 a=v&~0xfffULL, b=(v+m+0xfff)&~0xfffULL;
      if(a<glo) glo=a; if(b>ghi) ghi=b; }
    else if(typ==PT_DYNAMIC) gdyn=read64(ph+16);
  }
  if(glo>=ghi||!gdyn) die(37);
  long gma=sys6(9,0,(long)(ghi-glo),0,0x22,-1,0);
  if(gma<0) die(38);
  u64 gmaps=0;
  for(u64 i=0;i<glphnum;i++){
    u8 *ph=gphbuf+i*56; if(read32(ph)!=PT_LOAD) continue;
    u64 off=read64(ph+8), v=read64(ph+16), m=read64(ph+40);
    u32 fl=read32(ph+4);
    u64 va=v&~0xfffULL, end=(v+m+0xfff)&~0xfffULL, ml=end-va;
    if(!ml) continue;
    if(off < (v-va)) die(39);
    u64 fo=off-(v-va);
    if(fo & 0xfffULL) die(39);
    long prot=((fl&4)?1:0)|((fl&2)?2:0)|((fl&1)?4:0);
    if(!prot) prot=1;
    long r=sys6(9,(long)((u64)gma+(va-glo)),(long)ml,prot,0x12,gfd,(long)fo);
    if(r!=(long)((u64)gma+(va-glo))) die(39);
    gmaps++;
  }
  sys3(3,gfd,0,0);
  if(gmaps<3) die(40);
  wr(1,"E7DYN-MSEG-OK\n",14);
  u64 glbase=(u64)gma-glo;
  if(apply_rela(glbase,(u8*)(glbase+gdyn))!=0) die(41);
  u64 gsymtab=0, gstrtab=0, gsyment=24, ghash=0;
  { u8 *d=(u8*)(glbase+gdyn);
    for(;;){ i64 t=(i64)read64(d); u64 v=read64(d+8); d+=16;
      if(t==0) break;
      if(t==6) gsymtab=v; else if(t==5) gstrtab=v;
      else if(t==11) gsyment=v; else if(t==0x6ffffef5LL) ghash=v; } }
  if(!gsymtab||!gstrtab||!ghash) die(42);
  u64 gfn=lookup_gnu(glbase,gsymtab,gstrtab,gsyment,ghash,"gnu_answer");
  if(!gfn) die(43);
  for(u64 i=0;i<glphnum;i++){
    u8 *ph=gphbuf+i*56; if(read32(ph)!=PT_LOAD) continue;
    if(read32(ph+4)&1){
      u64 v=read64(ph+16), m=read64(ph+40);
      u64 a=(u64)gma+((v&~0xfffULL)-glo);
      u64 b=((v+m+0xfff)&~0xfffULL)-glo;
      if(sys3(10,(long)a,(long)(b-(a-(u64)gma)),5)!=0) die(44);
    }
  }
  long (*gf)(void)=(long(*)(void))gfn;
  if(gf()!=43) die(45);
  wr(1,"E7DYN-GNU-HASH-OK\n",18);
  wr(1,"E7DYN-LDSO-OK\n",14);
  return entry;
}
__asm__(".globl _start\n_start:\n mov %rsp,%rbx\n mov %rsp,%rdi\n and $-16,%rsp\n call ldso_main\n mov %rbx,%rsp\n jmp *%rax\n");
