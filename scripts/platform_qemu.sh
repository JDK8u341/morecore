#!/bin/bash
# Unprivileged, isolated networking and a disposable ext4 image.
# OpenSBI models the experimental call as a barrier on coherent QEMU RAM.
set -euo pipefail
export MC_BUILD=${MC_BUILD:-$HOME/mc-platform}
source "$(dirname "$0")/env.sh"
export MC_IMAGES=${MC_IMAGES:-$MC/build/platform/images}
cd "$B"
sha=d11702103f177a2914e94eec57ce5ed820296d874f6b6525c4482e55d71a3667
if [[ ! -f opensbi-1.6.tar.gz ]]; then
    mirror=${MC_MIRROR:-$MC/sources}
    if [[ -f $mirror/opensbi-1.6.tar.gz ]]; then
        cp "$mirror/opensbi-1.6.tar.gz" .
    else
        curl -fsSL --retry 2 https://codeload.github.com/riscv-software-src/opensbi/tar.gz/refs/tags/v1.6 -o opensbi-1.6.tar.gz
    fi
fi
echo "$sha  opensbi-1.6.tar.gz" | sha256sum -c -
if [[ ! -d opensbi-1.6 ]]; then tar -xf opensbi-1.6.tar.gz; fi
# Regenerate the disposable test firmware when its capability model changes.
tmp=$(mktemp "$B/.mc-ecall.XXXXXXXX")
tar -xOf opensbi-1.6.tar.gz opensbi-1.6/lib/sbi/sbi_ecall.c >"$tmp"
patch -s "$tmp" <"$MC/sim/opensbi-hp0.patch"
cmp -s "$MC/sim/mc_rtc_model.h" opensbi-1.6/lib/sbi/mc_rtc_model.h ||
    install -m 644 "$MC/sim/mc_rtc_model.h" opensbi-1.6/lib/sbi/mc_rtc_model.h
cmp -s "$tmp" opensbi-1.6/lib/sbi/sbi_ecall.c ||
    install -m 644 "$tmp" opensbi-1.6/lib/sbi/sbi_ecall.c
rm -- "$tmp"
make -s -C opensbi-1.6 PLATFORM=generic PLATFORM_RISCV_XLEN=32 -j"$J"
export MC_BIOS=$B/opensbi-1.6/build/platform/generic/firmware/fw_dynamic.bin
gcc -DMC_QEMU_TEST -D_FILE_OFFSET_BITS=64 -Wall -Wextra -Werror -std=gnu11 -O2 \
    -I"$MC/sw" -pthread "$MC/board/platform/mcservice.c" -o "$B/qemu-service"
export MC_TEST_SERVICE=$B/qemu-service
gcc -DMC_QEMU_TEST -D_FILE_OFFSET_BITS=64 -Wall -Wextra -Werror -std=gnu11 -O3 \
    -I"$MC/sw" "$MC/board/platform/"{libmorecore,mccompute}.c -o "$B/qemu-client"
export MC_TEST_CLIENT=$B/qemu-client
gcc -DMC_QEMU_TEST -D_FILE_OFFSET_BITS=64 -Wall -Wextra -Werror -std=gnu11 -O3 \
    -I"$MC/sw" "$MC/board/platform/"{libmorecore,mcverify}.c -o "$B/qemu-verify"
export MC_TEST_VERIFY=$B/qemu-verify
gcc -Wall -Wextra -Werror -std=gnu11 -O2 "$MC/sw/mcio.c" -o "$B/qemu-io"
export MC_TEST_IO=$B/qemu-io
if [[ $(cat "$MC_IMAGES/worker-kernel") == sw/mc_matmul.c ]]; then
    gcc -DMC_QEMU_TEST -D_FILE_OFFSET_BITS=64 -Wall -Wextra -Werror -std=gnu11 -O3 \
        -I"$MC/sw" "$MC/board/platform/"{libmorecore,mcmatrix}.c -o "$B/qemu-matrix"
    export MC_TEST_MATRIX=$B/qemu-matrix
    gcc -D_FILE_OFFSET_BITS=64 -Wall -Wextra -Werror -std=gnu11 -O3 \
        -I"$MC/sw" "$MC/sim/arm_matrix.c" -o "$B/arm-matrix-test"
    "$B/arm-matrix-test"
fi
exec unshare -Urn python3 -u "$MC/sim/platform_qemu.py"
