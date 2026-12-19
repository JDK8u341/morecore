#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run one bounded stage inside an idle PL. Only completed loops count.
set -eu
kind=${1:-}
case "$kind" in compute|memory) ;; *) echo "usage: $0 compute|memory" >&2; exit 2 ;; esac
test "$#" = 1
test "$(uname -m)" = riscv32
test "$(cat /sys/devices/system/cpu/online)" = 0-25
mountpoint -q /persist
mountpoint -q /root
test -r /proc/sys/kernel/random/boot_id
work=$(mktemp -d /tmp/mc-stress.XXXXXXXX)
sample=
monitor=
cleanup() {
    if test -n "$monitor"; then
        kill "$monitor" 2>/dev/null || :
        wait "$monitor" 2>/dev/null || :
    fi
    if test -n "$sample"; then rm -f "$sample"; sync; fi
    rm -f "$work/free" "$work/sums" "$work/fill"
    rmdir "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
pool() {
    stats=$(mcbuf status)
    echo "$stats"
    case "$stats" in "PS normal=512 MiB HP0=64 MiB free=64512 KiB "*) ;; *) exit 1 ;; esac
}
health() {
    test "$(cat /sys/devices/system/cpu/online)" = 0-25
    # Never clear the kernel ring. Keep a failure log for diagnosis.
    messages=$(dmesg)
    if printf '%s\n' "$messages" | grep -Ei 'Kernel panic|BUG:|Oops:|WARNING: CPU:|soft lockup|rcu.*stall|Out of memory:|[Ii]/[Oo] error|EXT4-fs (error|warning)'; then
        exit 1
    fi
}
centis() {
    read -r up rest </proc/uptime
    echo "${up%.*}${up#*.}"
}
echo "STAGE $kind boot=$(cat /proc/sys/kernel/random/boot_id) seconds=600"
date -u
uname -a
cat /proc/cmdline
cat /sys/module/fair/parameters/mc_spread
sha256sum "$0" "$(command -v mcgemm)" "$(command -v rv32m)" "$(command -v fpcheck)" \
    "$(command -v schedcheck)" "$(command -v mcmem)" "$(command -v mcbuf)"
pool
health
if test "$kind" = memory; then
    test "$(df -k /persist | awk 'END {print $4}')" -ge 8192
    sample=$(mktemp /persist/.mc-stress.XXXXXXXX)
fi
(
    while :; do
        awk '/^MemAvailable:/{print $2}' /proc/meminfo
        sleep 1
    done
) >"$work/free" &
monitor=$!
round=0
active=0
maximum=0
while test "$active" -lt 60000; do
    round=$((round+1))
    start=$(centis)
    if test "$kind" = compute; then
        rv32m
        fpcheck
        schedcheck 26
        mcgemm 416 416 416 26 4
        mcgemm 512 512 512 26 4
    else
        # With 256 MiB local and 192 MiB in the first PS bank this
        # necessarily crosses into the second PS bank. Check the PFNs too.
        mcmem 624 8 >"$work/fill" || { cat "$work/fill"; exit 1; }
        cat "$work/fill"
        grep -Eq '^PS banks low=[1-9][0-9]* KiB high=[1-9][0-9]* KiB' "$work/fill"
        grep -q '^MC memory PASS 624 MiB 163577856 verified words' "$work/fill"
        mcbuf 63
        pool
        # Limit the total test payload written to SD to 8 MiB.
        if test "$round" -le 32; then
            dd if=/dev/urandom of="$sample" bs=4096 count=64 status=none
            test "$(wc -c <"$sample")" -eq 262144
            sha256sum "$sample" >"$work/sums"
            sync
        fi
        sha256sum -c "$work/sums"
    fi
    end=$(centis)
    delta=$((end-start))
    test "$delta" -gt 0
    active=$((active+delta))
    if test "$delta" -gt "$maximum"; then maximum=$delta; fi
    echo "LOOP $round elapsed_cs=$delta active_cs=$active"
    health
done
pool
kill -0 "$monitor"
minimum=$(awk 'NR==1 || $1<m {m=$1} END{print m}' "$work/free")
test "$minimum" -gt 0
date -u
cleanup
trap - EXIT
echo "STAGE PASS $kind rounds=$round active_cs=$active max_cs=$maximum min_available_kib=$minimum"
