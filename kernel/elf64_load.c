/*
 * elf64_load.c — E7 §5.1/§5.2 (the plan's increment 7): the tree's ONE
 * ELF64 PT_LOAD mapper, extracted from loader.c so loader_load_into_process
 * and cap_create_sidecar_in_personality share one truth about segment
 * flags, BSS zero-fill, partition charging and the §5.1 image contract.
 *
 * The loop is loader.c's own, moved verbatim in behavior: per PT_LOAD,
 * per page — a partition-charged frame, zero-filled, file bytes copied in,
 * flags from p_flags (W → WRITE, !X → NX). What this extraction ADDS on
 * top of the original loop is validation BEFORE the first allocation
 * (denial-before-side-effect, the posture the rest of the tree applies):
 *
 *   - §5.1's ET_EXEC gate, refused by name — the original loop mapped an
 *     ET_DYN at its linked addresses with no load bias, which cannot run;
 *     the census tool refuses the same artifact at the source, and the
 *     one mapper is where the rule becomes structural;
 *   - every LOAD's file span inside the blob (a malformed artifact read
 *     past the end of the image into whatever followed it);
 *   - every LOAD's vaddr inside the user-canonical range, through
 *     linux_fs_addr_is_user_canonical — the SAME bound the §5.3 wrmsr and
 *     the write plan filter through, because a segment linked (or
 *     crafted) into the kernel half would make user_map_page walk the
 *     shared kernel entries the child's PML4 holds by pointer;
 *   - the phdr table's own bounds and e_phentsize, for AT_PHDR's truth.
 *
 * phdr_vaddr is derived from the PT_LOAD that CONTAINS the phdr table
 * (p_vaddr + (e_phoff - p_offset)); 0 when no segment carries it — an
 * image whose own phdrs are not mapped cannot be handed a truthful
 * AT_PHDR, and cap.c's Linux create refuses that combination by name
 * rather than emitting an auxv entry that walks into nowhere.
 */
#include "elf64_load.h"
#include "cap.h"             /* cap_arch_map_page / CAP_PERM_W|X — the arch
                              * hook the segment mapping routes through */
#include "linux_abi.h"       /* linux_fs_addr_is_user_canonical — ONE bound */
#include "kernel_io.h"        /* kernel_serial_print/printf */
#include "../arch/x86/user_paging.h"
#include "frame_pool.h"

static void e6_memset(void* p, uint8_t v, uint64_t n)
{
    uint8_t* b = (uint8_t*)p;
    uint64_t i;
    for (i = 0; i < n; i++) b[i] = v;
}

static void e6_memcpy(void* d, const void* s, uint64_t n)
{
    uint8_t* dd = (uint8_t*)d;
    const uint8_t* ss = (const uint8_t*)s;
    uint64_t i;
    for (i = 0; i < n; i++) dd[i] = ss[i];
}

int elf_blob_has_magic(const uint8_t* data, uint64_t size)
{
    return data && size >= 4 &&
           data[0] == ELF_MAGIC0 && data[1] == ELF_MAGIC1 &&
           data[2] == ELF_MAGIC2 && data[3] == ELF_MAGIC3;
}

static int elf64_map_at(const uint8_t* data, uint64_t size, uint64_t* pml4,
                        uint32_t partition_id, uint64_t bias, int allow_dyn,
                        struct Elf64MapInfo* info)
{
    const struct ELF64Header* ehdr;
    const struct ELF64ProgramHeader* phdr;
    uint64_t ph_bytes;
    uint64_t phdr_vaddr = 0;
    /* E7 increment 20: the outward-rounded page span of every PT_LOAD, kept
     * here because this loop is where a segment's real extent is known. The
     * checkpoint's page walk cannot re-derive it from a vaddr alone (a
     * linked 0x400000 image sits inside the child's shared identity map, so
     * "mapped" is not "this image's"). */
    uint64_t load_lo = 0, load_hi = 0;
    uint16_t ph;

    if (!data || !pml4 || !info) return 0;

    /* ── validation, every check, before the first frame ── */
    if (size < sizeof(struct ELF64Header)) {
        kernel_serial_print("[ELF] refuse: blob too small for an ELF64 header\n");
        return 0;
    }
    ehdr = (const struct ELF64Header*)(const void*)data;
    if (ehdr->e_ident[0] != ELF_MAGIC0 || ehdr->e_ident[1] != ELF_MAGIC1 ||
        ehdr->e_ident[2] != ELF_MAGIC2 || ehdr->e_ident[3] != ELF_MAGIC3 ||
        ehdr->e_ident[4] != ELF_CLASS64) {
        kernel_serial_print("[ELF] refuse: not an ELF64 image\n");
        return 0;
    }
    if (ehdr->e_type == ELF_ET_DYN && !allow_dyn) {
        kernel_serial_print(
            "[ELF] refuse: ET_DYN (PIE) — §5.1's image contract: this "
            "mapper applies no load bias, so a PIE image cannot run here "
            "(build non-PIE)\n");
        return 0;
    }
    if (ehdr->e_type != ELF_ET_EXEC && ehdr->e_type != ELF_ET_DYN) {
        kernel_serial_printf("[ELF] refuse: e_type %u is neither ET_EXEC "
                             "nor ET_DYN\n", (unsigned)ehdr->e_type);
        return 0;
    }
    if ((bias & 4095u) != 0 ||
        (ehdr->e_type == ELF_ET_EXEC && bias != 0)) {
        kernel_serial_print("[ELF] refuse: invalid load bias for e_type\n");
        return 0;
    }
    if (ehdr->e_phnum == 0 || ehdr->e_phoff == 0) {
        kernel_serial_print("[ELF] refuse: no program headers\n");
        return 0;
    }
    if (ehdr->e_phentsize != sizeof(struct ELF64ProgramHeader)) {
        kernel_serial_printf("[ELF] refuse: e_phentsize %u != %u\n",
                             (unsigned)ehdr->e_phentsize,
                             (unsigned)sizeof(struct ELF64ProgramHeader));
        return 0;
    }
    ph_bytes = (uint64_t)ehdr->e_phnum * sizeof(struct ELF64ProgramHeader);
    if (ehdr->e_phoff + ph_bytes < ehdr->e_phoff ||
        ehdr->e_phoff + ph_bytes > size) {
        kernel_serial_print("[ELF] refuse: program-header table outside "
                            "the blob\n");
        return 0;
    }
    phdr = (const struct ELF64ProgramHeader*)(const void*)(data + ehdr->e_phoff);

    /* Every LOAD checked first; only then does anything get mapped. */
    for (ph = 0; ph < ehdr->e_phnum; ph++) {
        const struct ELF64ProgramHeader* s = &phdr[ph];
        if (s->p_type != PT_LOAD) continue;
        if (s->p_filesz == 0) continue;   /* loader.c's established rule:
                                           * a filesz-0 LOAD carries nothing
                                           * to copy (its BSS-less pages are
                                           * not part of this v1) */
        if (s->p_offset + s->p_filesz < s->p_offset ||
            s->p_offset + s->p_filesz > size) {
            kernel_serial_printf(
                "[ELF] refuse: LOAD %u file span leaves the blob\n",
                (unsigned)ph);
            return 0;
        }
        if (s->p_memsz < s->p_filesz) {
            kernel_serial_printf(
                "[ELF] refuse: LOAD %u memsz < filesz\n", (unsigned)ph);
            return 0;
        }
        /* User-canonical from BOTH ends: non-canonical/kernel vaddrs are
         * refused through the one bound every other user-address filter
         * in this tree uses (§5.3, the write plan). Overflow-safe: the
         * (end - 1) form, same as linux_fd_write_plan's span check. The
         * load bias is added FIRST, so a biased ET_DYN segment is checked
         * at the address it will really occupy. */
        if (s->p_vaddr + bias < s->p_vaddr ||
            s->p_vaddr + bias + s->p_memsz < s->p_vaddr + bias ||
            !linux_fs_addr_is_user_canonical(s->p_vaddr + bias) ||
            (s->p_vaddr + bias + s->p_memsz - 1) > LINUX_USER_ADDR_MAX) {
            kernel_serial_printf(
                "[ELF] refuse: LOAD %u vaddr 0x%llx..0x%llx is not user-"
                "canonical\n", (unsigned)ph,
                (unsigned long long)(s->p_vaddr + bias),
                (unsigned long long)(s->p_vaddr + bias + s->p_memsz));
            return 0;
        }
        /* E7 increment 20: widen the image's own page span. Rounded OUTWARD
         * from the page bases the map uses, so the capture names exactly the
         * pages a LOAD can install (a non-aligned LOAD reaches back into its
         * first page, elf64_map_blob's alignment rule above). */
        {
            uint64_t lo = (s->p_vaddr + bias) & ~(uint64_t)4095u;
            uint64_t hi = (s->p_vaddr + bias + s->p_memsz + 4095u) & ~(uint64_t)4095u;
            if (load_lo == 0 || lo < load_lo) load_lo = lo;
            if (hi > load_hi) load_hi = hi;
        }
        /* The §5.2 AT_PHDR anchor: the table must live inside a LOAD. */
        if (phdr_vaddr == 0 &&
            ehdr->e_phoff >= s->p_offset &&
            ehdr->e_phoff + ph_bytes <= s->p_offset + s->p_filesz) {
            phdr_vaddr = s->p_vaddr + bias + (ehdr->e_phoff - s->p_offset);
        }
    }

    /* ── two LOADs must not share a PAGE ────────────────────────────────
     * The mapper installs ONE frame per page, so a page covered by two
     * segments would be mapped twice and the second write would silently
     * discard the first segment's bytes and its permissions. Aligned
     * segments cannot share one; a non-aligned LOAD's page reaches BACK
     * into the previous segment's tail, which is the case the alignment
     * fix above makes possible. Refused by name, before the first frame,
     * like every other gate above. */
    for (ph = 0; ph < ehdr->e_phnum; ph++) {
        const struct ELF64ProgramHeader* a = &phdr[ph];
        uint64_t a_lo, a_hi;
        uint16_t q;
        if (a->p_type != PT_LOAD) continue;
        if (a->p_filesz == 0) continue;
        a_lo = (a->p_vaddr + bias) & ~(uint64_t)4095u;
        a_hi = (a->p_vaddr + bias + a->p_memsz + 4095) & ~(uint64_t)4095u;
        for (q = (uint16_t)(ph + 1); q < ehdr->e_phnum; q++) {
            const struct ELF64ProgramHeader* b = &phdr[q];
            uint64_t b_lo, b_hi;
            if (b->p_type != PT_LOAD) continue;
            if (b->p_filesz == 0) continue;
            b_lo = (b->p_vaddr + bias) & ~(uint64_t)4095u;
            b_hi = (b->p_vaddr + bias + b->p_memsz + 4095) & ~(uint64_t)4095u;
            if (a_lo < b_hi && b_lo < a_hi) {
                kernel_serial_printf(
                    "[ELF] refuse: LOAD %u (vaddr 0x%llx) and LOAD %u "
                    "(vaddr 0x%llx) share a page — one frame per page "
                    "cannot hold both\n",
                    (unsigned)ph, (unsigned long long)a->p_vaddr,
                    (unsigned)q, (unsigned long long)b->p_vaddr);
                return 0;
            }
        }
    }

    /* ── map: the original loop, now only reachable past every check ── */
    for (ph = 0; ph < ehdr->e_phnum; ph++) {
        const struct ELF64ProgramHeader* s = &phdr[ph];
        uint64_t n_pages, p;

        if (s->p_type != PT_LOAD) continue;
        if (s->p_filesz == 0) continue;

        {
            /* A PT_LOAD's p_vaddr is NOT required to be page-aligned (the
             * firstuser's RW segment links at 0x8077370 — 0x370 into its
             * page), and a page's frame holds the bytes of the PAGE, not of
             * the segment's start. Copying from segment offset 0 while
             * mapping p_vaddr lands the whole segment (p_vaddr & 0xFFF)
             * bytes early in vaddr space, so every read inside it returns
             * the file that many bytes further on. Measured (§10.13's
             * step-0 diagnosis): .init_array read back 0x28 instead of
             * 0x800ae00, __libc_start_init's `call *(%rbx)` jumped to 0x28,
             * and the firstuser died at rip=0x28 before main. The page
             * BASE is the mapping anchor; the segment's offset inside its
             * first page is where its bytes start in that frame. For an
             * aligned segment both reduce to the arithmetic this loop
             * always did — which is why increment 7's census never saw
             * this, and why the aligned images' load is unchanged. */
            uint64_t page_base = s->p_vaddr & ~(uint64_t)4095u;
            uint64_t lead      = s->p_vaddr - page_base;
            page_base += bias;

            n_pages = (lead + s->p_memsz + 4095) / 4096;

            /* The segment's PERMS ride cap_arch_map_page's cap_perms word
             * (W→CAP_PERM_W, X→CAP_PERM_X — the same encoding the MEM/DEV
             * grants use), NOT user_map_page(): a real static binary links
             * its segments at LOW vaddrs (0x400000), squarely inside the
             * child's SHARED kernel identity map (supervisor 2 MiB huge
             * pages, cloned by pointer). get_or_alloc() would treat the
             * huge-page PD entry as a table pointer and write the leaf
             * through the kernel's own frames — the child's translation
             * would still resolve through the huge page and its FIRST
             * instruction fetch would #PF (measured: increment 7's first
             * census boot faulted the candidate at rip=0x400000, error
             * 0x15, with the [LOADER] lines claiming R-X). The hook's
             * safe walk re-points the CHILD's own path, replicating the
             * shared huge page at 4 KiB so the kernel keeps visibility of
             * the rest — the same fix create_sidecar's MEM caps got. */
            uint32_t cap_perms = ((s->p_flags & PF_W) ? CAP_PERM_W : 0u)
                               | ((s->p_flags & PF_X) ? CAP_PERM_X : 0u);

            kernel_serial_printf(
                "[LOADER] ELF segment: vaddr=0x%016llx  filesz=%llu  "
                "memsz=%llu  flags=%c%c%c\n",
                (unsigned long long)s->p_vaddr,
                (unsigned long long)s->p_filesz,
                (unsigned long long)s->p_memsz,
                (s->p_flags & PF_R) ? 'R' : '-',
                (s->p_flags & PF_W) ? 'W' : '-',
                (s->p_flags & PF_X) ? 'X' : '-');
            if (lead != 0) {
                /* Visible, like every other load decision here: a segment
                 * that starts mid-page is the case this mapper used to get
                 * wrong, so a boot log now says which one and by how much. */
                kernel_serial_printf(
                    "[LOADER] segment vaddr 0x%llx is 0x%llx into its page; "
                    "frames anchored at 0x%llx\n",
                    (unsigned long long)s->p_vaddr,
                    (unsigned long long)lead,
                    (unsigned long long)page_base);
            }

            for (p = 0; p < n_pages; p++) {
                /* This page's vaddr, and where the SEGMENT starts inside
                 * it: a page whose vaddr is below the segment's start
                 * carries lead bytes of nothing before the segment's first
                 * byte (zeros — they belong to no segment), and every
                 * later page starts at the segment offset that vaddr
                 * implies. Both are 0 for an aligned segment. */
                uint64_t page_vaddr = page_base + p * 4096;
                uint64_t seg_vaddr  = s->p_vaddr + bias;
                uint64_t seg_off    = (page_vaddr > seg_vaddr)
                                    ? (page_vaddr - seg_vaddr) : 0;
                uint64_t frame_off  = (page_vaddr < seg_vaddr)
                                    ? (seg_vaddr - page_vaddr) : 0;
                void* frame =
                    allocate_physical_ram_frame_for_partition(partition_id);
                if (!frame) {
                    kernel_serial_print("[ELF] frame alloc failed mid-load\n");
                    return 0;
                }
                e6_memset(frame, 0, 4096);   /* zero (BSS) fill: the pool
                                              * recycles frames — an unzeroed
                                              * BSS would read a former
                                              * tenant's bytes */
                if (seg_off < s->p_filesz) {
                    uint64_t copy_len = s->p_filesz - seg_off;
                    if (copy_len > 4096 - frame_off) copy_len = 4096 - frame_off;
                    e6_memcpy((uint8_t*)frame + frame_off,
                              data + s->p_offset + seg_off, copy_len);
                }
                if (cap_arch_map_page((uint64_t)(uintptr_t)pml4,
                                      page_vaddr,
                                      (uint64_t)(uintptr_t)frame,
                                      cap_perms) != 0) {
                    kernel_serial_print("[ELF] arch map failed mid-load\n");
                    return 0;
                }
            }
        }
    }

    info->entry     = ehdr->e_entry + bias;
    info->phdr_vaddr = phdr_vaddr;
    info->phnum     = ehdr->e_phnum;
    info->phent     = (uint16_t)sizeof(struct ELF64ProgramHeader);
    info->load_lo   = load_lo;
    info->load_hi   = load_hi;
    kernel_serial_printf("[LOADER] ELF64 loaded. Entry: 0x%016llx\n",
                         (unsigned long long)info->entry);
    return 1;
}

/* The public static-image mapper keeps §5.1's ET_EXEC-only contract and
 * the original gate lines (the source guard and its teeth pin them). */
int elf64_map_blob(const uint8_t* data, uint64_t size, uint64_t* pml4,
                   uint32_t partition_id, struct Elf64MapInfo* info)
{
    const struct ELF64Header* ehdr;
    if (!data || size < sizeof(struct ELF64Header)) {
        kernel_serial_print("[ELF] refuse: blob too small for an ELF64 header\n");
        return 0;
    }
    ehdr = (const struct ELF64Header*)(const void*)data;
    if (ehdr->e_ident[0] != ELF_MAGIC0 || ehdr->e_ident[1] != ELF_MAGIC1 ||
        ehdr->e_ident[2] != ELF_MAGIC2 || ehdr->e_ident[3] != ELF_MAGIC3 ||
        ehdr->e_ident[4] != ELF_CLASS64) {
        kernel_serial_print("[ELF] refuse: not an ELF64 image\n");
        return 0;
    }
    if (ehdr->e_type == ELF_ET_DYN) {
        kernel_serial_print(
            "[ELF] refuse: ET_DYN (PIE) — §5.1's image contract: this "
            "mapper applies no load bias, so a PIE image cannot run here "
            "(build non-PIE)\n");
        return 0;
    }
    if (ehdr->e_type != ELF_ET_EXEC) {
        kernel_serial_printf("[ELF] refuse: e_type %u is neither ET_EXEC "
                             "nor ET_DYN\n", (unsigned)ehdr->e_type);
        return 0;
    }
    return elf64_map_at(data, size, pml4, partition_id, 0, 0, info);
}

/* ─── M2 (dynamic linking): the exec image, main + PT_INTERP ─────────────
 * The sidecar resolves PT_INTERP through its VFS and packs both images into
 * one reply container (16-byte header, then the two packed ELF blobs). This
 * mapper validates the container, maps the main image (ET_EXEC at 0, or
 * ET_DYN at ELF_DYN_MAIN_BASE) and the interpreter (ET_DYN at
 * ELF_DYN_INTERP_BASE), and returns the interpreter's entry as the jump
 * target plus the main image's AT_PHDR/AT_ENTRY and the interpreter's
 * AT_BASE. A legacy single blob (no container magic) still maps, but a
 * single blob that declares PT_INTERP is refused: the interpreter's bytes
 * must come from the sidecar in the same reply. */
static const uint8_t k_exec_image_magic[8] =
    { 'S', 'L', 'S', 'E', 'X', 'E', '2', 0 };

static uint32_t elf_le32(const uint8_t* p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/* Light header check for image dispatch: ELF64 magic, enough bytes for the
 * header and the phdr table, and e_type reported. 0 on refusal. */
static int elf_light_type(const uint8_t* data, uint64_t size, uint16_t* type)
{
    const struct ELF64Header* ehdr;
    uint64_t ph_bytes;
    if (!data || !type || size < sizeof(struct ELF64Header)) return 0;
    ehdr = (const struct ELF64Header*)(const void*)data;
    if (ehdr->e_ident[0] != ELF_MAGIC0 || ehdr->e_ident[1] != ELF_MAGIC1 ||
        ehdr->e_ident[2] != ELF_MAGIC2 || ehdr->e_ident[3] != ELF_MAGIC3 ||
        ehdr->e_ident[4] != ELF_CLASS64) return 0;
    if (ehdr->e_phnum == 0 || ehdr->e_phoff == 0) return 0;
    if (ehdr->e_phentsize != sizeof(struct ELF64ProgramHeader)) return 0;
    ph_bytes = (uint64_t)ehdr->e_phnum * sizeof(struct ELF64ProgramHeader);
    if (ehdr->e_phoff + ph_bytes < ehdr->e_phoff ||
        ehdr->e_phoff + ph_bytes > size) return 0;
    *type = ehdr->e_type;
    return 1;
}

static int elf_has_phdr_type(const uint8_t* data, uint64_t size, uint32_t type)
{
    const struct ELF64Header* ehdr = (const struct ELF64Header*)(const void*)data;
    const struct ELF64ProgramHeader* phdr =
        (const struct ELF64ProgramHeader*)(const void*)(data + ehdr->e_phoff);
    uint16_t i;
    for (i = 0; i < ehdr->e_phnum; i++) {
        if (phdr[i].p_type == type) return 1;
    }
    return 0;
}

int elf64_map_image(const uint8_t* blob, uint64_t size, uint64_t* pml4,
                    uint32_t partition_id, struct Elf64ExecImage* out)
{
    const uint8_t* main_blob = blob;
    uint64_t main_len = size;
    const uint8_t* interp_blob = 0;
    uint64_t interp_len = 0;
    struct Elf64MapInfo minfo, iinfo;
    uint16_t mtype = 0, itype = 0;
    uint64_t mbias, ibias = 0;
    int mhas, ihas;
    uint16_t i;

    if (!blob || !pml4 || !out || size < 64u) return 0;
    for (i = 0; i < sizeof(out); i++) ((uint8_t*)out)[i] = 0;

    if (size >= ELF_EXEC_IMAGE_HDR_BYTES &&
        blob[0] == k_exec_image_magic[0] && blob[1] == k_exec_image_magic[1] &&
        blob[2] == k_exec_image_magic[2] && blob[3] == k_exec_image_magic[3] &&
        blob[4] == k_exec_image_magic[4] && blob[5] == k_exec_image_magic[5] &&
        blob[6] == k_exec_image_magic[6] && blob[7] == k_exec_image_magic[7]) {
        uint32_t ml = elf_le32(blob + 8);
        uint32_t il = elf_le32(blob + 12);
        if (ml < 64u ||
            (uint64_t)ml + ELF_EXEC_IMAGE_HDR_BYTES > size ||
            (uint64_t)il + ELF_EXEC_IMAGE_HDR_BYTES + (uint64_t)ml > size ||
            (il != 0 && il < 64u)) {
            kernel_serial_print("[ELF] refuse: exec image container bounds\n");
            return 0;
        }
        main_blob = blob + ELF_EXEC_IMAGE_HDR_BYTES;
        main_len = ml;
        if (il) {
            interp_blob = main_blob + ml;
            interp_len = il;
        }
    }

    if (!elf_light_type(main_blob, main_len, &mtype) ||
        (mtype != ELF_ET_EXEC && mtype != ELF_ET_DYN)) {
        kernel_serial_print("[ELF] refuse: main image is not ELF64 ET_EXEC/ET_DYN\n");
        return 0;
    }
    mbias = (mtype == ELF_ET_DYN) ? ELF_DYN_MAIN_BASE : 0;
    mhas = elf_has_phdr_type(main_blob, main_len, PT_INTERP);
    if (mhas && interp_len == 0) {
        kernel_serial_print("[ELF] refuse: PT_INTERP without interpreter image\n");
        return 0;
    }
    if (!mhas && interp_len != 0) {
        kernel_serial_print("[ELF] refuse: interpreter image without PT_INTERP\n");
        return 0;
    }
    if (!elf64_map_at(main_blob, main_len, pml4, partition_id, mbias, 1, &minfo)) {
        return 0;
    }
    if (interp_len) {
        if (!elf_light_type(interp_blob, interp_len, &itype) ||
            (itype != ELF_ET_EXEC && itype != ELF_ET_DYN)) {
            kernel_serial_print("[ELF] refuse: interpreter is not ELF64 ET_EXEC/ET_DYN\n");
            return 0;
        }
        ihas = elf_has_phdr_type(interp_blob, interp_len, PT_INTERP);
        if (ihas) {
            kernel_serial_print("[ELF] refuse: nested PT_INTERP in interpreter\n");
            return 0;
        }
        ibias = (itype == ELF_ET_DYN) ? ELF_DYN_INTERP_BASE : 0;
        if (!elf64_map_at(interp_blob, interp_len, pml4, partition_id,
                          ibias, 1, &iinfo)) {
            return 0;
        }
        if (minfo.load_lo < iinfo.load_hi && iinfo.load_lo < minfo.load_hi) {
            kernel_serial_print("[ELF] refuse: interpreter overlaps main image\n");
            return 0;
        }
    }

    out->entry       = interp_len ? iinfo.entry : minfo.entry;
    out->main_entry  = minfo.entry;
    out->main_phdr   = minfo.phdr_vaddr;
    out->main_base   = mbias;
    out->interp_base = interp_len ? ibias : 0;
    out->phent       = minfo.phent;
    out->phnum       = minfo.phnum;
    out->load_lo     = minfo.load_lo;
    out->load_hi     = minfo.load_hi;
    if (interp_len) {
        if (iinfo.load_lo < out->load_lo) out->load_lo = iinfo.load_lo;
        if (iinfo.load_hi > out->load_hi) out->load_hi = iinfo.load_hi;
        out->has_interp = 1;
    }
    kernel_serial_printf(
        "[LOADER] exec image: main=0x%llx interp=0x%llx entry=0x%llx span=\n",
        (unsigned long long)out->main_base,
        (unsigned long long)out->interp_base,
        (unsigned long long)out->entry);
    kernel_serial_printf(
        "[LOADER] exec image span: 0x%llx..0x%llx\n",
        (unsigned long long)out->load_lo,
        (unsigned long long)out->load_hi);
    return 1;
}
