#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the public 1.1 replay format without a board or private logs."""
from copy import deepcopy
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"scripts"))
from replay_110 import BIT, CASES, chart, expanded_memory, io_pairs, render


class StorageReport(unittest.TestCase):
    def setUp(self):
        self.data = dict(version="1.1.0", bitstream_sha256=BIT, manifest_sha256="a"*64,
                         blocks_kib=1500000, memory_mib=640,
                         native_us=[[1000000000, 10000000, 180000]]*3,
                         current=[[200, 500, 700, 1400]]*3,
                         baseline=[[191, 480, 710, 1380]]*3,
                         paired=[[700, 1400, 690, 1420]]*6,
                         stages_us={name: [40000000]*5 if name.startswith("group")
                                    else [290000000, 310000000] for name in CASES})

    def test_render(self):
        report = render(self.data)
        self.assertIn("| / | 6.900 | 14.200 |", report)
        self.assertIn("| 中位 | 1000.000 | 10.000 | 0.180 |", report)
        html = chart(self.data)
        self.assertEqual(json.loads(html.split('id="samples">')[1].split("</script>")[0]), self.data)
        self.assertNotIn("__LOGO__", html)
        with self.assertRaises((ValueError, AssertionError)):
            chart(dict(self.data, private_path="unpublished"))

    def test_memory_probe_order(self):
        small = "MC memory PASS 8 MiB 2097152 verified words\n"
        large = ("first touch + fill 169984 pages 28.079 s 23.65 MiB/s\n"
                 "PS banks low=163076 KiB high=311032 KiB\n"
                 "resident PL=205828 KiB PS=474108 KiB\n"
                 "local read + check 51457 pages 2.190 s 91.79 MiB/s\n"
                 "external read + check 118527 pages 5.300 s 87.36 MiB/s\n"
                 "MC memory PASS 664 MiB 174063616 verified words\n")
        self.assertEqual(expanded_memory(small*4+large+small), 664)
        for bad in ("", small, large+large, large.replace("311032", "0"),
                    large.replace("163076", "163072"), large.replace("174063616", "174063615"),
                    large.replace("51457", "51458"), large.replace("169984", "169980"),
                    large.replace("PS banks", "unrelated sample\nPS banks")):
            with self.subTest(bad=bad), self.assertRaises((ValueError, AssertionError)):
                expanded_memory(small+bad)

    def test_reject(self):
        for key, bad in (("address", "extra field"), ("manifest_sha256", "wrong"),
                         ("paired", self.data["paired"][:5]), ("current", [[1, 2, 3, 0]]*3),
                         ("memory_mib", 400), ("blocks_kib", 0),
                         ("native_us", [[2000000000, 10, 2]]*3)):
            with self.subTest(key=key), self.assertRaises((ValueError, AssertionError)):
                render(dict(self.data, **{key: bad}))
        for key in CASES:
            d = deepcopy(self.data)
            d["stages_us"][key].pop()
            with self.subTest(key=key), self.assertRaises((ValueError, AssertionError)):
                render(d)

    def test_io_order(self):
        line = ("MC {} PASS 8 MiB PL O_DIRECT 128 KiB write+fdatasync=7.15 "
                "read=14.33 MiB/s (PS cached)\n")
        rows = "".join(f"Trial-{n}\n"+line.format(a)+line.format(b)
                       for n, (a,b) in enumerate([("root","disk"), ("disk","root")]*3, 1))
        self.assertEqual(io_pairs(rows), [[715,1433,715,1433]]*6)
        for bad in (rows.replace("Trial-2", "Trial-3"), rows.replace("root", "disk", 1),
                    rows.replace("fdatasync", "write", 1)):
            with self.assertRaises((ValueError, AssertionError)):
                io_pairs(bad)


if __name__ == "__main__":
    unittest.main()
