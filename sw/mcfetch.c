// SPDX-License-Identifier: Apache-2.0
// Native MoreCore OS status display, also installed as "neofetch".
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <fcntl.h>
#include <linux/magic.h>
#include <net/if.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/vfs.h>
#include <sys/statvfs.h>
#include <sys/sysinfo.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include "mc_logo.h"
#include "mc_platform.h"

static int color, compact, row;
static const char *ink(char ch)
{
    switch (ch) {
    case 'C': return "\033[38;5;43m";
    case 'M': return "\033[38;5;111m";
    case 'o': return "\033[38;5;215m";
    default:  return "\033[0m";
    }
}
static void draw(int y)
{
    char prev = '.';
    for (int x=0; x<MC_LOGO_COLS; ++x) {
        char c = logo[y][x];
        if (color && c != prev) fputs(ink(c), stdout);
        fputs(c == '.' ? "  " : color ? "██" : c == 'o' ? "++" : "##", stdout);
        prev = c;
    }
    if (color) fputs(ink(0), stdout);
}

static void line(const char *label, const char *fmt, ...)
{
    va_list ap;
    if (!compact) {
        if (row < MC_LOGO_ROWS) draw(row++);
        else printf("%*s", MC_LOGO_COLS*2, "");
        fputs("   ", stdout);
    }
    if (color) fputs(ink('C'), stdout);
    if (label) printf("%-9s", label);
    if (label && color) fputs(ink(0), stdout);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    if (color) fputs(ink(0), stdout);
    putchar('\n');
}

static void read_field(const char *path, const char *prefix, char *out, size_t size)
{
    FILE *fp = fopen(path, "r");
    char buf[256];
    if (!fp) return;
    while (fgets(buf, sizeof(buf), fp)) {
        if (strncmp(buf, prefix, strlen(prefix))) continue;
        char *s = buf + strlen(prefix);
        s += strspn(s," \t\"");
        size_t n = strcspn(s,"\"\n");
        if (n >= size) n=size-1;
        memcpy(out, s, n);
        out[n]=0;
        break;
    }
    fclose(fp);
}

int main(int argc, char **argv)
{
    struct utsname un;
    struct sysinfo si;
    struct mc_stats st = {0};
    struct statvfs disk;
    struct winsize win;
    char os[48]="MoreCore OS", model[80]="RISC-V", avail[32]="0", lan[32]="offline";
    unsigned hz=0;
    int only_logo = 0;
    color = isatty(1) && !getenv("NO_COLOR") && (!getenv("TERM") || strcmp(getenv("TERM"),"dumb"));
    compact = !ioctl(1,TIOCGWINSZ,&win) && win.ws_col && win.ws_col < 76;
    for (int i=1; i<argc; ++i) {
        if (!strcmp(argv[i],"--logo")) only_logo=1;
        else if (!strcmp(argv[i],"--no-color")) color=0;
        else if (!strcmp(argv[i],"--color")) color=1;
        else if (!strcmp(argv[i],"--compact")) compact=1;
        else {
            puts("mcfetch [--logo] [--compact] [--color|--no-color]");
            return strcmp(argv[i],"--help") != 0;
        }
    }
    if (only_logo) {
        for (int i=0;i<MC_LOGO_ROWS;i++) { draw(i); putchar('\n'); }
        return 0;
    }
    if (uname(&un) || sysinfo(&si)) return 1;
    read_field("/etc/os-release","PRETTY_NAME=",os,sizeof(os));
    read_field("/proc/device-tree/model","",model,sizeof(model));
    /* The DT model also describes the CPU, shown separately below. */
    char *cores = strstr(model, " PL ");
    if (cores) cores[3] = 0;
    read_field("/proc/meminfo","MemAvailable:",avail,sizeof(avail));
    int fd=open("/dev/mcshm",O_RDONLY);
    int shared = fd >= 0 && !ioctl(fd,MC_STATS,&st);
    if (fd >= 0) close(fd);
    fd=open("/proc/device-tree/cpus/timebase-frequency",O_RDONLY);
    if (fd >= 0) {
        if (read(fd,&hz,sizeof(hz)) == sizeof(hz)) hz = ntohl(hz);
        close(fd);
    }
    fd=socket(AF_INET,SOCK_DGRAM,0);
    if (fd>=0) {
        struct ifreq ifr = { .ifr_name="eth0" };
        if (!ioctl(fd,SIOCGIFADDR,&ifr))
            inet_ntop(AF_INET,ifr.ifr_addr.sa_data+2,lan,sizeof(lan));
        else if (if_nametoindex("mc0"))
            strcpy(lan,"private");
        close(fd);
    }
    unsigned long total=(unsigned long long)si.totalram*si.mem_unit/MC_MIB;
    line(NULL,"root@%s",un.nodename);
    line(NULL,"--------------------------");
    line("OS","%s",os);
    line("Board","%s",model);
    line("Kernel","Linux %s",un.release);
    unsigned online = 0;
    FILE *cpus = fopen("/proc/cpuinfo", "r");
    if (cpus) {
        char record[160];
        while (fgets(record,sizeof(record),cpus))
            if (!strncmp(record,"processor",9)) ++online;
        fclose(cpus);
    }
    if (!online) online = sysconf(_SC_NPROCESSORS_ONLN);
    line("CPU","%u x RV32IMAFD @ %.3f MHz",online,hz/1.0e6);
    line("Uptime","%ldh %ldm %lds",si.uptime/3600,si.uptime/60%60,si.uptime%60);
    char source[40]="unknown", when[32]="unavailable";
    time_t now = time(NULL);
    struct tm utc;
    read_field("/run/mc-clock","",source,sizeof(source));
    if (gmtime_r(&now,&utc))
        strftime(when,sizeof(when),"%F %T UTC",&utc);
    line("Clock","%s",when);
    line("Source","%s",source);
    line("Memory","%lu / %lu MiB available",strtoul(avail,NULL,10)/1024,total);
    if (shared) {
        line("Backing","256 MiB PL + %u MiB PS",st.ram_mib);
        line("Shared","%u MiB free / %u MiB HP0",st.free_bytes/MC_MIB,st.shared_bytes/MC_MIB);
    } else {
        line("Backing","Local DDR");
        line("Shared","offline");
    }
    const char *medium = st.features & MC_F_SD ? "SD card" :
                         st.features & MC_F_EMMC ? "eMMC" : "Storage";
    struct statfs root;
    if (!statvfs("/persist",&disk) && !access("/persist/root",F_OK)) {
        int overlay = !statfs("/", &root) && (unsigned)root.f_type == OVERLAYFS_SUPER_MAGIC;
        line("Root","%s",overlay ? "Persistent (OverlayFS)" : "Volatile");
        line(medium,"%llu / %llu MiB free%s",(unsigned long long)disk.f_bavail*disk.f_frsize/MC_MIB,
             (unsigned long long)disk.f_blocks*disk.f_frsize/MC_MIB,
             overlay ? " (shared)" : " on /persist");
    } else line("Root","Volatile (RAM)");
    char name[64] = "";
    read_field("/run/mcname.log","morecore.local ",name,sizeof(name));
    line("Network","%s%s",lan,!strcmp(name,lan) ? " / morecore.local" : "");
    return 0;
}
