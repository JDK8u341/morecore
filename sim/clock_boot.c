// SPDX-License-Identifier: Apache-2.0
// Drive the production boot() and sync command with a synthetic controller.
// All time changes, state-file writes and device access are captured in RAM.
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/rtc.h>
#include <stdbool.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "../sw/mc_platform.h"

#ifdef NDEBUG
#error "Assertions are required for the boot clock test"
#endif

static struct mc_wall samples[3];
static int64_t delay[3], elapsed, written;
static int nread, rtc_opens, sets;
static bool has_ps, initialized, unsynced;
static char state[64];

static int fake_open(const char *path, int flags, ...)
{
    if (!strcmp(path, "/run/mc-unsynced")) {
        assert(flags & O_WRONLY);
        unsynced = true;
        return 500;
    }
    assert(flags == (O_RDONLY | O_CLOEXEC));
    if (!strcmp(path, "/dev/rtc0")) {
        rtc_opens++;
        errno = ENODEV;
        return -1;
    }
    assert(!strcmp(path, "/dev/mcshm"));
    return has_ps ? 501 : -1;
}

static int fake_ioctl(int fd, unsigned long op, void *target)
{
    assert(fd == 501 && op == MC_READ_CLOCK && nread < 3);
    *(struct mc_wall *)target = samples[nread];
    elapsed += delay[nread++];
    return 0;
}

static int fake_gettime(clockid_t id, struct timespec *ts)
{
    int64_t value = id == CLOCK_MONOTONIC ? elapsed : 0;
    *ts = (struct timespec){value/1000000000, value%1000000000};
    return 0;
}

static int fake_settime(clockid_t id, const struct timespec *ts)
{
    assert(id == CLOCK_REALTIME && ts->tv_nsec >= 0 && ts->tv_nsec < 1000000000);
    written = ts->tv_sec*1000000000LL + ts->tv_nsec;
    sets++;
    return 0;
}

static int fake_access(const char *path, int mode)
{
    assert(!strcmp(path, "/run/mc-clock") && mode == F_OK);
    return initialized ? 0 : -1;
}

static int fake_record(int fd, const char *fmt, ...)
{
    assert(fd == 502);
    va_list ap;
    va_start(ap,fmt);
    int rc = vsnprintf(state,sizeof(state),fmt,ap);
    va_end(ap);
    return rc;
}

static int fake_unlink(const char *path)
{
    assert(!strcmp(path, "/run/mc-unsynced"));
    unsynced = false;
    return 0;
}

static int fake_rename(const char *path, const char *dst)
{
    assert(!strcmp(path, "/run/mc-clock.XXXXXX") && !strcmp(dst, "/run/mc-clock"));
    initialized = true;
    return 0;
}

static FILE *fake_fopen(const char *path, const char *mode)
{
    // The test uses the same fixed image lower bound as the 1.0.0 build.
    static char epoch_text[] = "1797379200\n";
    assert(!strcmp(path, "/etc/morecore-epoch") && !strcmp(mode, "r"));
    return fmemopen(epoch_text, sizeof(epoch_text)-1, "r");
}

static int fake_close(int fd)
{
    assert(fd >= 500 && fd <= 502);
    return 0;
}

#define open fake_open
#define ioctl fake_ioctl
#define clock_gettime fake_gettime
#define clock_settime fake_settime
#define access fake_access
#define dprintf fake_record
#define unlink fake_unlink
#define rename fake_rename
#define mkstemp(path) 502
#define close fake_close
#define fopen fake_fopen
#define main mcclock_entry
#include "../sw/mcclock.c"
#undef main

static void reset(void)
{
    elapsed = written = sets = nread = rtc_opens = 0;
    has_ps = true;
    initialized = false;
    unsynced = true;
    state[0] = 0;
    for (int i=0; i<3; i++) {
        samples[i] = (struct mc_wall){1850000000U+i, 999900000U, MC_WALL_LIVE|MC_WALL_SYNC};
        delay[i] = (int64_t[]){12000000,2000000,8000000}[i];
    }
}

static void expect_boot(const char *result, bool trusted, int count)
{
    assert(!boot());
    assert(sets == 1 && initialized && nread == count);
    assert(unsynced == !trusted && !strcmp(state, result));
    assert(rtc_opens == (trusted ? 0 : 1));
}

int main(void)
{
    char *args[] = {"mcclock","sync",NULL};
    reset();
    expect_boot("PS\n",true,3);
    // t=13 ms is the midpoint of the shortest round trip. Apply at t=22 ms.
    assert(written == 1850000002LL*NS + 8900000);
    assert(boot() == 1 && sets == 1 && !rtc_opens);
    reset();
    has_ps = false;
    expect_boot("image (unsynced)\n",false,0);
    assert(written == 1797379200LL*NS);
    reset();
    for (int i=0; i<3; i++) samples[i].nsec = NS;
    expect_boot("image (unsynced)\n",false,3);
    reset();
    for (int i=0; i<3; i++) samples[i].sec = 1797379199;
    expect_boot("image (unsynced)\n",false,3);
    reset();
    for (int i=0; i<3; i++) delay[i] = NS/4 + 1;
    expect_boot("image (unsynced)\n",false,3);
    reset();
    delay[0] = delay[1] = delay[2] = NS/4;
    expect_boot("PS\n",true,3);
    reset();
    samples[0].flags = MC_WALL_SYNC;
    expect_boot("PS boot (unsynced)\n",false,1);
    reset();
    for (int i=0; i<3; i++) samples[i].flags = MC_WALL_LIVE;
    expect_boot("PS (unsynced)\n",false,3);
    nread = 0;
    assert(mcclock_entry(2,args)==1 && sets==1 && unsynced);
    nread = 0;
    for (int i=0; i<3; i++) samples[i].flags |= MC_WALL_SYNC;
    assert(!mcclock_entry(2,args) && sets==2 && !unsynced && !strcmp(state,"PS\n"));
    assert(rtc_opens == 1);
    puts("PASS PS boot bypass, midpoint and carry, repeated boot, missing/invalid/delayed samples, resync");
    return 0;
}
