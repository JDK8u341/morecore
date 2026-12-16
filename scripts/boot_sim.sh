#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
N=${N:-2}
cd "${IMAGE_DIR:-$MC/images}"
ENTRY=0x80400000 CYCLES=${CYCLES:-2000000000} "$B/bin/sim$N" \
  0x80400000:${KERNEL:-Image32} 0x8e000000:initramfs.cpio.gz 0x8f000000:mc$N.dtb
