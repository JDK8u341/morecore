#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build a private musl object for the static RV32 mcgemm program only.
# Never patch the libc source tree, installed sysroot or other executables.
set -euo pipefail
export MC_BUILD=${MC_BUILD:-$HOME/mc-platform} MC_ABI=ilp32d
source "$(dirname "$0")/env.sh"
[[ $# == 1 ]] || { echo "usage: $0 output.o" >&2; exit 2; }
out=$(realpath -m "$1")
tmp=$(mktemp -d "$B/gemm-thread.XXXXXXXX")
trap 'if [[ "$tmp" == "$B"/gemm-thread.???????? ]]; then rm -rf -- "$tmp"; fi' EXIT
src="$S/musl-1.2.5/src/thread/pthread_create.c"
patch --batch --fuzz=0 --forward -s -o "$tmp/pthread_create.c" "$src" <"$MC/sw/musl-gemm-thread.patch"
# Use this exact musl build's generated headers, private ABI and flags.
cat >"$tmp/lock.mk" <<'MAKE'
include Makefile
.PHONY: mc-lock
mc-lock:
	$(CC) $(CFLAGS_ALL) -DMC_LIST_SPINS=500000 -c -o "$(OUT)" "$(SOURCE)"
MAKE
make -s -C "$B/musld" -f "$tmp/lock.mk" mc-lock SOURCE="$tmp/pthread_create.c" OUT="$tmp/private.o"
install -m644 "$tmp/private.o" "$out"
