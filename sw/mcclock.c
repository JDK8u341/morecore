// SPDX-License-Identifier: Apache-2.0
// Read UTC from local Linux RTCs or the optional boot controller. Nothing
// here services ticks or timers. Those always come from the PL timebase.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/rtc.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"

#define NS 1000000000LL
#define RTC_PATH "/dev/rtc0"
#define STATE "/run/mc-clock"
#define UNSYNCED "/run/mc-unsynced"

struct sample {
    int64_t stamp, taken;
    const char *source;
    bool trusted;
};

static int64_t nanos(clockid_t clock)
{
    struct timespec ts;
    if (clock_gettime(clock, &ts)) {
        perror("clock_gettime");
        exit(1);
    }
    return ts.tv_sec * NS + ts.tv_nsec;
}

static void display(const char *name, int64_t stamp)
{
    time_t sec = stamp / NS;
    char date[40];
    struct tm tm;
    if (!gmtime_r(&sec, &tm) || !strftime(date, sizeof(date), "%F %T", &tm))
        return;
    printf("%-10s %s.%03d UTC\n", name, date, (int)(stamp / 1000000 % 1000));
}

static int64_t epoch(void)
{
    int64_t sec = 0;
    FILE *file = fopen("/etc/morecore-epoch", "r");
    if (file) {
        if (fscanf(file, "%" SCNd64, &sec) != 1 || sec < 0 || sec > INT32_MAX)
            sec = 0;
        fclose(file);
    }
    return sec * NS;
}

static bool plausible(int64_t stamp)
{
    return stamp >= 946684800LL * NS && stamp >= epoch() &&
           stamp < 4102444800LL * NS;
}

static int record(const char *source, bool trusted)
{
    char path[] = STATE ".XXXXXX";
    int fd = mkstemp(path);
    if (fd < 0)
        return -1;
    int rc = dprintf(fd, "%s%s\n", source, trusted ? "" : " (unsynced)");
    if (close(fd) || rc < 0 || rename(path, STATE)) {
        unlink(path);
        return -1;
    }
    if (trusted)
        return unlink(UNSYNCED) && errno != ENOENT ? -1 : 0;
    fd = open(UNSYNCED, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    return fd < 0 ? -1 : close(fd);
}

static int apply(struct sample s)
{
    int64_t stamp = s.stamp + (nanos(CLOCK_MONOTONIC) - s.taken);
    struct timespec ts = { .tv_sec = stamp / NS, .tv_nsec = stamp % NS };
    if (clock_settime(CLOCK_REALTIME, &ts) || record(s.source, s.trusted)) {
        perror("mcclock");
        return 1;
    }
    printf("Clock source %s%s\n", s.source, s.trusted ? "" : " (unsynced)");
    display("System", stamp);
    return 0;
}

static int64_t calendar(const struct tm *date)
{
    struct tm tm = *date;
    if (tm.tm_year < 100 || tm.tm_year > 199)
        return 0;
    time_t sec = timegm(&tm);
    if (date->tm_year != tm.tm_year || date->tm_mon != tm.tm_mon ||
        date->tm_mday != tm.tm_mday || date->tm_hour != tm.tm_hour ||
        date->tm_min != tm.tm_min || date->tm_sec != tm.tm_sec)
        return 0;
    return sec * NS;
}

static int64_t read_rtc(int fd)
{
    struct rtc_time r;
    if (ioctl(fd, RTC_RD_TIME, &r))
        return 0;
    struct tm date = { .tm_year = r.tm_year, .tm_mon = r.tm_mon, .tm_mday = r.tm_mday,
                       .tm_hour = r.tm_hour, .tm_min = r.tm_min, .tm_sec = r.tm_sec };
    return calendar(&date);
}

/* PCF8563 has whole seconds and its STOP bit is not checked by all
 * rtc-pcf8563 versions. Confirm a one-second edge before trusting it.
 * Short reads used by "status" never wait for a tick. */
static struct sample rtc_sample(bool edge, bool *lost)
{
    struct sample s = {0};
    int fd = open(RTC_PATH, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return s;
    unsigned int flags = 0;
    if (!ioctl(fd, RTC_VL_READ, &flags) && (flags & RTC_VL_DATA_INVALID)) {
        *lost = true;
        goto done;
    }
    int64_t first = read_rtc(fd);
    if (!first)
        goto done;
    if (!edge) {
        s.stamp = first;
        goto done;
    }
    int64_t last = nanos(CLOCK_MONOTONIC), start = last;
    while (last - start <= 1250000000) {
        usleep(25000);
        int64_t next = read_rtc(fd);
        int64_t now = nanos(CLOCK_MONOTONIC);
        if (next != first) {
            if (next == first + NS && now - last <= 250000000)
                s = (struct sample){ next, last + (now-last)/2, "RTC", true };
            break;
        }
        last = now;
    }
    if (!s.stamp)
        fputs("RTC did not advance reliably\n", stderr);
done:
    close(fd);
    return s;
}

static int save_rtc(void)
{
    int64_t stamp = nanos(CLOCK_REALTIME);
    if (!plausible(stamp)) {
        fputs("Refusing invalid system time\n", stderr);
        return 1;
    }
    int fd = open(RTC_PATH, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        perror(RTC_PATH);
        return 1;
    }
    time_t sec = (stamp + NS/2) / NS;
    struct tm t;
    if (!gmtime_r(&sec, &t) || t.tm_year > 199) {
        close(fd);
        return 1;
    }
    struct rtc_time r = { .tm_year = t.tm_year, .tm_mon = t.tm_mon, .tm_mday = t.tm_mday,
                          .tm_hour = t.tm_hour, .tm_min = t.tm_min, .tm_sec = t.tm_sec,
                          .tm_wday = t.tm_wday };
    int rc = ioctl(fd, RTC_SET_TIME, &r);
    if (rc)
        perror("RTC_SET_TIME");
    close(fd);
    if (rc)
        return 1;
    bool lost = false;
    struct sample verify = rtc_sample(true, &lost);
    if (!verify.stamp || llabs(verify.stamp + nanos(CLOCK_MONOTONIC) -
                                verify.taken - nanos(CLOCK_REALTIME)) > NS*2) {
        fputs("RTC readback or tick verification failed\n", stderr);
        return 1;
    }
    display("RTC saved", verify.stamp);
    return 0;
}

static struct sample controller(void)
{
    struct sample best = {0};
    int fd = open("/dev/mcshm", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return best;
    int64_t limit = NS/4;
    for (int i = 0; i < 3; ++i) {
        struct mc_wall w = {0};
        int64_t start = nanos(CLOCK_MONOTONIC);
        if (ioctl(fd, MC_READ_CLOCK, &w))
            break;
        int64_t delay = nanos(CLOCK_MONOTONIC) - start;
        int64_t stamp = w.sec * NS + w.nsec;
        if (w.nsec >= NS || !plausible(stamp) || delay > limit)
            continue;
        limit = delay;
        bool live = (w.flags & MC_WALL_LIVE) != 0;
        bool sync = live && (w.flags & MC_WALL_SYNC);
        best = (struct sample){ stamp, start + delay/2, live ? "PS" : "PS boot", sync };
        if (!live)
            break;
    }
    close(fd);
    return best;
}

static struct sample choose(struct sample rtc, struct sample ps,
                            struct sample current, struct sample image)
{
    if (ps.trusted && plausible(ps.stamp)) return ps;
    if (rtc.trusted && plausible(rtc.stamp)) return rtc;
    if (plausible(current.stamp)) return current;
    if (plausible(ps.stamp)) return ps;
    return image;
}

static int boot(void)
{
    if (!access(STATE, F_OK)) {
        fputs("Clock already initialized\n", stderr);
        return 1;
    }
    struct sample ps = controller();
    /* A live, synchronized controller is sufficient. Do not touch a
     * battery-backed device (including a voltage-invalid one) on this path. */
    if (ps.trusted)
        return apply(ps);
    bool lost = false;
    struct sample rtc = rtc_sample(true, &lost);
    struct sample current = { nanos(CLOCK_REALTIME), nanos(CLOCK_MONOTONIC), "kernel", false };
    struct sample image = { epoch(), 0, "image", false };
    if (lost)
        puts("RTC low voltage, ignoring previous date");
    return apply(choose(rtc, ps, current, image));
}

static int status(void)
{
    char source[64] = "unknown";
    FILE *f = fopen(STATE, "r");
    if (f) {
        if (fgets(source, sizeof(source), f))
            source[strcspn(source, "\n")] = 0;
        fclose(f);
    }
    display("System", nanos(CLOCK_REALTIME));
    printf("Source     %s\n", source);
    bool lost = false;
    struct sample rtc = rtc_sample(false, &lost);
    if (rtc.stamp)
        display("RTC", rtc.stamp);
    else
        printf("RTC        %s\n", lost ? "low voltage, invalid date" : "unavailable");
    f = fopen("/sys/devices/system/clocksource/clocksource0/current_clocksource", "r");
    if (f) {
        char clock[80];
        if (fgets(clock, sizeof(clock), f)) printf("Timebase   %s", clock);
        fclose(f);
    }
    return 0;
}

static int hwclock(int argc, char **argv)
{
    int c, op = 0;
    while ((c = getopt(argc, argv, "ursw")) != -1) {
        if (c == 'u') continue;
        if (op || c == '?') return 2;
        op = c;
    }
    if (optind != argc) return 2;
    if (op == 'w') return save_rtc();
    bool lost = false;
    struct sample rtc = rtc_sample(op == 's', &lost);
    if (!rtc.stamp || (op == 's' && !plausible(rtc.stamp))) {
        fputs(lost ? "RTC low voltage\n" : "RTC unavailable or invalid\n", stderr);
        return 1;
    }
    if (op == 's') return apply(rtc);
    display("RTC", rtc.stamp);
    return 0;
}

static int ntp(const char *peer)
{
    if (!peer[0] || peer[0] == '-') return 2;
    pid_t pid = fork();
    if (pid < 0) return 1;
    if (!pid) {
        execl("/bin/ntpd", "ntpd", "-nq", "-p", peer, (char *)NULL);
        _exit(127);
    }
    int rc;
    while (waitpid(pid, &rc, 0) < 0) if (errno != EINTR) return 1;
    if (!WIFEXITED(rc) || WEXITSTATUS(rc) || !plausible(nanos(CLOCK_REALTIME))) {
        fputs("NTP synchronization failed\n", stderr);
        return 1;
    }
    if (record("NTP", true)) return 1;
    return status();
}

int main(int argc, char **argv)
{
    const char *prog = strrchr(argv[0], '/');
    if (!strcmp(prog ? prog+1 : argv[0], "hwclock")) return hwclock(argc, argv);
    if (argc == 1 || (argc == 2 && !strcmp(argv[1], "status"))) return status();
    if (argc == 2 && !strcmp(argv[1], "boot")) return boot();
    if (argc == 2 && !strcmp(argv[1], "save")) {
        if (access(STATE, F_OK) || !access(UNSYNCED, F_OK)) {
            fputs("Set or synchronize the clock first\n", stderr);
            return 1;
        }
        return save_rtc();
    }
    if (argc == 2 && !strcmp(argv[1], "sync")) {
        struct sample ps = controller();
        if (ps.trusted) return apply(ps);
        fputs("No synchronized PS sample\n", stderr);
        return 1;
    }
    if (argc == 3 && !strcmp(argv[1], "ntp")) return ntp(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "set")) {
        struct tm tm = {0};
        char *end = strptime(argv[2], "%Y-%m-%dT%H:%M:%SZ", &tm);
        int64_t stamp = end && !*end && strlen(argv[2]) == 20 ? calendar(&tm) : 0;
        if (plausible(stamp))
            return apply((struct sample){ stamp, nanos(CLOCK_MONOTONIC), "manual", true });
    }
    puts("mcclock [status | sync | ntp SERVER | set YYYY-MM-DDTHH:MM:SSZ | save]\n"
         "hwclock [-u] [-r | -s | -w]   UTC only, /dev/rtc0");
    return argc == 2 && !strcmp(argv[1], "--help") ? 0 : 2;
}
