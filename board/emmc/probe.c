// SPDX-License-Identifier: GPL-2.0-or-later
// Minimal, read-only PID 1 for AC880 Pro / AC850-CORE. Never run this
// against a live root disk. There is no shell, network or mount of media.
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <blkid/blkid.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <linux/fs.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

static int line(const char *path, char *value, size_t n)
{
    FILE *fp = fopen(path, "r");
    if (!fp) return -1;
    int ok = fgets(value, n, fp) != NULL;
    fclose(fp);
    if (!ok) return -1;
    value[strcspn(value, "\r\n")] = 0;
    return 0;
}

static const char *tag(blkid_probe p, const char *key)
{
    const char *value;
    return blkid_probe_lookup_value(p, key, &value, NULL) ? "-" : value;
}

static int inspect(int fd, const char *name, uint64_t bytes)
{
    blkid_probe p = blkid_new_probe();
    if (!p || blkid_probe_set_device(p, fd, 0, 0) ||
        blkid_probe_enable_partitions(p, 1) || blkid_probe_enable_superblocks(p, 1) ||
        blkid_probe_set_superblocks_flags(p, BLKID_SUBLKS_TYPE)) {
        if (p) blkid_free_probe(p);
        return -1;
    }
    int rc = blkid_do_safeprobe(p);
    printf("%s bytes=%" PRIu64 " MiB=%" PRIu64 " table=%s fs=%s probe=%d\n",
           name, bytes, bytes >> 20, tag(p, "PTTYPE"), tag(p, "TYPE"), rc);
    blkid_free_probe(p);
    return rc < 0 ? -1 : 0;
}

static int device(const char *name, int partition)
{
    char path[128], text[80];
    struct stat st;
    unsigned ma, mi;
    snprintf(path, sizeof(path), "/sys/class/block/%s/dev", name);
    if (line(path, text, sizeof(text)) || sscanf(text, "%u:%u", &ma, &mi) != 2 || ma != 179)
        return -1;
    snprintf(path, sizeof(path), "/dev/%s", name);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    int result = -1, ro = 1;
    uint64_t size;
    if (fstat(fd, &st) || !S_ISBLK(st.st_mode) || st.st_rdev != makedev(ma, mi))
        goto out;
    // BLKROSET changes the Linux in-memory block policy only. Do not send
    // vendor commands, change eMMC write-protection registers or mount it.
    if (ioctl(fd, BLKROSET, &ro) || ioctl(fd, BLKROGET, &ro) || !ro ||
        ioctl(fd, BLKGETSIZE64, &size) || !size)
        goto out;
    printf("RO=1 ");
    result = inspect(fd, path, size);
    if (!partition && !result) {
        uint8_t page[4096];
        // Validate addressability without printing data, CID or filesystem IDs.
        for (int i = 0; i < 3; ++i) {
            if (size < sizeof(page)) { result = -1; break; }
            off_t off = (off_t)(((size - sizeof(page)) * i / 2) & ~4095ULL);
            if (pread(fd, page, sizeof(page), off) != (ssize_t)sizeof(page)) {
                result = -1;
                break;
            }
        }
        if (!result) puts("First, middle and last aligned pages readable.");
    }
out:
    close(fd);
    return result;
}

static int detect(void)
{
    char type[32], model[48], node[64];
    struct timespec delay = { .tv_nsec=100000000 };
    puts("MoreCore AC850-CORE RAM probe. No media mounts or data writes.");
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NOEXEC, NULL) ||
        mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NOEXEC, NULL) ||
        mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID | MS_NOEXEC, NULL)) {
        perror("virtual filesystem");
        return 1;
    }
    // This board has a single SDIO controller exposed to the two-way mux.
    const char *path = "/sys/class/block/mmcblk0/device/type";
    for (unsigned i = 0; i < 180 && access(path, F_OK); ++i) nanosleep(&delay, NULL);
    if (line(path, type, sizeof(type))) {
        puts("No mmcblk0. Check slot, switch and SDIO0 log.");
        return 1;
    }
    if (strcmp(type, "MMC") || access("/sys/class/block/mmcblk0boot0", F_OK) ||
        access("/sys/class/block/mmcblk0boot1", F_OK)) {
        printf("Refusing media type=%s or missing eMMC boot areas.\n", type);
        return 1;
    }
    if (line("/sys/class/block/mmcblk0/device/name", model, sizeof(model))) return 1;
    printf("type=MMC name=%.12s boot0/boot1 present\n", model);
    for (int i = 0; i < 30 && access("/dev/mmcblk0", F_OK); ++i) nanosleep(&delay, NULL);
    if (device("mmcblk0", 0)) return 1;
    int count = 0;
    for (unsigned i = 1; i <= 255; ++i) {
        char file[128];
        snprintf(node, sizeof(node), "mmcblk0p%u", i);
        snprintf(file, sizeof(file), "/sys/class/block/%s/partition", node);
        if (access(file, F_OK)) continue;
        if (device(node, 1)) return 1;
        count++;
    }
    printf("Partitions=%d. Unknown signatures do not imply empty storage.\n", count);
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (getpid() != 1) {
        // Allow fixture tests only on ordinary files, never a live block device.
        struct stat st;
        if (argc != 3 || strcmp(argv[1], "--fixture") || lstat(argv[2], &st) ||
            !S_ISREG(st.st_mode)) return 2;
        int fd = open(argv[2], O_RDONLY | O_NOFOLLOW);
        if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode)) return 2;
        int rc = inspect(fd, "fixture", st.st_size);
        close(fd);
        return rc ? 1 : 0;
    }
    int result = detect();
    puts(result ? "MC EMMC PROBE INCOMPLETE" : "MC EMMC PROBE PASS");
    puts("RAM only. No writes to media. Power off before restoring the SD card.");
    for (;;) pause();
}
