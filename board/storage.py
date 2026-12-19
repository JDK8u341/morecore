#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline PS disk selection. The native service performs all live data I/O."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time

BASE = Path("/var/lib/morecore")
LEGACY = "pl-data.ext4"
IMAGE = "pl-system.ext4"
LABEL = "morecore11"
LAYOUT = "MoreCore overlay 1\n"
SELECTOR = "storage.json"
SYS = Path("/sys/dev/block")
MIB = 1 << 20


def require(test, why):
    if not test:
        raise ValueError(why)


def read(*cmd):
    return subprocess.check_output(list(cmd), text=True).strip()


def media(device):
    node = (SYS / device).resolve(strict=True)
    disk = node.parent if (node / "partition").is_file() else node
    if not re.fullmatch(r"mmcblk[0-9]+", disk.name):
        return "other"
    kind = (disk / "device/type").read_text().strip()
    if kind == "MMC" and all((disk.parent / (disk.name + "boot" + n)).is_dir() for n in ("0", "1")):
        return "eMMC"
    return kind


def backing(path):
    dev, fs, root, opts = read("findmnt", "-T", path, "-nr", "-o", "MAJ:MIN,FSTYPE,FSROOT,OPTIONS").split()
    require(re.fullmatch(r"[0-9]+:[0-9]+", dev), "Not a physical filesystem")
    return dev, media(dev), fs, root, set(opts.split(","))


def identify(mount):
    require(mount.is_absolute() and mount.resolve(strict=True) == mount and mount.is_mount(),
            "Use the absolute, already mounted eMMC filesystem root")
    dev, kind, fs, root, opts = backing(mount)
    require(kind == "eMMC", f"Expected eMMC, found {kind}. Never switch a live SD root.")
    require(fs == "ext4" and root == "/" and "rw" in opts, "Use a writable ext4 filesystem")
    node = (SYS / dev).resolve(strict=True)
    require(re.fullmatch(r"mmcblk[0-9]+(p[0-9]+)?", node.name), "Not an eMMC user area")
    uuid = read("blkid", "-s", "UUID", "-o", "value", "/dev/" + node.name)
    require(re.fullmatch(r"[0-9a-fA-F-]{36}", uuid), "Missing ext4 UUID")
    return {"mount": str(mount), "uuid": uuid}


def owned(path, directory=False):
    s = path.lstat()
    require(stat.S_ISDIR(s.st_mode) if directory else stat.S_ISREG(s.st_mode),
            f"Wrong file type or symlink: {path}")
    require(s.st_uid == os.geteuid() and not s.st_mode & 0o022, f"Unsafe owner or permissions: {path}")


def sync_dir(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def lan_address(parent, base=BASE):
    """Preserve the guest's LAN identity when PYNQ randomizes its own MAC."""
    owned(base, True)
    path = base / "lan.mac"
    parent = parent.strip().lower()
    require(re.fullmatch(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}", parent), "Invalid PS MAC")
    if not os.path.lexists(path):
        # Retain the lease of deployments made before lan.mac was introduced.
        prefix = "02:4d:43" if not parent.startswith("02:4d:43:") else "02:4d:44"
        with tempfile.NamedTemporaryFile(dir=base, mode="w", prefix=".lan.") as fp:
            fp.write(prefix + parent[8:] + "\n")
            fp.flush()
            os.fsync(fp.fileno())
            os.link(fp.name, path)
        sync_dir(base)
    owned(path)
    require(path.stat().st_size in (17, 18), "Invalid lan.mac size")
    address = path.read_text(encoding="ascii").rstrip("\n").lower()
    require(re.fullmatch(r"[0-9a-f][26ae](:[0-9a-f]{2}){5}", address) and address != parent,
            "lan.mac must be a locally administered unicast address distinct from the PS")
    return address


def selected(base=BASE, provisioning=False):
    flag = base / SELECTOR
    if not os.path.lexists(flag):
        return base / IMAGE
    owned(base, True)
    owned(flag)
    spec = json.loads(flag.read_text())
    mount = Path(spec["mount"])
    require(identify(mount) == spec, "The enrolled eMMC filesystem changed")
    folder = mount / "morecore"
    owned(folder, True)
    disk = folder / IMAGE
    require(folder.stat().st_dev == mount.stat().st_dev,
            "Unexpected nested mount in eMMC path")
    if not provisioning or os.path.lexists(disk):
        owned(disk)
        require(disk.stat().st_dev == folder.stat().st_dev, "Mount on eMMC image")
    return disk


def checksum(fp):
    digest = hashlib.sha256()
    fp.seek(0)
    for block in iter(lambda: fp.read(MIB), b""):
        digest.update(block)
    return digest.digest()


def image_file(path):
    """Only inspect metadata. Safe even when the PL owns the image."""
    owned(path.parent, True)
    owned(path)
    st = path.stat()
    require(st.st_nlink == 1 and st.st_dev == path.parent.stat().st_dev and
            64*MIB <= st.st_size <= 16384*MIB and st.st_size % MIB == 0,
            f"Expected a dedicated 64..16384 MiB disk image: {path}")
    return st


def volume(path, label=LABEL):
    """Offline identity check, without modifying a possibly dirty journal."""
    image_file(path)
    require(not read("losetup", "-j", path), f"Image is in use as a loop device: {path}")
    require(read("blkid", "-p", "-s", "TYPE", "-o", "value", path) == "ext4" and
            read("blkid", "-p", "-s", "LABEL", "-o", "value", path) == label,
            f"Expected an ext4 image labelled {label}. Left untouched.")


def checked(path, label=LABEL):
    volume(path, label)
    subprocess.run(["e2fsck", "-fn", path], check=True)


def headroom(folder):
    fs = os.statvfs(folder)
    free = fs.f_bavail * fs.f_frsize // MIB
    reserve = max(3072, (fs.f_blocks * fs.f_frsize + 5*MIB-1) // (5*MIB))
    return free, reserve


def capacity(folder, requested, original=0):
    """Do not count root-reserved blocks or reclaim the old image in the plan."""
    free, reserve = headroom(folder)
    budget = free - reserve - 64  # temporary metadata and concurrent PS writes
    if requested == "auto":
        size = min(4096, budget // 512 * 512)
        if size < original:
            size = original
        if not size and budget >= 64:
            size = min(512, budget // 64 * 64)
    else:
        require(re.fullmatch(r"[1-9][0-9]{1,4}", requested), "Use auto or an integer MiB size")
        size = int(requested)
    require(budget >= 64, f"PS free {free} MiB; cannot keep {reserve} MiB + 64 MiB margin")
    require(64 <= size <= 16384 and size >= original,
            f"Use 64..16384 MiB; never shrink the {original} MiB source")
    require(size <= budget, f"PS free {free} MiB; need {size} + {reserve} reserved + 64 MiB")
    return size, free, reserve


def plan(target, requested, migrate):
    folder = target.parent
    owned(folder, True)
    source = folder / LEGACY
    original = 0
    if migrate:
        original = image_file(source).st_size // MIB
    else:
        require(not os.path.lexists(source), "Existing 1.0 disk. Use storage-migrate, not setup.")
    require(not os.path.lexists(target), f"{target} already exists. Refusing to replace it.")
    size, free, reserve = capacity(folder, requested, original)
    print(f"PS free {free} MiB, keep {reserve} MiB + 64 MiB margin. "
          f"Keep old {original} MiB, allocate {size} MiB, estimated free {free-size} MiB.",
          flush=True)
    return size, reserve


def layout(root, migrate):
    # A separate subtree keeps the live upper/work directories out of /persist.
    # Only run on a fresh staging directory or on the unpublished copy.
    if migrate:
        for name in ("root", "etc", "etc/dropbear"):
            path = root / name
            if os.path.lexists(path):
                owned(path, True)
        # Snapshot the list before creating the destination. Even an old
        # /persist/data or /persist/upper keeps its original name and inode.
        entries = list(root.iterdir())
        data = Path(tempfile.mkdtemp(prefix=".import-", dir=root))
        for entry in entries:
            entry.rename(data / entry.name)
        data.rename(root / "data")
        (root / "lost+found").mkdir(mode=0o700)
    else:
        (root / "data").mkdir()
    (root / "data").chmod(0o755)
    for name in ("upper", "work"):
        (root / name).mkdir(mode=0o700)
    (root / "layout").write_text(LAYOUT, encoding="ascii")
    sync_dir(root / "data")
    sync_dir(root)


def import_layout(path):
    require(os.geteuid() == 0 and not os.path.samefile("/proc/self/ns/mnt", "/proc/1/ns/mnt"),
            "Migration requires a private mount namespace")
    with tempfile.TemporaryDirectory(prefix="mc-import-", dir="/run") as work:
        subprocess.run(["mount", "-t", "ext4", "-o", "loop,nodev,nosuid,noexec,noatime",
                        path, work], check=True)
        try:
            layout(Path(work), True)
        finally:
            subprocess.run(["umount", work], check=True)
    # mount -o loop requests kernel autoclear. umount can return just before
    # the last reference goes away. Never forcibly detach a loop device.
    deadline = time.monotonic() + 5
    while read("losetup", "-j", path):
        require(time.monotonic() < deadline, "Staging loop device is still busy")
        time.sleep(0.1)


def prepare(target, requested, migrate=False):
    """Create 1.1 storage without ever writing to or mounting the 1.0 disk."""
    size, reserve = plan(target, requested, migrate)
    folder = target.parent
    source = folder / LEGACY
    with tempfile.NamedTemporaryFile(dir=folder, prefix=".mc-stage-") as new:
        path = Path(new.name)
        fd = new.fileno()
        if migrate:
            with source.open("rb") as old:
                fcntl.flock(old, fcntl.LOCK_EX | fcntl.LOCK_NB)
                checked(source, "morecore")
                before = os.fstat(old.fileno())
                require(before.st_size <= size*MIB, "Legacy size changed")
                os.posix_fallocate(fd, 0, before.st_size)
                digest = hashlib.sha256()
                for block in iter(lambda: old.read(MIB), b""):
                    digest.update(block)
                    new.write(block)
                new.flush()
                os.fsync(fd)
                after = source.stat()
                require((before.st_ino, before.st_size, before.st_mtime_ns) ==
                        (after.st_ino, after.st_size, after.st_mtime_ns) and
                        new.tell() == before.st_size and checksum(new) == digest.digest(),
                        "Legacy disk changed or copy did not verify")
                print("Verified 1.0 clone before resize", digest.hexdigest(), flush=True)
            # Run repair/resize tools only on the new, verified copy.
            subprocess.run(["e2fsck", "-fp", path], check=True)
            subprocess.run(["tune2fs", "-L", LABEL, "-U", "random", path], check=True)
            if before.st_size != size*MIB:
                os.posix_fallocate(fd, 0, size*MIB)
                subprocess.run(["resize2fs", path, f"{size}M"], check=True)
            import_layout(path)
            final = source.stat()
            require((before.st_ino, before.st_size, before.st_mtime_ns) ==
                    (final.st_ino, final.st_size, final.st_mtime_ns), "Legacy disk changed")
        else:
            os.posix_fallocate(fd, 0, size*MIB)
            with tempfile.TemporaryDirectory(dir=folder, prefix=".mc-seed-") as seed:
                layout(Path(seed), False)
                subprocess.run(["mkfs.ext4", "-q", "-F", "-b", "4096", "-m", "0", "-E",
                                "nodiscard,lazy_itable_init=0,lazy_journal_init=0",
                                "-d", seed, "-L", LABEL, path], check=True)
        require(path.stat().st_size == size*MIB, "Wrong final disk length")
        os.posix_fallocate(fd, 0, size*MIB)
        os.fsync(fd)
        checked(path)
        require(headroom(folder)[0] >= reserve, "PS headroom changed; aborting")
        os.link(path, target)  # atomic publication, never replaces an existing path
    sync_dir(folder)
    print(f"Created {target} ({size} MiB). Keep the original disk for rollback.")


def copy_image(source, target):
    """Atomic, no-replace import. Leave the original byte-for-byte intact."""
    owned(source)
    require(not os.path.lexists(target), "An eMMC image exists. Inspect it before using emmc-use.")
    with source.open("rb") as old:
        fcntl.flock(old, fcntl.LOCK_EX | fcntl.LOCK_NB)
        checked(source)
        before = os.fstat(old.fileno())
        space = os.statvfs(target.parent)
        require(space.f_bavail * space.f_frsize >= before.st_size + 256 * MIB,
                "Insufficient eMMC space including 256 MiB headroom")
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".mc-import.") as new:
            os.posix_fallocate(new.fileno(), 0, before.st_size)
            digest = hashlib.sha256()
            for block in iter(lambda: old.read(MIB), b""):
                digest.update(block)
                new.write(block)
            new.flush()
            os.fsync(new.fileno())
            after = os.fstat(old.fileno())
            require((before.st_size, before.st_mtime_ns) == (after.st_size, after.st_mtime_ns)
                    and new.tell() == before.st_size, "Source changed during import")
            checked(Path(new.name))
            require(checksum(new) == digest.digest(), "eMMC read-back mismatch")
            os.link(new.name, target)
        sync_dir(target.parent)
        print("Verified ext4, bytes", before.st_size, "SHA-256", digest.hexdigest())


def choose(mount, reuse, base=BASE):
    require("\n" not in str(mount), "Invalid path")
    owned(base, True)
    require(not os.path.lexists(base / SELECTOR), "A selection exists. Switch to host storage first.")
    spec = identify(mount)
    folder = mount / "morecore"
    require(mount.stat().st_dev != base.stat().st_dev,
            "Host data already uses this eMMC. Keep the default path.")
    if not reuse:
        folder.mkdir(mode=0o700, exist_ok=True)
    owned(folder, True)
    require(folder.stat().st_dev == mount.stat().st_dev, "Nested mount in eMMC path")
    dst = folder / IMAGE
    if reuse:
        owned(dst)
        require(dst.stat().st_dev == mount.stat().st_dev, "Nested mount on image")
        with dst.open("rb") as existing:
            fcntl.flock(existing, fcntl.LOCK_EX | fcntl.LOCK_NB)
            checked(dst)
    else:
        copy_image(base / IMAGE, dst)
    require(spec == identify(mount), "Mount changed before selection")
    with tempfile.NamedTemporaryFile(dir=base, mode="w", prefix=".selector.") as fp:
        json.dump(spec, fp)
        fp.flush()
        os.fsync(fp.fileno())
        os.link(fp.name, base / SELECTOR)
    sync_dir(base)
    print("Selected", selected(base))


def host(base=BASE):
    owned(base, True)
    owned(base / IMAGE)
    with (base / IMAGE).open("rb") as fp:
        fcntl.flock(fp, fcntl.LOCK_EX | fcntl.LOCK_NB)
        checked(base / IMAGE)
    flag = base / SELECTOR
    if os.path.lexists(flag):
        owned(flag)
        flag.unlink()
        sync_dir(base)
    print("Selected host image. The eMMC copy is retained. Later changes are not merged.")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("action", choices=("path", "kind", "lan-address", "storage-info",
                                        "storage", "storage-plan", "storage-migrate", "storage-check",
                                        "emmc-copy", "emmc-use", "storage-host"))
    cli.add_argument("argument", nargs="?")
    args = cli.parse_args()
    if args.action == "lan-address":
        require(args.argument, "Missing PS MAC")
        print(lan_address(args.argument))
        return
    if args.action in ("path", "kind", "storage-info"):
        path = selected(provisioning=args.action == "storage-info")
        if args.action == "path":
            print(path)
            return
        if args.action == "kind":
            print(backing(path)[1])
            return
        folder = path.parent if path.parent.exists() else BASE.parent
        for label, fs_path in (("ARM root", Path("/")), ("PL image", path if path.is_file() else folder)):
            dev, kind, fs, _, _ = backing(fs_path)
            print(label, kind, (SYS/dev).resolve().name, fs)
        print(path, path.stat().st_size // MIB if path.is_file() else 0, "MiB")
        free, reserve = headroom(folder)
        print(f"PS free {free} MiB on image filesystem, provisioning reserve {reserve} MiB")
        legacy = path.parent / LEGACY
        if legacy.is_file():
            print("Separate 1.0 image", legacy, legacy.stat().st_size // MIB, "MiB")
        return
    if args.action == "storage-plan":
        path = selected(provisioning=True)
        if os.path.lexists(path):
            size = image_file(path).st_size // MIB
            free, reserve = headroom(path.parent)
            print(f"Existing 1.1 path {path}, {size} MiB. PS free {free} MiB, "
                  f"reserve {reserve} MiB. No change planned. Use storage-info for details.")
        elif not path.parent.exists():
            size, free, reserve = capacity(path.parent.parent, args.argument or "auto")
            print(f"PS free {free} MiB, keep {reserve} MiB + 64 MiB margin. Allocate {size} MiB.")
        else:
            plan(path, args.argument or "auto", os.path.lexists(path.parent / LEGACY))
        return
    require(not Path("/run/morecore-platform").exists() and not Path("/sys/module/mcps").exists(),
            "Stop PL before changing storage")
    if args.action == "storage-check":
        path = selected()
        image_file(path)
        with path.open("rb") as fp:
            fcntl.flock(fp, fcntl.LOCK_EX | fcntl.LOCK_NB)
            volume(path)
    elif args.action in ("storage", "storage-migrate"):
        path = selected(provisioning=True)
        if args.action == "storage" and os.path.lexists(path):
            volume(path)
            print("Preserving", path, path.stat().st_size // MIB, "MiB")
        else:
            prepare(path, args.argument or "auto", args.action == "storage-migrate")
    elif args.action == "storage-host":
        host()
    else:
        require(args.argument, "Supply the existing eMMC mount point")
        choose(Path(args.argument), args.action == "emmc-use")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as err:
        raise SystemExit(f"Storage selection failed: {err}") from err
