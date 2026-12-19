// SPDX-License-Identifier: Apache-2.0
// Read-only UTC comparison. No clock_settime(), RTC access or network calls.
#define _GNU_SOURCE
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"

static int64_t ns(clockid_t id)
{
    struct timespec t;
    if (clock_gettime(id, &t)) {
        perror("clock_gettime");
        exit(1);
    }
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

int main(void)
{
    int fd = open("/dev/mcshm", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        perror("open mcshm");
        return 1;
    }
    int64_t best = INT64_MAX, delta = 0;
    for (int i = 1; i <= 31; i++) {
        struct mc_wall w = {0};
        int64_t t0 = ns(CLOCK_MONOTONIC);
        int64_t start = ns(CLOCK_REALTIME);
        if (ioctl(fd, MC_READ_CLOCK, &w)) {
            perror("MC_READ_CLOCK");
            return 1;
        }
        int64_t stop = ns(CLOCK_REALTIME);
        int64_t elapsed = ns(CLOCK_MONOTONIC) - t0;
        int64_t span = stop - start;
        if (w.flags != (MC_WALL_LIVE | MC_WALL_SYNC) || w.nsec >= 1000000000U ||
            span <= 0 || span > 250000000 || llabs(elapsed-span) > 1000000) {
            fputs("Invalid PS sample, delayed response or local clock step\n", stderr);
            return 1;
        }
        int64_t ps = (int64_t)w.sec * 1000000000 + w.nsec;
        int64_t offset = start + span/2 - ps;
        if (span < best) {
            best = span;
            delta = offset;
        }
        printf("sample=%d span_ns=%" PRId64 " pl_minus_ps_ns=%" PRId64 "\n",
               i, span, offset);
    }
    close(fd);
    printf("best_span_ns=%" PRId64 " pl_minus_ps_ns=%" PRId64 "\n", best, delta);
    return llabs(delta) <= 2000000000LL + best/2 ? 0 : 1;
}
