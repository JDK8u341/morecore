# SPDX-License-Identifier: Apache-2.0
"""Canonical ZIP metadata on Linux filesystems and Windows-mounted trees."""
from datetime import datetime, timezone
import hashlib
from pathlib import Path
import shutil
from zipfile import ZipInfo, ZIP_STORED, ZIP_DEFLATED

# Use the same epoch as scripts/env.sh. Preserve executable mode for the
# scripts, independent of whether checkout metadata survived on the host.
stamp = datetime.fromtimestamp(1797379200, tz=timezone.utc).timetuple()[:6]


def add(z, name, content, *, store=False):
    name = Path(name).as_posix()
    script = name.endswith((".py", ".sh", "/mc-gcc", "/sw/init", "/sw/mc-init",
                            "/sw/mc-dhcp", "/sw/mc-root", "/sw/mc-poweroff", "/mc-make"))
    info = ZipInfo(name, stamp)
    info.create_system = 3
    info.external_attr = (0o100755 if script else 0o100644) << 16
    info.compress_type = ZIP_STORED if store else ZIP_DEFLATED
    with z.open(info, "w") as out:
        if isinstance(content, bytes):
            out.write(content)
        else:
            with content.open("rb") as src:
                shutil.copyfileobj(src, out, 1 << 20)


def digest_bytes(data):
    return hashlib.sha256(data).hexdigest()
