// SPDX-License-Identifier: Apache-2.0
// Measure one complete command, including all its synchronous children.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void tick(int sig) { (void)sig; }
static int64_t stamp(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) { perror("clock_gettime"); exit(125); }
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}
static int64_t cpu_us(struct timeval tv) {
    return (int64_t)tv.tv_sec * 1000000 + tv.tv_usec;
}
static long available(void) {
    FILE *f = fopen("/proc/meminfo", "r");
    long x = -1;
    char line[160];
    if (!f) return -1;
    while (fgets(line, sizeof(line), f))
        if (sscanf(line, "MemAvailable: %ld", &x) == 1) break;
    fclose(f);
    return x;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr,"usage: wall tag command [arg ...]\n"); return 2; }
    struct sigaction action = { .sa_handler = tick };
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGALRM, &action, NULL)) { perror("sigaction"); return 125; }
    struct rusage ru;
    long first = available(), low = first;
    int64_t begin = stamp();
    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 125; }
    if (pid == 0) {
        execvp(argv[2], &argv[2]);
        perror(argv[2]); _exit(127);
    }
    const struct itimerval timer = { {0, 250000}, {0, 250000} }, off = { {0,0},{0,0} };
    int status, sampling = !setitimer(ITIMER_REAL, &timer, NULL);
    int samples = 1;
    while (wait4(pid, &status, 0, &ru) < 0) {
        if (errno != EINTR) { perror("wait4"); return 125; }
        long a = available();
        if (a >= 0 && (low < 0 || a < low)) low = a;
        ++samples;
    }
    int64_t elapsed = stamp() - begin;
    if (sampling) setitimer(ITIMER_REAL, &off, NULL);
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    printf("WALL tag=%s elapsed_us=%" PRId64 " user_us=%" PRId64 " sys_us=%" PRId64
           " maxrss_kib=%ld start_kib=%ld min_kib=%ld end_kib=%ld samples=%d"
           " minor_faults=%ld major_faults=%ld voluntary=%ld involuntary=%ld status=%d\n",
           argv[1], elapsed, cpu_us(ru.ru_utime), cpu_us(ru.ru_stime),
           ru.ru_maxrss, first, low, available(), samples, ru.ru_minflt, ru.ru_majflt,
           ru.ru_nvcsw, ru.ru_nivcsw, code);
    return code;
}
