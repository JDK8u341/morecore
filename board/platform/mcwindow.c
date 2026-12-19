// SPDX-License-Identifier: GPL-2.0
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include "mc_platform.h"

static void fail(const char *what) { perror(what); exit(1); }

int main(int argc, char **argv)
{
    int fd;
    uint32_t bytes, normal, *v;
    if (argc != 2) {
        fprintf(stderr, "usage: mcwindow size|detach|prepare|reply\n");
        return 2;
    }
    fd = open("/dev/mcps", O_RDWR | O_CLOEXEC);
    if (fd < 0) fail("mcps");
    if (!strcmp(argv[1], "detach")) {
        if (ioctl(fd, MC_DETACH)) fail("detach (stop PL before releasing)");
        return 0;
    }
    if (ioctl(fd, MC_SIZE, &bytes)) fail("size");
    if (!strcmp(argv[1], "size")) {
        printf("%u\n", bytes / MC_MIB);
        return 0;
    }
    if (bytes != MC_MIB) {
        fprintf(stderr, "standalone check requires the 1 MiB test profile\n");
        return 2;
    }
    v = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (v == MAP_FAILED) fail("mmap");
    if (!strcmp(argv[1], "prepare")) {
        if (ioctl(fd, MC_RAM_MIB, &normal)) fail("ordinary memory size");
        memset(v, 0, bytes);
        v[1024] = normal; /* hp0.S exercises both banks on the 512 MiB profile. */
        for (unsigned i = 0; i < 1024; ++i)
            v[i] = (MC_PL_BASE + i * 4) ^ 0x2341abcd;
    } else if (!strcmp(argv[1], "reply")) {
        __sync_synchronize();
        for (unsigned i = 0; i < 1024; ++i)
            if (v[i] != ((MC_PL_BASE + i * 4) ^ 0x7528eb15)) {
                fprintf(stderr, "HP0 stale word %u: %08x\n", i, v[i]);
                return 1;
            }
        if (v[bytes / 4 - 1] != 0x156a34ed) {
            fprintf(stderr, "HP0 final word failed\n");
            return 1;
        }
        for (unsigned i = 0; i < 1024; ++i)
            v[i] = (MC_PL_BASE + i * 4) ^ 0x80ad14e2;
    } else return 2;
    __sync_synchronize();
    munmap(v, bytes);
    close(fd);
    return 0;
}
