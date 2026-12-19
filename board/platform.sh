#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# AC880 Pro / PYNQ. Run from the unpacked platform package.
set -euo pipefail
cd -P "$(dirname "$0")"
base=$PWD
bin=$base/board/platform
data=/var/lib/morecore
disk=$data/pl-data.ext4
key=$data/authorized_keys
unit=morecore-io.service
state=/run/morecore-platform
action=${1:-help}
die() { echo "$*" >&2; exit 1; }
verify() { sha256sum --quiet -c SHA256SUMS; }
status() { ./mcctl status; }
# A stale GP0 access can hang the ARM. Check PYNQ's recorded identity first.
active() {
    XILINX_XRT=/usr "$py" -B - <<'PY'
from pathlib import Path
import hashlib
from pynq import PL
name = PL.bitfile_name
def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).digest()
if (Path("/sys/class/fpga_manager/fpga0/state").read_text().strip() != "operating"
        or not name or not Path(name).is_file() or digest(name) != digest("morecore.bit")):
    raise SystemExit("This MoreCore platform image is not loaded")
PY
    local line
    line=$(status)
    [[ $line == "$(printf 'ID=4d4302%02x' "$(cat CORES)") "* ]] || die "Wrong PL hardware"
}
bits() {
    local line
    line=$(status)
    [[ "$line" =~ status=([a-f0-9]+) ]] || die "No PL status"
    echo "$((16#${BASH_REMATCH[1]} & 31))"
}
idle() { [[ $(bits) == 1 ]] || die "Stop the running guest first"; }
load() {
    [[ ! -e $state && ! -d /sys/module/mcps ]] || die "Stop the active platform first"
    if fuser -s /dev/mem; then die "Another MMIO client is active"; fi
    XILINX_XRT=/usr "$py" -B load.py morecore.bit
    active
    idle
    ./mcctl ddrtest
}
build_loader() {
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror -fno-strict-aliasing -DMC_GP0_BASE="$GP0_BASE" mcctl.c -o mcctl
}
build_host() {
    local k=${KDIR:-/var/cache/morecore/$(uname -r)}
    if [[ ! -e $k/Makefile ]]; then
        install -d -m 700 "$k"
        cp -a "/lib/modules/$(uname -r)/build/." "$k/"
    fi
    if [[ ! -x $k/scripts/mod/modpost || ! -x $k/scripts/basic/fixdep ]]; then
        make -C "$k" -j2 scripts
        make -C "$k" -j2 scripts/mod/
    fi
    make -C "$bin" KDIR="$k" all
    build_loader
}
storage() (
    local mb=${1:-512} temp
    [[ $mb =~ ^[0-9]{2,5}$ && $mb -ge 64 && $mb -le 16384 ]] || die "Use 64..16384 MiB"
    install -d -m 700 "$data"
    if [[ -e $disk || -L $disk ]]; then
        [[ -f $disk && ! -L $disk && $(blkid -p -s TYPE -o value "$disk") == ext4 ]] ||
            die "Existing storage is not a regular ext4 image. Left untouched."
        echo "Preserving $disk ($(stat -c %s "$disk") bytes)"
        return
    fi
    [[ $(df --output=avail -k "$data" | tail -1) -gt $(((mb+256)*1024)) ]] ||
        die "Insufficient SD space for $mb MiB plus 256 MiB headroom"
    temp=$(mktemp "$data/.disk.XXXXXXXX")
    trap 'rm -f -- "$temp"' EXIT
    fallocate -l "${mb}M" "$temp"
    mkfs.ext4 -q -F -b 4096 -m 0 -E nodiscard,lazy_itable_init=0,lazy_journal_init=0 -L morecore "$temp"
    e2fsck -fn "$temp"
    ln -T "$temp" "$disk"
    rm -- "$temp"
    trap - EXIT
    echo "Created $disk ($mb MiB)"
)
authorize() {
    [[ -f $1 ]] || die "Supply an Ed25519 public key file"
    ssh-keygen -lf "$1"
    awk 'NF && $1 != "ssh-ed25519" {exit 1} END {if (NR != 1) exit 1}' "$1" ||
        die "Expecting one ssh-ed25519 public key"
    [[ $(stat -c %s "$1") -le 4096 ]] || die "Key too long"
    install -d -m 700 "$data"
    tr -d '\r' <"$1" >"$key.new"
    chmod 600 "$key.new"
    mv -T "$key.new" "$key"
}
check_capacity() {
    local available
    available=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
    (( available > ($1 + $2 + 128) * 1024 )) || die "Not enough ARM RAM with 128 MiB headroom"
}
attach() {
    check_capacity "$1" "$2"
    [[ ! -e /sys/module/mcps ]] || die "Window already active"
    insmod "$bin/mcps.ko" gp0="$GP0_BASE" mib="$1" ram_mib="$2"
    udevadm settle --timeout=5
    [[ $("$bin/mcwindow" size) == "$1" ]] || die "Unexpected window size"
    [[ $(cat /sys/module/mcps/parameters/ram_mib) == "$2" ]] || die "Unexpected RAM size"
}
detach() {
    if [[ -e /sys/module/mcps ]]; then
        "$bin/mcwindow" detach
        rmmod mcps
    fi
}
unmanaged() {
    if systemctl is-active -q NetworkManager; then nmcli device set "$1" managed no; fi
    if [[ -e /proc/sys/net/ipv6/conf/$1/disable_ipv6 ]]; then
        echo 1 >"/proc/sys/net/ipv6/conf/$1/disable_ipv6"
    fi
}
# The PYNQ fabric line is IRQ_F2P[0], SPI 29, active high. Neither UIO
# numbering nor the Linux virtual IRQ number is fixed across boots.
fabric_device() {
    local uio dev cells
    if [[ ${MC_PS_IRQ:-auto} == auto ]]; then
        for uio in /sys/class/uio/uio[0-9]*; do
            [[ -r $uio/name && $(<"$uio/name") == fabric &&
               -r $uio/device/of_node/interrupts &&
               $(readlink -f "$uio/device/driver") == */uio_pdrv_genirq ]] || continue
            cells=$(od -An -tx1 -v "$uio/device/of_node/interrupts" | tr -d ' \n')
            [[ $cells == 000000000000001d00000004 ]] || continue
            dev=/dev/${uio##*/}
            if [[ -c $dev ]] && ! fuser -s "$dev"; then
                echo "$dev"
                return
            fi
        done
    fi
    echo -
}
backend() {
    local mode=$1 mac kind
    [[ ! -e /sys/class/net/mcps0 && ! -e /sys/class/net/mclan0 ]] ||
        die "Management or virtual LAN device already exists"
    if ip -4 route show | grep -q '^10\.88\.0\.0/30 '; then die "Management subnet in use"; fi
    mkdir -m 700 "$state"
    echo "$base" >"$state/owner"
    if [[ $mode == lan ]]; then
        mac=$(python3 -B storage.py lan-address "$(<"/sys/class/net/$PS_NIC/address")")
        ip link add link "$PS_NIC" name mclan0 address "$mac" type macvlan mode bridge
        touch "$state/lan"
        unmanaged mclan0
        ip link set mclan0 up
    fi
    kind=$(python3 -B storage.py kind)
    systemd-run --quiet --collect --unit="$unit" -p Type=exec -p NoNewPrivileges=yes \
        --setenv="MC_DISK_KIND=$kind" --setenv="MC_NET_OFFLOAD=${MC_NET_OFFLOAD:-auto}" \
        "$bin/mcservice" "$disk" "$key" "$mode" "$(fabric_device)"
    for i in {1..80}; do
        [[ -e /sys/class/net/mcps0 ]] && break
        sleep 0.05
    done
    [[ -e /sys/class/net/mcps0 ]] || die "No TAP. Check journalctl -u $unit"
    unmanaged mcps0
    ip addr add 10.88.0.1/30 dev mcps0
    ip link set mcps0 up
    systemctl is-active -q "$unit" || die "PS service stopped"
}
cleanup() {
    idle
    if [[ -d $state ]]; then
        [[ $(cat "$state/owner") == "$base" ]] || die "Different package owns the service"
        if [[ ! -e $state/local ]] && systemctl is-active -q "$unit"; then systemctl stop "$unit"; fi
        if [[ -e $state/lan && -e /sys/class/net/mclan0 ]]; then ip link del mclan0; fi
        rm -f "$state/local" "$state/lan" "$state/owner" "$state/boot.log"
        rmdir "$state"
    fi
    detach
}
preflight() {
    local mb=$1 mode=$2 ram=$3 n
    n=$(cat CORES)
    [[ $mode == lan || $mode == private ]] || die "Use lan or private"
    case ${MC_LINUX:-morecore} in
        morecore) ;;
        upstream) [[ ${MC_TICK_HZ:-100} == 100 ]] || die "Upstream Linux requires 100 Hz" ;;
        *) die "Use MC_LINUX=morecore or upstream" ;;
    esac
    case ${MC_NET_OFFLOAD:-auto} in
        auto|vnet|private|off) ;;
        *) die "Use MC_NET_OFFLOAD=auto, vnet, private or off" ;;
    esac
    [[ ${MC_PS_IRQ:-auto} == auto || $MC_PS_IRQ == off ]] || die "Use MC_PS_IRQ=auto or off"
    [[ $mb =~ ^[0-9]+$ && $ram =~ ^[0-9]+$ && -f images/mc$n-${mb}m-${ram}r.dtb ]] ||
        die "Choose a packaged pool and normal RAM size"
    check_capacity "$mb" "$ram"
    [[ $mode == private || -e /sys/class/net/$PS_NIC/address ]] || die "Missing $PS_NIC"
    [[ ${MC_TICK_HZ:-25} == 25 || ${MC_TICK_HZ:-25} == 100 ]] || die "Invalid MC_TICK_HZ"
    [[ -s $key && -f $disk && ! -L $disk && -x $bin/mcservice && -f $bin/mcps.ko ]] ||
        die "Run setup first"
    [[ ! -d $state && ! -d /sys/module/mcps ]] || die "Stop the previous session first"
    if losetup -j "$disk" | grep -q .; then die "Image already in use by a loop device"; fi
    if systemctl is-active -q "$unit"; then die "Another storage backend is running"; fi
}
abort_start() {
    # Only roll back a failed start while the guest is still stopped.
    if [[ $(bits) == 1 ]]; then
        cleanup
    else
        echo 'PL already running. Storage retained for diagnosis, use console or stop.' >&2
    fi
}
start_local() {
    local variant=$1 tmp n
    idle
    mkdir -m 700 "$state"
    echo "$base" >"$state/owner"
    touch "$state/local"
    trap abort_start EXIT
    if [[ $variant == morecore ]]; then
        n=$(cat CORES)
        tmp=$(mktemp -d /run/morecore-local.XXXXXXXX)
        ln -s "$base/images/Image-25" "$tmp/Image-25"
        ln -s "$base/images/upstream/initramfs.cpio.gz" "$tmp/initramfs.cpio.gz"
        ln -s "$base/images/upstream/mc$n.dtb" "$tmp/mc$n.dtb"
        local rc=0
        ./mcctl linux "$tmp" Image-25 || rc=$?
        rm -- "$tmp/Image-25" "$tmp/initramfs.cpio.gz" "$tmp/mc$n.dtb"
        rmdir "$tmp"
        (( rc == 0 )) || die "PL local kernel load failed"
    else
        ./mcctl linux images/upstream Image
    fi
    trap - EXIT
    ./mcctl console 150 'MoreCore Linux ready' </dev/null | tee "$state/boot.log"
    echo
    if [[ $variant == morecore ]]; then
        python3 -B guest.py 'test "$(uname -r)" = 6.6.76-morecore'
    else
        python3 -B guest.py 'test "$(uname -r)" = 6.6.76 && test ! -e /sys/module/mc_platform'
    fi
    python3 -B guest.py 'set -e; test ! -e /dev/mcshm; test ! -e /dev/mcd0; test ! -e /sbin/mc-init; rv32m; df -h /'
}
start() {
    local mb=$1 mode=$2 ram=$3 tmp n suffix='' kernel=Image-25
    local kernels=$base/images files=$base/images
    if [[ ${MC_LINUX:-morecore} == upstream ]]; then
        kernel=Image
        suffix=-100
        kernels=$base/images/upstream
        files=$kernels/hp0
    elif [[ ${MC_TICK_HZ:-25} == 100 ]]; then
        suffix=-100
        kernel=Image
    fi
    idle
    n=$(cat CORES)
    trap abort_start EXIT
    attach "$mb" "$ram"
    backend "$mode"
    tmp=$(mktemp -d /run/morecore-boot.XXXXXX)
    ln -s "$kernels/$kernel" "$tmp/$kernel"
    ln -s "$files/initramfs.cpio.gz" "$tmp/initramfs.cpio.gz"
    ln -s "$files/mc$n$suffix-${mb}m-${ram}r.dtb" "$tmp/mc$n$suffix.dtb"
    ./mcctl linux "$tmp" "$kernel"
    trap - EXIT
    rm "$tmp/$kernel" "$tmp/initramfs.cpio.gz" "$tmp/mc$n$suffix.dtb"
    rmdir "$tmp"
    ./mcctl console 120 'MoreCore Linux ready' </dev/null | tee "$state/boot.log"
    echo
    python3 -B guest.py 'set -e; mountpoint -q /persist; mountpoint -q /root; test -s /run/dropbear.pid; mcbuf status; df -h / /tmp /dev/shm /persist'
    python3 -B guest.py 'cat /run/ssh/host.pub' | ssh-keygen -lf -
    if [[ ${MC_LINUX:-morecore} == upstream ]]; then
        python3 -B guest.py 'set -e; test "$(uname -r)" = 6.6.76; grep "^mc_platform " /proc/modules; test "$(cat /proc/sys/kernel/modules_disabled)" = 1'
    fi
    if [[ $mode == lan ]]; then
        python3 -B guest.py 'for i in 1 2 3 4 5 6 7 8 9 10; do test -s /run/mcname.ip && break; sleep 1; done; test -s /run/mcname.ip || echo "DHCP pending. Use the private link or check /run/dhcp.log"; ip -4 addr' -t 20
    else
        python3 -B guest.py 'ip -4 addr'
    fi
}
shutdown_guest() {
    local s rc=0
    if [[ -d $state && $(cat "$state/owner") != "$base" ]]; then die "Stop from the owning package"; fi
    s=$(bits)
    if [[ $s == 5 ]]; then
        # The console returns 2 if SBI halts before the error sentinel.
        # Split the sentinel to avoid matching the echoed command.
        printf '\ncd / && /sbin/mc-poweroff || echo MC-STOP-"FAILED"\n' |
            ./mcctl console 45 MC-STOP-FAILED || rc=$?
        s=$(bits)
        [[ $rc == 2 && $s == 13 ]] || die "Shutdown incomplete. Check PL sessions, mounts and console"
    fi
    if [[ $s == 13 ]]; then ./mcctl stop; fi
    idle
    cleanup
}
check_window() {
    idle
    attach 1 "$1"
    "$bin/mcwindow" prepare
    ./mcctl bare images/hp0.bin
    ./mcctl console 30 '#' </dev/null
    if "$bin/mcwindow" detach 2>/dev/null; then die "Window detached while PL running"; fi
    "$bin/mcwindow" reply
    printf A | ./mcctl console 30 | grep -F 'HP0 PASS'
    ./mcctl stop
    detach
}

case "$action" in
    verify) verify; exit ;;
    setup|build|load|boot|start|boot-local|start-local|stop|status|check|console|run|storage|storage-info|emmc-copy|emmc-use|storage-host|authorize|fsck|compute|matrix) ;;
    *) echo 'platform.sh verify | build | setup PUBLIC_KEY [DISK_MIB] | storage [MIB] | authorize PUBLIC_KEY'
       echo '              storage-info | emmc-copy MOUNT | emmc-use MOUNT | storage-host'
       echo '              load | check [1|512] | boot/start [POOL_MIB] [lan|private] [RAM_MIB]'
       echo '              MC_LINUX=upstream for 100 Hz stock Linux with the external HP0 module'
       echo '              boot-local/start-local [upstream|morecore] for local DDR and a console only'
       echo '              matrix [N [HARTS [team|sleep [COUNT]]]]'
       echo '              status | run "PL command" | compute [MIB [HARTS [ROUNDS]]] | console | stop | fsck'
       exit ;;
esac
[[ $EUID == 0 ]] || die "Run this command with sudo"
umask 077
exec 9>>/run/lock/morecore-platform
if [[ $action == compute || $action == matrix ]]; then
    flock -sn 9 || die "Platform management is active"
else
    flock -n 9 || die "A compute client or management command is active"
fi
verify
source ./board.conf
py=${MC_PYNQ_PYTHON:-$PYNQ_PYTHON}
case "$action" in
    setup|boot|start|fsck|storage) disk=$(python3 -B storage.py path) ;;
    storage-info) exec python3 -B storage.py storage-info ;;
    emmc-copy|emmc-use|storage-host)
        if systemctl is-active -q "$unit"; then die "Stop the storage backend first"; fi
        exec python3 -B storage.py "$@" ;;
esac
case "$action" in
    build) [[ ! -d $state || $(cat "$state/owner") != "$base" ]] || die "Stop this package before rebuilding"
           build_host ;;
    setup) [[ ! -e /sys/module/mcps && ! -e $state ]] || die "Stop the previous session before setup"
           build_host; storage "${3:-$DISK_MIB}"; authorize "${2:?public key file required}" ;;
    storage) storage "${2:-$DISK_MIB}" ;;
    authorize) authorize "${2:?public key file required}" ;;
    load) load ;;
    check) [[ $# -le 2 && ( ${2:-1} == 1 || ${2:-1} == 512 ) ]] || die "Use check [1|512]"
           active; check_window "${2:-1}" ;;
    boot-local|start-local)
        [[ $# -le 2 && (${2:-upstream} == upstream || ${2:-upstream} == morecore) ]] ||
            die "Use boot-local or start-local with upstream or morecore"
        [[ ! -e $state && ! -d /sys/module/mcps ]] || die "Stop the active platform first"
        if [[ ! -x ./mcctl ]]; then build_loader; fi
        if [[ $action == boot-local ]]; then load; else active; fi
        start_local "${2:-upstream}" ;;
    boot|start)
        preflight "${2:-$POOL_MIB}" "${3:-lan}" "${4:-$RAM_MIB}"
        if [[ $action == boot ]]; then load; else active; fi
        start "${2:-$POOL_MIB}" "${3:-lan}" "${4:-$RAM_MIB}" ;;
    stop) active; shutdown_guest ;;
    status)
        active; status
        if [[ -e /dev/mcps ]]; then
            python3 -B storage.py storage-info
            echo "PS shared $("$bin/mcwindow" size) MiB, normal $(cat /sys/module/mcps/parameters/ram_mib) MiB"
            if [[ -e /sys/module/mcps/parameters/fabric_enabled ]]; then
                echo "PS fabric IRQ $(cat /sys/module/mcps/parameters/fabric_enabled), events $(cat /sys/module/mcps/parameters/fabric_events)"
            fi
        fi
        if [[ -e /sys/class/net/mcps0 ]]; then ip -br addr show mcps0; fi
        if [[ $(bits) == 5 && -e $state/local ]]; then
            python3 -B guest.py 'uname -a; mcclock; df -h / /tmp /dev/shm; head -4 /proc/meminfo'
        elif [[ $(bits) == 5 ]]; then
            python3 -B guest.py 'uname -r; mcclock; mcbuf status; ip -4 addr; df -h / /tmp /dev/shm /persist; head -4 /proc/meminfo'
            python3 -B guest.py 'cat /run/ssh/host.pub' | ssh-keygen -lf -
        fi ;;
    run) active; [[ $(bits) == 5 ]] || die "PL not running"
         python3 -B guest.py "${2:?PL command required}" -t "${3:-120}" ;;
    compute|matrix) [[ -c /dev/mcps && -e $state/owner && $(cat "$state/owner") == "$base" ]] ||
                 die "This package is not managing a PL instance"
             if [[ $action == matrix ]]; then
                 [[ $# -le 5 ]] || die "matrix [N [harts [team|sleep [count]]]]"
                 [[ $(python3 -c 'import json; print(json.load(open("implementation.json"))["worker"])') == sw/mc_matmul.c ]] ||
                     die "Matrix example not available on a custom worker"
                 "$bin/mcmatrix" "${2:-416}" "${3:-$(cat CORES)}" "${4:-team}" "${5:-1}"
             else
                 [[ $# -le 4 ]] || die "compute [MiB [harts [rounds]]]"
                 "$bin/mccompute" "${2:-4}" "${3:-$(cat CORES)}" "${4:-64}"
             fi ;;
    console) active; exec ./mcctl console ;;
    fsck) [[ ! -d /sys/module/mcps ]] || die "Stop PL storage first"
          [[ -f $disk && ! -L $disk ]] || die "No data disk"
          flock -n "$disk" e2fsck -fn "$disk" ;;
esac
