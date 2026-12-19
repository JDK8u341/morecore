# SPDX-License-Identifier: Apache-2.0
# Read data only. Never evaluate profile lines as Tcl.
set board_id ac880-pro
if {[info exists ::env(MC_BOARD)]} {set board_id $::env(MC_BOARD)}
if {![regexp {^[a-z0-9][a-z0-9_-]*$} $board_id]} {error "Invalid MC_BOARD"}
set board_file $root/profiles/$board_id.conf
array unset bsp
set fp [open $board_file r]
while {[gets $fp line]>=0} {
    if {$line eq "" || [string index $line 0] eq "#"} continue
    if {![regexp {^([A-Z0-9_]+)=([a-zA-Z0-9_.,/-]+)$} $line -> k v] ||
        [info exists bsp($k)]} {error "Invalid board profile line"}
    set bsp($k) $v
}
close $fp
if {$bsp(BOARD_ID) ne $board_id || $bsp(CLOCK_HZ) ne "50000000" ||
    $bsp(LOCAL_MIB) ne "256" || $bsp(PART) ne "xc7z020clg484-2"} {
    error "Retarget DDR, clocks and timing checks before using this board"
}
set fields {BOARD_ID BOARD_MODEL DT_COMPAT PART CLOCK_HZ MIG XDC GP0_BASE LOCAL_MIB RAM_MIB POOL_MIB DISK_MIB PS_NIC PYNQ_PYTHON}
if {[lsort [array names bsp]] ne [lsort $fields] ||
    ![regexp {^0x[4-7][0-9a-fA-F]{3}[02468aAcCeE]000$} $bsp(GP0_BASE)]} {
    error "Missing or invalid board fields"
}
if {$bsp(RAM_MIB) ni {0 32 64 96 128 160 192 256 320 384 448 512} ||
    $bsp(POOL_MIB) ni {2 4 8 16 32 48 64} ||
    ![regexp {^[1-9][0-9]{1,4}$} $bsp(DISK_MIB)] ||
    $bsp(DISK_MIB)<64 || $bsp(DISK_MIB)>16384} {
    error "Unsupported RAM, shared pool or storage capacity"
}
if {![regexp {^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$} $bsp(PS_NIC)] ||
    ![string match "/*" $bsp(PYNQ_PYTHON)] ||
    ".." in [file split $bsp(PYNQ_PYTHON)]} {
    error "Invalid ARM network device or PYNQ Python path"
}
foreach k {MIG XDC} {
    if {[file pathtype $bsp($k)] ne "relative" || ".." in [file split $bsp($k)]} {
        error "Board input must be in the checkout"
    }
}
set hp_ipdir "vivado_hp_$board_id"
proc mc_read_input {path} {
    set f [open $path rb]
    set data [read $f]
    close $f
    return $data
}
