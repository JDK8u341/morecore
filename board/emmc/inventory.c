// SPDX-License-Identifier: GPL-2.0-or-later
// Optional, second-stage inspection of the two pre-existing AC850 partitions.
// No shell, network, executable from media, journal playback or media writes.
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#define MIB (1024u * 1024u)
#define DISK "/dev/mmcblk0"
#define SYS "/sys/class/block/mmcblk0"
#define FLAGS (MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_NOATIME)

static int read_text(const char *path, char *out, size_t n)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    ssize_t got = read(fd, out, n-1);
    close(fd);
    if (got < 1) return -1;
    out[got] = 0;
    return 0;
}

static int protect(const char *suffix, uint64_t expected)
{
    char path[80], text[64];
    snprintf(path, sizeof(path), SYS "%s/dev", suffix);
    unsigned ma, mi;
    if (read_text(path, text, sizeof(text)) || sscanf(text, "%u:%u", &ma, &mi) != 2 || ma != 179)
        return -1;
    snprintf(path, sizeof(path), DISK "%s", suffix);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    struct stat st;
    uint64_t bytes;
    int ro = 1;
    int bad = fstat(fd, &st) || !S_ISBLK(st.st_mode) || st.st_rdev != makedev(ma, mi) ||
        ioctl(fd, BLKGETSIZE64, &bytes) || bytes != expected ||
        ioctl(fd, BLKROSET, &ro) || ioctl(fd, BLKROGET, &ro) || !ro;
    close(fd);
    if (!bad) printf("%s read-only %" PRIu64 " MiB\n", path, bytes >> 20);
    return bad ? -1 : 0;
}

static void throughput(void)
{
    void *buffer = NULL;
    int fd = open(DISK, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_DIRECT);
    if (fd < 0 || posix_memalign(&buffer, 4096, MIB)) {
        if (fd >= 0) close(fd);
        return;
    }
    for (unsigned run = 0; run < 3; run++) {
        struct timespec a, b;
        if (clock_gettime(CLOCK_MONOTONIC, &a)) break;
        for (unsigned i = 0; i < 32; i++) {
            off_t start = (off_t)(128 + run*2048 + i)*MIB;
            if (pread(fd, buffer, MIB, start) != MIB) {
                perror("sequential read");
                goto done;
            }
        }
        if (clock_gettime(CLOCK_MONOTONIC, &b)) break;
        double s = (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) * 1e-9;
        if (s > 0) printf("O_DIRECT offset=%u MiB size=32 MiB seconds=%.3f read=%.2f MiB/s\n",
                          128 + run*2048, s, 32.0/s);
    }
done:
    free(buffer);
    close(fd);
}

static void show_release(const char *path)
{
    char lines[4096];
    if (read_text(path, lines, sizeof(lines))) return;
    for (char *p = strtok(lines, "\r\n"); p; p = strtok(NULL, "\r\n")) {
        if (strncmp(p, "PRETTY_NAME=", 12) && strncmp(p, "VERSION_ID=", 11) &&
            strncmp(p, "ID=", 3) && strncmp(p, "VERSION_CODENAME=", 17)) continue;
        for (size_t i = 0; i < 128 && p[i]; i++)
            putchar((unsigned char)p[i] >= 32 && (unsigned char)p[i] <= 126 ? p[i] : '?');
        putchar('\n');
    }
}

static void report(const char *path)
{
    struct stat st;
    if (lstat(path, &st)) return;
    if (S_ISREG(st.st_mode)) printf("file %s bytes=%jd\n", path, (intmax_t)st.st_size);
    else if (S_ISDIR(st.st_mode)) printf("directory %s\n", path);
    else if (S_ISLNK(st.st_mode)) printf("link %s\n", path);
}

static int volume(const char *device, const char *type, const char *opts, const char *const *names)
{
    if (mount(device, "/mnt", type, FLAGS, opts)) {
        perror("mount read-only");
        return -1;
    }
    int result = -1;
    struct statvfs v;
    if (!statvfs("/mnt", &v) && (v.f_flag & ST_RDONLY) && !chdir("/mnt")) {
        printf("%s RO=1 total=%" PRIu64 " free=%" PRIu64 " available=%" PRIu64 " MiB\n", type,
               ((uint64_t)v.f_blocks*v.f_frsize)>>20, ((uint64_t)v.f_bfree*v.f_frsize)>>20,
               ((uint64_t)v.f_bavail*v.f_frsize)>>20);
        for (; *names; ++names) report(*names);
        if (!strcmp(type, "ext4")) {
            show_release("usr/lib/os-release");
            show_release("etc/os-release");
        }
        if (!chdir("/")) result = 0;
    }
    if (umount("/mnt")) return -1;
    return result;
}

static int inspect(void)
{
    static const char *const boot[] = {"BOOT.BIN", "image.ub", "boot.scr", "uEnv.txt", "u-boot.img",
        "uImage", "zImage", "devicetree.dtb", "system.dtb", "extlinux/extlinux.conf", "boot.py",
        "rootfs.cpio.gz", "morecore", NULL};
    static const char *const root[] = {"etc/os-release", "etc/fstab", "sbin/init", "usr/bin/python3",
        "usr/local/bin/bootpy.sh", "usr/local/bin/resizefs.sh", "usr/local/share/pynq-venv",
        "usr/local/lib/python3.8/dist-packages/pynq", "home/xilinx", "usr/local/bin/jupyter",
        "lib/modules/5.4.0-xilinx-v2020.2", "usr/bin/apt", "usr/bin/gcc", "usr/sbin/sshd",
        "usr/sbin/dropbear", "usr/lib/systemd/systemd", "boot", "boot/image.ub", "boot/boot.scr",
        "boot/extlinux/extlinux.conf", "morecore", "var/lib/morecore", NULL};
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NOEXEC, NULL) ||
        mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NOEXEC, NULL) ||
        mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID | MS_NOEXEC, NULL) ||
        (mkdir("/mnt", 0700) && errno != EEXIST)) return -1;
    for (int i = 0; i < 180 && access(DISK "p2", F_OK); ++i) usleep(100000);
    char kind[32], name[32];
    if (read_text(SYS "/device/type", kind, sizeof(kind)) || strcmp(kind, "MMC\n") ||
        read_text(SYS "/device/name", name, sizeof(name)) || strcmp(name, "88A398\n") ||
        access(SYS "boot0", F_OK) || access(SYS "boot1", F_OK) || !access(SYS "p3", F_OK) ||
        protect("", 7456ULL*MIB) || protect("p1", 100ULL*MIB) || protect("p2", 7355ULL*MIB)) {
        puts("Refusing unexpected media, capacity or partition layout.");
        return -1;
    }
    int a = volume(DISK "p1", "vfat", NULL, boot);
    int b = volume(DISK "p2", "ext4", "noload", root);
    if (!a && !b) throughput();
    return a || b;
}

int main(void)
{
    if (getpid() != 1) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    puts("AC850-CORE factory volume inspection. Read-only, journal replay disabled.");
    int bad = inspect();
    puts(bad ? "MC EMMC INVENTORY INCOMPLETE" : "MC EMMC INVENTORY PASS");
    puts("RAM only. No writes to media. Power off before restoring the SD card.");
    for (;;) pause();
}
