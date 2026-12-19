// SPDX-License-Identifier: Apache-2.0
// QEMU user-mode analysis of a *single-threaded* RV32 compiler process.
// Count demand cache misses on a fixed instruction stream. Not a timing
// simulator: there is no speculative traffic, OS activity, alias handling,
// invalidation by peers, permission upgrade, or DTLB/L2 replacement here.
#include <qemu-plugin.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

QEMU_PLUGIN_EXPORT int qemu_plugin_version = QEMU_PLUGIN_VERSION;
struct dm {
    uint32_t tag[512];
    uint64_t miss, evict;
    uint8_t dirty[512];
};
struct tw {
    struct dm way[2];
    uint8_t lru[128];
    uint64_t miss, evict;
};
static struct dm i4, i8, ix, i16, i32, i128, d4;
static struct tw it4, it8, d8, dt4;
static uint64_t retired, loads, stores;
static void direct(struct dm *c, uint32_t id, unsigned set, unsigned write)
{
    if (c->tag[set] != id + 1) {
        ++c->miss;
        c->evict += c->dirty[set];
        c->dirty[set] = 0;
        c->tag[set] = id + 1;
    }
    c->dirty[set] |= write;
}
static void two(struct tw *c, uint32_t id, unsigned set, unsigned write)
{
    int way;
    if (c->way[0].tag[set] == id + 1) way = 0;
    else if (c->way[1].tag[set] == id + 1) way = 1;
    else {
        way = c->lru[set];
        ++c->miss;
        c->evict += c->way[way].dirty[set];
        c->way[way].dirty[set] = 0;
        c->way[way].tag[set] = id + 1;
    }
    c->way[way].dirty[set] |= write;
    c->lru[set] = way ^ 1;
}
static inline void access_i(uint32_t id)
{
    direct(&i4, id, id & 63, 0);
    direct(&ix, id, (id ^ (id >> 6)) & 63, 0);
    direct(&i8, id, id & 127, 0);
    direct(&i16, id, id & 255, 0);
    direct(&i32, id, id & 511, 0);
    direct(&i128, id >> 1, (id >> 1) & 31, 0);
    two(&it4, id, id & 31, 0);
    two(&it8, id, id & 63, 0);
}
static void block(unsigned cpu, void *u)
{
    if (cpu) abort();
    uint64_t word = (uintptr_t)u;
    uint32_t pc = word;
    uint32_t count = word >> 32;
    retired += count;
    uint32_t end = pc + 4*(count-1);
    for (uint32_t i = pc >> 6; i <= end >> 6; ++i) access_i(i);
}
static void mem(unsigned cpu, qemu_plugin_meminfo_t info, uint64_t addr, void *u)
{
    (void)u;
    if (cpu) abort();
    unsigned write = qemu_plugin_mem_is_store(info);
    stores += write;
    loads += !write;
    uint32_t id = addr >> 6;
    two(&d8, id, id & 63, write);
    two(&dt4, id, id & 31, write);
    direct(&d4, id, id & 63, write);
}
static void translate(qemu_plugin_id_t id, struct qemu_plugin_tb *tb)
{
    (void)id;
    uintptr_t n = qemu_plugin_tb_n_insns(tb);
    uintptr_t pc = qemu_plugin_tb_vaddr(tb);
    if (!n || pc > UINT32_MAX || (pc & 3)) abort();
    for (uintptr_t i = 0; i < n; ++i) {
        struct qemu_plugin_insn *insn = qemu_plugin_tb_get_insn(tb, i);
        if (qemu_plugin_insn_vaddr(insn) != pc + 4*i || qemu_plugin_insn_size(insn) != 4) {
            fprintf(stderr, "Expected contiguous, uncompressed RV32 code\n");
            abort();
        }
        qemu_plugin_register_vcpu_mem_cb(insn, mem, QEMU_PLUGIN_CB_NO_REGS, QEMU_PLUGIN_MEM_RW, NULL);
    }
    qemu_plugin_register_vcpu_tb_exec_cb(tb, block, QEMU_PLUGIN_CB_NO_REGS, (void *)(pc | (n << 32)));
}
static void report(qemu_plugin_id_t id, void *u)
{
    (void)id;
    (void)u;
#define VAL(x) fprintf(stderr, " " #x "=%" PRIu64, x)
    fprintf(stderr, "RV32_USER");
    VAL(retired); VAL(loads); VAL(stores);
    VAL(i4.miss); VAL(ix.miss); VAL(it4.miss); VAL(i8.miss); VAL(it8.miss);
    VAL(i16.miss); VAL(i32.miss); VAL(i128.miss);
    VAL(d8.miss); VAL(d8.evict); VAL(dt4.miss); VAL(dt4.evict); VAL(d4.miss); VAL(d4.evict);
    fputc('\n', stderr);
}
QEMU_PLUGIN_EXPORT int qemu_plugin_install(qemu_plugin_id_t id, const qemu_info_t *info,
                                          int argc, char **argv)
{
    (void)argc;
    (void)argv;
    if (sizeof(uintptr_t) < 8 || info->system_emulation || strcmp(info->target_name,"riscv32")) return -1;
    qemu_plugin_register_vcpu_tb_trans_cb(id, translate);
    qemu_plugin_register_atexit_cb(id, report, NULL);
    return 0;
}
