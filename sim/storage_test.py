#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise storage switching with disposable regular files. No loop mounts."""
import fcntl
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "board"))
import storage as s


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
                out.truncate(16*s.MIB)
            original.chmod(0o600)
            subprocess.run(["mkfs.ext4", "-q", "-F", original], check=True)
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
