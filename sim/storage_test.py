#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Disposable images only. The real migration test needs a private mount namespace."""
import fcntl
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "board"))
import storage as s


class SystemDisk(unittest.TestCase):
    def test_volume_identity(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            disk = base/s.IMAGE
            with disk.open("wb") as fp:
                fp.truncate(64*s.MIB)
            subprocess.run(["mkfs.ext4", "-q", "-F", "-L", "morecore", disk], check=True)
            with self.assertRaisesRegex(ValueError, "morecore11"):
                s.volume(disk)
            s.volume(disk, "morecore")
            os.link(disk, base/"second")
            with self.assertRaisesRegex(ValueError, "dedicated"):
                s.image_file(disk)
            (base/"second").unlink()
            disk.chmod(0o666)
            with self.assertRaisesRegex(ValueError, "permissions"):
                s.image_file(disk)
            disk.chmod(0o600)
            with patch.object(s, "read", return_value="/dev/loop0"):
                with self.assertRaisesRegex(ValueError, "loop"):
                    s.volume(disk)

    def test_fresh(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            disk = base/s.IMAGE
            with patch.object(s, "capacity", return_value=(64, 4096, 3072)), \
                    patch.object(s, "headroom", return_value=(3071, 3072)):
                with self.assertRaisesRegex(ValueError, "headroom changed"):
                    s.prepare(disk, "64")
            self.assertEqual(list(base.iterdir()), [])
            with patch.object(s, "capacity", return_value=(64, 4096, 3072)), \
                    patch.object(s, "headroom", return_value=(4032, 3072)):
                s.prepare(disk, "64")
            self.assertEqual(s.image_file(disk).st_size, 64*s.MIB)
            self.assertGreaterEqual(disk.stat().st_blocks*512, disk.stat().st_size)
            self.assertEqual(s.read("debugfs", "-R", "cat /layout", disk), s.LAYOUT.strip())
            with self.assertRaisesRegex(ValueError, "replace"):
                s.prepare(disk, "64")

    def test_capacity(self):
        # Model the measured AC880 free space. Count the old disk as in use,
        # even if a larger replacement could fit after deleting it.
        fs = SimpleNamespace(f_bavail=5102664, f_frsize=1024, f_blocks=14598936)
        with patch.object(s.os, "statvfs", return_value=fs):
            self.assertEqual(s.capacity("/", "auto", 512), (1536, 4983, 3072))
            for wanted in ("4096", "2048", "256", "99M", "-1", "0", "16385"):
                with self.assertRaises(ValueError):
                    s.capacity("/", wanted, 512)
            fs.f_bavail = (3072+64+512)*1024
            self.assertEqual(s.capacity("/", "auto", 512)[0], 512)
            fs.f_bavail -= 1
            with self.assertRaises(ValueError):
                s.capacity("/", "auto", 512)
            fs.f_blocks = 65536*1024
            fs.f_bavail = 32768*1024
            self.assertEqual(s.capacity("/", "auto", 512), (4096, 32768, 13108))

    def test_layout(self):
        with tempfile.TemporaryDirectory() as t:
            base = Path(t)
            for name in ("root", "etc/dropbear", "data", "upper", "work", "lost+found"):
                (base/name).mkdir(parents=True)
                (base/name/"file").write_bytes(os.urandom(40))
            (base/"layout").write_text("keep me")
            (base/".link").symlink_to("root/file")
            os.link(base/"upper/file", base/".other")
            before = {p.relative_to(base): (p.lstat().st_ino, p.read_bytes())
                      for p in base.rglob("*") if p.is_file()}
            s.layout(base, True)
            self.assertEqual((base/"layout").read_text(), s.LAYOUT)
            self.assertEqual(list((base/"upper").iterdir()), [])
            self.assertEqual(list((base/"work").iterdir()), [])
            for name, pair in before.items():
                p = base/"data"/name
                self.assertEqual((p.lstat().st_ino, p.read_bytes()), pair)
        with tempfile.TemporaryDirectory() as t:
            base = Path(t)
            (base/"root").symlink_to("/")
            with self.assertRaises(ValueError):
                s.layout(base, True)
            self.assertEqual(list(base.iterdir()), [base/"root"])

    def test_migration_guards(self):
        with tempfile.TemporaryDirectory() as t:
            folder = Path(t)
            legacy, disk = folder/s.LEGACY, folder/s.IMAGE
            with legacy.open("wb") as fp:
                fp.truncate(64*s.MIB)
            with self.assertRaisesRegex(ValueError, "storage-migrate"):
                s.prepare(disk, "64")
            with self.assertRaises(ValueError):
                s.prepare(disk, "32", True)
            disk.symlink_to(legacy)
            with self.assertRaisesRegex(ValueError, "replace"):
                s.prepare(disk, "64", True)
            disk.unlink()
            with legacy.open("rb") as fp, patch.object(s, "capacity", return_value=(64, 4096, 3072)):
                fcntl.flock(fp, fcntl.LOCK_EX)
                with self.assertRaises(BlockingIOError):
                    s.prepare(disk, "64", True)
            self.assertEqual(list(folder.iterdir()), [legacy])

    @unittest.skipUnless(os.geteuid() == 0 and not os.path.samefile("/proc/self/ns/mnt", "/proc/1/ns/mnt"),
                         "run unshare --mount --propagation private as root for loopback migration")
    def test_ext4_clone(self):
        with tempfile.TemporaryDirectory(dir="/dev/shm") as td:
            folder = Path(td)
            legacy, disk = folder/s.LEGACY, folder/s.IMAGE
            with tempfile.TemporaryDirectory(dir=td) as tmp:
                seed = Path(tmp)
                (seed/"root").mkdir(mode=0o700)
                (seed/"root/.profile").write_text("PL data")
                (seed/"upper").write_text("user file")
                subprocess.run(["mkfs.ext4", "-q", "-F", "-b", "4096", "-L", "morecore",
                                "-d", seed, legacy, "64M"], check=True)
            with legacy.open("rb") as fp:
                before = s.checksum(fp)
            with patch.object(s, "import_layout", side_effect=RuntimeError("interrupted")):
                with self.assertRaisesRegex(RuntimeError, "interrupted"):
                    s.prepare(disk, "96", True)
            self.assertEqual(list(folder.iterdir()), [legacy])
            s.prepare(disk, "96", True)
            with self.assertRaises(ValueError):
                s.prepare(disk, "96", True)
            self.assertEqual(disk.stat().st_size, 96*s.MIB)
            self.assertGreaterEqual(disk.stat().st_blocks*512, disk.stat().st_size)
            self.assertEqual(s.read("debugfs", "-R", "cat /data/root/.profile", disk), "PL data")
            self.assertEqual(s.read("debugfs", "-R", "cat /data/upper", disk), "user file")
            self.assertEqual(s.read("debugfs", "-R", "cat /layout", disk), s.LAYOUT.strip())
            with legacy.open("rb") as fp:
                self.assertEqual(s.checksum(fp), before)


class Selection(unittest.TestCase):
    def test_lan_address(self):
        with tempfile.TemporaryDirectory() as t:
            base = Path(t)
            path = base / "lan.mac"
            a = s.lan_address("9e:12:34:56:78:9a", base)
            self.assertEqual(a, "02:4d:43:56:78:9a")
            self.assertEqual(s.lan_address("96:ab:ab:00:11:22", base), a)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(ValueError):
                s.lan_address(a, base)
            for bad in ("01:20:30:40:50:60", "00:20:30:40:50:60", "short", "\n" + a):
                path.write_text(bad)
                with self.assertRaises(ValueError):
                    s.lan_address("02:11:22:33:44:55", base)
            path.unlink()
            self.assertNotEqual(s.lan_address(a, base), a)
            path.unlink()
            path.symlink_to("absent")
            with self.assertRaises(ValueError):
                s.lan_address("02:11:22:33:44:55", base)

    def test_identity(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(s, "SYS", Path(temp)):
            disk = Path(temp) / "block/mmcblk0"
            part = disk / "mmcblk0p2"
            part.mkdir(parents=True)
            (part / "partition").write_text("2\n")
            (Path(temp) / "179:2").symlink_to(part)
            kind = disk / "device/type"
            kind.parent.mkdir()
            kind.write_text("SD\n")
            self.assertEqual(s.media("179:2"), "SD")
            kind.write_text("MMC\n")
            self.assertNotEqual(s.media("179:2"), "eMMC")
            for n in (0, 1):
                (disk.parent / f"mmcblk0boot{n}").mkdir()
            self.assertEqual(s.media("179:2"), "eMMC")
            for medium, fs, mountroot, options in (("SD", "ext4", "/", {"rw"}),
                                                    ("eMMC", "ext4", "/", {"ro"}),
                                                    ("eMMC", "vfat", "/", {"rw"}),
                                                    ("eMMC", "ext4", "/dir", {"rw"})):
                with patch.object(s, "backing", return_value=("179:2", medium, fs, mountroot, options)):
                    with self.assertRaises(ValueError):
                        s.identify(Path("/"))
            with patch.object(s, "backing", return_value=("179:2", "eMMC", "ext4", "/", {"rw"})), \
                    patch.object(s, "read", return_value="00000000-1234-5abc-8def-123456789abc"):
                self.assertEqual(s.identify(Path("/"))["mount"], "/")

    def test_import(self):
        # Two filesystems model host and removable storage without root access.
        with tempfile.TemporaryDirectory() as t, tempfile.TemporaryDirectory(dir="/dev/shm") as card:
            base, mount = Path(t), Path(card)
            self.assertNotEqual(base.stat().st_dev, mount.stat().st_dev)
            original = base / s.IMAGE
            dest = mount / "morecore" / s.IMAGE
            with original.open("wb") as out:
                out.truncate(64*s.MIB)
            original.chmod(0o600)
            subprocess.run(["mkfs.ext4", "-q", "-F", "-L", s.LABEL, original], check=True)
            want = hashlib.sha256(original.read_bytes()).digest()
            spec = dict(mount=card, uuid="id1")
            with patch.object(s, "identify", return_value=spec) as identify:
                with original.open("rb") as fp:
                    fcntl.flock(fp, fcntl.LOCK_EX)
                    with self.assertRaises(BlockingIOError):
                        s.choose(mount, False, base)
                with patch.object(s, "checksum", return_value=b"mismatch"):
                    with self.assertRaisesRegex(ValueError, "read-back"):
                        s.choose(mount, False, base)
                self.assertEqual(list(dest.parent.iterdir()), [])
                self.assertEqual(s.selected(base), original)
                s.choose(mount, False, base)
                self.assertEqual(s.selected(base), dest)
                self.assertEqual(hashlib.sha256(dest.read_bytes()).digest(), want)
                identify.return_value = dict(mount=card, uuid="id2")
                with self.assertRaisesRegex(ValueError, "changed"):
                    s.selected(base)
                identify.side_effect = FileNotFoundError
                with self.assertRaises(FileNotFoundError):
                    s.selected(base)
                s.host(base)
                self.assertEqual(s.selected(base), original)
                self.assertTrue(dest.is_file())
                identify.side_effect = None
                identify.return_value = spec
                with self.assertRaisesRegex(ValueError, "exists"):
                    s.choose(mount, False, base)
                s.choose(mount, True, base)
                self.assertEqual(s.selected(base), dest)
                dest.rename(dest.with_suffix(".old"))
                dest.symlink_to(original)
                with self.assertRaises(ValueError):
                    s.selected(base)
                self.assertEqual(hashlib.sha256(original.read_bytes()).digest(), want)


if __name__ == "__main__":
    unittest.main()
