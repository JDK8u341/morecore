/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
#ifndef MORECORE_PLATFORM_H
#define MORECORE_PLATFORM_H
#include <linux/types.h>
#include <linux/ioctl.h>

/* Both machines are little endian. Never share pointers, native longs or
 * compiler-specific bitfields. One writer per cache line. */
#define MC_MAGIC       0x4d435035U
#define MC_HP_ID       0x4d434832U
#define MC_RAM_BASE    0x90000000U
#define MC_RAM_LOW_MIB 192U
#define MC_RAM_HIGH    0xa0000000U
#define MC_RAM_MAX_MIB 512U
#define MC_PL_BASE     0x9c000000U
#define MC_SBI_SYNC    0x09004d43U
#define MC_MIB         (1024U * 1024U)
#define MC_MAX_MIB     64U
#define MC_RESERVED    MC_MIB
#define MC_LINE        64U

/* First MiB is reserved for devices and cannot be mmap'd through mcshm. */
#define MC_INFO        0x0000
#define MC_SEED        0x0040
#define MC_DISK_REQ    0x0080
#define MC_DISK_ACK    0x00c0
#define MC_JOB_REQ     0x0100
#define MC_JOB_ACK     0x0140
#define MC_NET_TX      0x0180
#define MC_NET_TX_ACK  0x01c0
#define MC_NET_RX      0x0200
#define MC_NET_RX_ACK  0x0240
#define MC_DISK_DESC   0x0280
#define MC_JOB_DESC    0x02c0
#define MC_WORK_DESC   0x0300
#define MC_WORK_SEQ    0x0340
#define MC_WORK_REPLY  0x0380
#define MC_WORK_ACK    0x03c0
#define MC_WORK_READY  0x0400
#define MC_NET_UP      0x0440
#define MC_KEY         0x1000
#define MC_TX_DATA     0x10000
#define MC_SLOTS       32U
#define MC_SLOT        4096U
/* The private TAP can carry large frames without changing the LAN MTU.
 * Leave room for L2/L3 headers and skb metadata within four pages. */
#define MC_PRIVATE_MTU 15360U
#define MC_TX_LIMIT    (MC_PRIVATE_MTU + 18U)
/* Both frame bodies have NET_IP_ALIGN=2 modulo four. This keeps the
 * IP headers aligned and the RV32 memcpy fast path usable in both directions. */
#define MC_TX_HEADER   18U
#define MC_TX_GSO      (65536U + 18U)
#define MC_TX_SPAN(n)  (((n) + MC_TX_HEADER + MC_SLOT - 1) / MC_SLOT)
#define MC_DISK_DATA   0x40000
#define MC_DISK_LIMIT  (128U * 1024U)
#define MC_RX_DATA     0x60000
#define MC_RX_STRIDE   16384U
#define MC_RX_LIMIT    (65536U + 18U)
#define MC_RX_HEADER   18U
#define MC_SPAN(len) (((len) + MC_RX_HEADER + MC_RX_STRIDE - 1) / MC_RX_STRIDE)

struct mc_info {
    __u32 magic, bytes, sectors, time_sec;
    __u32 key_len, features;
    __u8 mac[6];
    __u16 reserved;
    __u32 ram_mib;
};
#define MC_F_NET 1U
#define MC_F_RNG 2U
#define MC_F_LAN 4U
#define MC_F_IRQ 8U
#define MC_F_SD 16U
#define MC_F_EMMC 32U
#define MC_F_TAP_VNET 64U
#define MC_F_LAN_VNET 128U
/* Determined locally by the supervisor. Never trust a feature bit in
 * shared RAM to enable a new instruction. */
#define MC_F_DOT16 256U
#define MC_F_CLOCK 512U
struct mc_frame {
    __u32 len;
    __u16 port, pad;
    __u8 vnet[10];
    __u8 data[MC_TX_GSO];
};
/* VNET carries Linux's verified checksum and segmentation metadata. A
 * frame occupies 1..5 strides. Spare space beyond the last ring position
 * keeps wrapped frames physically contiguous. Indices count strides. */
struct mc_rx_frame {
    __u32 len;
    __u16 port, pad;
    __u8 vnet[10];
    __u8 data[MC_RX_LIMIT];
};
struct mc_request {
    __u32 op, offset, len;
};
struct mc_response {
    __u32 seq, error, result;
    /* MC_WALL only. The first three fields retain the MCH2 layout. */
    __u32 nsec, clock_flags;
};
#define MC_READ  1U
#define MC_WRITE 2U
#define MC_FLUSH 3U
#define MC_FUA   4U
#define MC_SUM   5U
#define MC_INVERT 6U
#define MC_ZERO 7U
#define MC_WALL 8U

/* A read-only sample. The supervisor decides whether to use it. */
struct mc_wall {
    __u32 sec, nsec, flags;
};
#define MC_WALL_LIVE 1U
#define MC_WALL_SYNC 2U

/* /dev/mcshm on PL. One allocation per open file, tied to the lifetime
 * of every mapping. The offset is relative to the PS window, not DDR. */
struct mc_buffer {
    __u32 bytes, offset;
};
struct mc_range {
    __u32 offset, bytes;
};
struct mc_job {
    __u32 op, bytes, result;
};
struct mc_stats {
    __u32 ram_mib, shared_bytes, free_bytes, features, irq, events;
};
/* PS-initiated work. Descriptors and ownership counters always occupy
 * different cache lines. Durations use two 32-bit words on both ABIs. */
struct mc_task {
    __u32 op, bytes, harts, rounds, multiplier, addend;
};
struct mc_completion {
    __u32 error, offset, bytes;
    union { __u32 compute_lo; __u32 kernel_caps; }; /* caps only on OPEN */
    __u32 compute_hi, release_lo, release_hi;
};
#define MC_TASK_OPEN    1U
#define MC_TASK_AFFINE  2U
#define MC_TASK_CLOSE   3U
#define MC_TASK_SAXPY   4U
#define MC_TASK_CUSTOM  256U
#define MC_TASK_MATMUL_BATCH 257U
#define MC_TASK_MATMUL_DOT16 258U
#define MC_KERNEL_DOT16 1U
/* Sample op 256 (one matrix pair) or 257 (rounds independent pairs).
 * Op 258 pairs adjacent K values into little-endian signed halfwords
 * for DOT16 on capable workers. Validate n (4..1024, multiple of four).
 * Small jobs pack A, B and 4x4 C blocks consecutively. Larger ones use
 * two pages per 32x32 output tile. Page layout in bytes:
 *   0..1023 A (32x16), 1024..3071 C (16x32), 3072..4095 B (16x32).
 * Rotate inputs one page per K panel to break power-of-two L2 strides.
 * Edge pages reserve the same space but only real elements are read. */
#define MC_MATRIX_K(n)      ((n) <= 160U ? (n) : 16U)
#define MC_MATRIX_TILED(n)  ((n) > 160U)
#define MC_MATRIX_WIDTH(n)  (((n) + 31U) / 32U)
static inline unsigned mc_matrix_bytes(unsigned n)
{
    unsigned width = MC_MATRIX_WIDTH(n);
    return MC_MATRIX_TILED(n) ? 8192U * width * width : 8U * n * n;
}

/* Reject the descriptor before multiplying any user-supplied factors.
 * Each new matrix starts on a 128-byte boundary, even when n == 4. */
static inline unsigned mc_matrix_batch_bytes(unsigned n, unsigned count)
{
    unsigned stride;
    if (!n || n > 1024 || (n & 3U) || !count || count > 4096) return 0;
    stride = mc_matrix_bytes(n);
    return count <= (MC_MAX_MIB*MC_MIB - MC_RESERVED)/stride ? count*stride : 0;
}

/* Word offset of a 4x4 block starting at row i, column j. */
static inline unsigned mc_matrix_output(unsigned n, unsigned i, unsigned j)
{
    unsigned tile, page;
    if (!MC_MATRIX_TILED(n))
        return n*n + 16U * ((i/4)*(n/4) + j/4);
    tile = i/32 * MC_MATRIX_WIDTH(n) + j/32;
    page = 2*tile + (i%32)/16;
    return page*1024 + 256 + 16*((i%16)/4*8 + (j%32)/4);
}
#define MC_ALLOC    _IOWR('M', 1, struct mc_buffer)
#define MC_SYNC     _IOW('M', 2, struct mc_range)
#define MC_SUBMIT   _IOWR('M', 3, struct mc_job)
#define MC_POOL     _IOR('M', 4, struct mc_buffer)
#define MC_STATS    _IOR('M', 5, struct mc_stats)
#define MC_WAIT     _IOR('M', 6, struct mc_task)
#define MC_COMPLETE _IOW('M', 7, struct mc_completion)
#define MC_READ_CLOCK _IOR('M', 8, struct mc_wall)

/* /dev/mcps on ARM. DETACH is refused while PL owns the memory. */
#define MC_DETACH   _IO('M', 16)
#define MC_SIZE     _IOR('M', 17, __u32)
#define MC_BARRIER  _IO('M', 18)
#define MC_KICK     _IO('M', 19)
#define MC_RAM_MIB  _IOR('M', 20, __u32)
#define MC_CAPS     _IOR('M', 21, __u32)
#define MC_ARM_IRQ  _IOW('M', 22, __u32)
#define MC_ARM_WAIT _IOW('M', 23, __u32)
#define MC_CAP_KICK 1U
#define MC_CAP_FABRIC 2U
#define MC_CAP_WIDE_RAM 4U
#endif
