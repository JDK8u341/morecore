/* SPDX-License-Identifier: BSD-2-Clause
 * OpenSBI test fixture only. Model on-wire PCF8563 register transactions
 * at 0x51, including register pointers, repeated START and the ninth bit.
 * The fixture has a fixed date and advances seconds and minutes for the
 * duration of a test. It is not shipped in either Linux image. */
#include <sbi/sbi_timer.h>
#include <libfdt.h>
#include <sbi_utils/fdt/fdt_helper.h>

static unsigned char mc_bcd_tick(unsigned char v)
{
    return ((v & 15) == 9) ? v + 7 : v + 1;
}

static unsigned long mc_rtc_model(unsigned long cmd)
{
    static unsigned char regs[16] = {
        0, 0, 0x05, 0x20, 0x12, 0x29, 0x02, 0x02, 0x28
    };
    static unsigned int tick;
    static unsigned int prev = 3, release = 1;
    static unsigned int addr, active, reading, ptr, subaddr, byte, bits, ack;
    static unsigned int mode;
    unsigned int bus = cmd & 3, old = prev & (2 | release);
    if (!mode) {
        const fdt32_t *value = fdt_getprop(fdt_get_address(), 0, "test,rtc-mode", NULL);
        mode = value ? fdt32_to_cpu(*value) : 1;
        if (mode == 2) regs[2] |= 0x80; /* voltage low */
        if (mode == 3) regs[0] |= 0x20; /* oscillator stopped */
    }
    if (mode == 4) return 1; /* SCL stuck low */
    if (mode == 5) return 3; /* bus released, no ACK */
    if (!cmd) return old;
    if ((prev & bus & 2) && ((prev ^ bus) & 1)) {
        active = !(bus & 1);
        addr = 1;
        reading = bits = byte = ack = 0;
        release = 1;
    } else if (active && !(prev & 2) && (bus & 2)) {
        if (bits < 8) {
            byte = (byte << 1) | (bus & 1);
            ++bits;
        } else {
            bits = 9;
            if (reading && (bus & 1)) active = 0;
        }
    } else if (active && (prev & 2) && !(bus & 2)) {
        if (bits == 8) {
            release = 1;
            if (addr) {
                ack = (byte >> 1) == 0x51;
                release = !ack;
            } else if (!reading && ack) {
                if (subaddr) {
                    ptr = byte & 15;
                    subaddr = 0;
                } else {
                    regs[ptr] = byte;
                    if (ptr == 2) tick = (unsigned int)sbi_timer_value();
                    ptr = (ptr + 1) & 15;
                }
                release = 0;
            }
        } else {
            if (bits == 9) {
                if (addr) {
                    addr = 0;
                    reading = ack && (byte & 1);
                    subaddr = !reading;
                    if (reading) {
                        unsigned int now = (unsigned int)sbi_timer_value();
                        while (!(regs[0] & 0x20) && (unsigned int)(now - tick) >= 10000000) {
                            tick += 10000000;
                            regs[2] = (regs[2] & 0x80) | mc_bcd_tick(regs[2] & 0x7f);
                            if ((regs[2] & 0x7f) == 0x60) {
                                regs[2] &= 0x80;
                                regs[3] = mc_bcd_tick(regs[3]);
                                if (regs[3] == 0x60) regs[3] = 0;
                            }
                        }
                    }
                } else if (reading) {
                    ptr = (ptr + 1) & 15;
                }
                bits = byte = 0;
            }
            release = !reading || ((regs[ptr] >> (7-bits)) & 1);
        }
    }
    prev = bus;
    return old;
}
