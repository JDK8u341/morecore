# Source under Ubuntu 22.04 in WSL2
MC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
B=${MC_BUILD:-$HOME/morecore}
S=$B/src
L=$S/linux-6.6.76
J=${JOBS:-5}
export PATH=$(echo /opt/toolchain/Xuantie-900-gcc-linux-*/bin):$PATH
export ARCH=riscv CROSS_COMPILE=riscv64-unknown-linux-gnu-
export MC_ABI=${MC_ABI:-ilp32d}
case "$MC_ABI" in
  ilp32d) MARCH=rv32imafd_zicsr_zifencei; LIBARCH=rv32imfd; SUFFIX=d ;;
  ilp32)  MARCH=rv32ima_zicsr_zifencei; LIBARCH=rv32im; SUFFIX= ;;
  *) echo "unsupported ABI" >&2; exit 1 ;;
esac
export LC_ALL=C
export KBUILD_BUILD_USER=morecore KBUILD_BUILD_HOST=ac880
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-1797379200}
export KBUILD_BUILD_TIMESTAMP="$(date -u -d "@$SOURCE_DATE_EPOCH" -R)"
export KBUILD_BUILD_VERSION=1
mkdir -p "$B"/{bin,logs} "$B/sysroot$SUFFIX" "$MC"/{build,images}
