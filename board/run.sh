#!/usr/bin/env bash
# AC880 Pro only. Run from an unpacked release on the PYNQ ARM host.
# 'load' and 'boot' replace the current PL design. 'test' writes PL RAM.
set -euo pipefail
cd "$(dirname "$0")"
cmd=${1:-help}
case "$cmd" in
    verify|load|boot|start|console|test|status|stop|clock) ;;
    *)
        echo 'Usage: bash run.sh verify | boot [100|25] | load | test | start [100|25] | console | status | clock | stop'
        echo 'boot reloads PL and starts Linux. load only programs PL. Use test and start on an idle MoreCore overlay.'
        echo 'Ctrl-] detaches. Run poweroff -f only in the PL shell, then use stop on ARM.'
        exit 0 ;;
esac
if [[ "$cmd" == verify || "$cmd" == load || "$cmd" == boot || "$cmd" == start || "$cmd" == test ]]; then
    sha256sum --quiet -c SHA256SUMS
    echo "Verified $(cat CORES) core MoreCore release"
    if [[ "$cmd" == verify ]]; then exit 0; fi
fi
if [[ "$cmd" == start || "$cmd" == boot ]]; then
    tick=${2:-$(cat DEFAULT_HZ)}
    case "$tick" in
        100) kernel=Image ;;
        25)  kernel=Image-25 ;;
        *) echo "Use tick rate 100 or 25" >&2; exit 2 ;;
    esac
fi
if [[ ! -x mcctl || mcctl.c -nt mcctl || "$cmd" == load || "$cmd" == boot ]]; then
    out=$(mktemp ./mcctl.XXXXXXXX)
    gcc -std=gnu11 -Wall -Wextra -Werror -O2 -fno-strict-aliasing mcctl.c -o "$out"
    chmod 755 "$out"
    mv "$out" mcctl
fi
if [[ "$cmd" == load || "$cmd" == boot ]]; then
    sudo -v
    if sudo fuser -s /dev/mem; then
        echo "Another MMIO client is active. Detach the old console first." >&2
        exit 3
    fi
    # The PYNQ image exports PYNQ_PYTHON=python3.8 even outside its venv.
    py=${MC_PYNQ_PYTHON:-/usr/local/share/pynq-venv/bin/python}
    sudo env XILINX_XRT=/usr "$py" load.py morecore.bit
    info=$(sudo ./mcctl status)
    echo "$info"
    id=$(printf 'ID=4d4302%02x' "$(cat CORES)")
    [[ "$info" == "$id "* ]] || { echo 'Wrong hart count' >&2; exit 4; }
    sudo ./mcctl ddrtest
    if [[ "$cmd" == load ]]; then exit 0; fi
fi
if [[ "$cmd" == boot || "$cmd" == start ]]; then
    sudo ./mcctl linux images "$kernel"
    echo "Starting PL Linux, tick rate $tick Hz. Detach with Ctrl-]."
    exec sudo ./mcctl console
fi
if [[ "$cmd" == test ]]; then
    n=$(cat CORES)
    sudo ./mcctl ddrfull
    test_file() {
        local file=$1 token=$2 result
        sudo ./mcctl bare "images/$file.bin"
        result=$(sudo ./mcctl console 180 </dev/null)
        printf '%s\n' "$result"
        if [[ "$file" == smoke* ]]; then sudo ./mcctl clock; fi
        sudo ./mcctl status
        sudo ./mcctl stop
        [[ "$result" == *"$token"* && "$result" != *FAIL* ]]
        if [[ "$file" == probes-* ]]; then
            [[ "$result" =~ PROBE\ cycles=0x[0-9a-f]{8}\ PASS ]]
        fi
    }
    test_file "smoke$n" 'SMP PASS'
    test_file isa 'ISA PASS'
    test_file mcheck 'RV32M PASS'
    test_file "mcheck-$n" 'RV32M ALL PASS'
    test_file "shifts-$n" 'SHIFTS ALL PASS'
    test_file "pipe-$n" 'PIPE QEMU ALL PASS'
    test_file "recall-$n" 'RECALL ALL PASS'
    test_file "probes-$n-same" 'PROBE cycles='
    test_file "probes-$n-spread" 'PROBE cycles='
    test_file "returns-$n" 'RETURNS IRQ ALL PASS'
    test_file "mulrate-$n-2048000" 'MULRATE PASS'
    test_file "fdrate-$n-4096" 'FDRATE PASS'
    test_file "fpboard-$n-2000" 'FP ORACLE ALL PASS'
    test_file alias 'SV32 ALIAS PASS'
    test_file "dhry-$n-3000000" 'DHRY PASS'
    exit 0
fi
exec sudo ./mcctl "$cmd"
